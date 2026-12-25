//! Linux adapter for the shared desktop executor.
//!
//! Accessibility (AT-SPI) reads the window and presses controls on X11 and
//! Wayland. Keys and clicks use XTEST and exist only on X11. [`LinuxDesktop`]
//! is the whole boundary to the system, so everything above it is tested
//! without a desktop.

use crate::keysyms::{map_linux_key, LinuxKeyMapping};
use canopy_client_core::executor::{
    normalize_newlines, Bounds, ControlHandle, ControlState, Delivery, InputClass, NativeOp, PlatformError,
    PlatformExecutor, PressMethod, Role, WindowIdentity, WindowScan, WriteCommit,
};
use canopy_client_core::live::WAYLAND_INPUT_GAP;

/// AT-SPI state numbers, used as bits of [`AtSpiObject::states`].
pub mod state {
    pub const ACTIVE: u32 = 1;
    pub const CHECKED: u32 = 4;
    pub const EDITABLE: u32 = 7;
    pub const ENABLED: u32 = 8;
    pub const EXPANDABLE: u32 = 9;
    pub const EXPANDED: u32 = 10;
    pub const FOCUSABLE: u32 = 11;
    pub const FOCUSED: u32 = 12;
    pub const MODAL: u32 = 16;
    pub const MULTI_LINE: u32 = 17;
    pub const PRESSED: u32 = 20;
    pub const SELECTED: u32 = 23;
    pub const SENSITIVE: u32 = 24;
    pub const SHOWING: u32 = 25;
    pub const VISIBLE: u32 = 30;
    pub const INDETERMINATE: u32 = 32;
    pub const IS_DEFAULT: u32 = 39;
    pub const READ_ONLY: u32 = 43;
}

/// One accessible object as read from the bus. `text` must not be read for a
/// password box.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct AtSpiObject {
    /// Bus name and object path.
    pub handle: String,
    pub role: String,
    pub name: String,
    pub states: u64,
    pub actions: Vec<String>,
    pub bounds: Bounds,
    pub text: Option<String>,
    pub caret: Option<usize>,
    pub selection: Option<(usize, usize)>,
    pub editable_text: bool,
    pub in_web_page: bool,
    pub in_dialog: bool,
}

impl AtSpiObject {
    pub fn has(&self, state: u32) -> bool {
        self.states & (1 << state) != 0
    }
}

pub fn states(numbers: &[u32]) -> u64 {
    numbers.iter().fold(0, |bits, number| bits | 1 << number)
}

/// An input event that may or may not have arrived.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct InputLost;

/// The system calls. An input method is called at most once per operation and
/// returns only when it knows, or cannot know, what happened.
pub trait LinuxDesktop {
    /// The one window marked active.
    fn active_window(&mut self) -> Result<WindowIdentity, PlatformError>;
    fn window(&mut self, window: &str) -> Result<WindowIdentity, PlatformError>;
    /// Every object, and whether all of them could be read.
    fn objects(&mut self, window: &WindowIdentity) -> Result<(Vec<AtSpiObject>, bool), PlatformError>;
    fn object(&mut self, handle: &str) -> Result<AtSpiObject, PlatformError>;
    /// The object under a point first, then each of its parents.
    fn objects_at(&mut self, window: &WindowIdentity, x: i32, y: i32) -> Result<Vec<AtSpiObject>, PlatformError>;
    /// Toolkit name reported by the window's application, such as `gtk` or `Qt`.
    fn toolkit(&mut self, window: &WindowIdentity) -> String;

    fn do_action(&mut self, handle: &str, index: i32) -> Delivery;
    fn grab_focus(&mut self, handle: &str) -> Delivery;
    fn set_text(&mut self, handle: &str, text: &str) -> Delivery;
    fn insert_text(&mut self, handle: &str, position: i32, text: &str, length: i32) -> Delivery;

    /// False on Wayland and when XTEST is missing.
    fn has_input_device(&self) -> bool;
    fn takeover_monitor_healthy(&self) -> bool;
    /// The process that owns the window with the keyboard, from the X server.
    fn keyboard_owner(&mut self) -> Option<u32>;
    /// Any modifier or mouse button is physically down.
    fn person_holds_keys(&mut self) -> bool;
    /// `None` when the current keyboard layout has no such key.
    fn keycode(&mut self, keysym: u32) -> Option<u8>;
    fn key(&mut self, keycode: u8, down: bool) -> Result<(), InputLost>;
    fn move_pointer(&mut self, x: i32, y: i32) -> Result<(), InputLost>;
    fn primary_button(&mut self, down: bool) -> Result<(), InputLost>;
}

pub struct LinuxExecutor<D: LinuxDesktop> {
    desktop: D,
    held_keys: Vec<u8>,
    held_button: bool,
}

impl<D: LinuxDesktop> LinuxExecutor<D> {
    pub fn new(desktop: D) -> Self {
        Self { desktop, held_keys: Vec::new(), held_button: false }
    }

    pub fn desktop(&self) -> &D {
        &self.desktop
    }

    pub fn desktop_mut(&mut self) -> &mut D {
        &mut self.desktop
    }

    fn press(&mut self, control: &ControlHandle, method: PressMethod) -> Delivery {
        // Read again: an action is a position in a list the app can change.
        let Ok(object) = self.desktop.object(&control.0) else {
            return not_sent("The control is gone.");
        };
        match press_action(&object) {
            Some((index, now)) if now == method => self.desktop.do_action(&object.handle, index),
            _ => not_sent("The control no longer offers this action."),
        }
    }

    fn insert(&mut self, window: &WindowIdentity, control: &ControlHandle, text: &str, at: (usize, usize)) -> Delivery {
        let toolkit = self.desktop.toolkit(window);
        let (Ok(position), Ok(length)) = (i32::try_from(at.0), i32::try_from(insert_length(&toolkit, text))) else {
            return not_sent("This text is too long.");
        };
        if at.0 != at.1 {
            return not_sent("Text cannot replace a selection here.");
        }
        self.desktop.insert_text(&control.0, position, text, length)
    }

    /// AT-SPI names the active window. The X server decides who gets the keys.
    fn owns_input(&mut self, window: &WindowIdentity) -> bool {
        !self.desktop.person_holds_keys()
            && self.desktop.keyboard_owner() == Some(window.pid)
            && self.desktop.active_window().is_ok_and(|active| active == *window)
    }

    fn chord(&mut self, window: &WindowIdentity, keys: &[String], commit: &WriteCommit) -> Delivery {
        let mapped: Option<Vec<LinuxKeyMapping>> = keys.iter().map(|key| map_linux_key(key)).collect();
        let codes: Option<Vec<u8>> =
            mapped.and_then(|keys| keys.iter().map(|key| self.desktop.keycode(key.x11_keysym)).collect());
        let Some(codes) = codes else {
            return not_sent("Your keyboard layout does not have this key.");
        };
        if !self.owns_input(window) || !commit.still_active() {
            return not_sent("The keyboard is in use elsewhere. Nothing was sent.");
        }
        for code in codes {
            // A chord cut short by Stop is let go below and reported as unknown.
            self.held_keys.push(code);
            if !commit.still_active() || self.desktop.key(code, true).is_err() {
                self.release_inputs();
                return Delivery::Unknown;
            }
        }
        while let Some(code) = self.held_keys.pop() {
            if self.desktop.key(code, false).is_err() {
                self.held_keys.push(code);
                self.release_inputs();
                return Delivery::Unknown;
            }
        }
        Delivery::Delivered
    }

    fn click(&mut self, window: &WindowIdentity, x: i32, y: i32, commit: &WriteCommit) -> Delivery {
        if !self.owns_input(window) || !commit.still_active() {
            return not_sent("The mouse or another window is in use. Nothing was sent.");
        }
        if self.desktop.move_pointer(x, y).is_err() {
            return Delivery::Unknown;
        }
        if !commit.still_active() {
            return Delivery::Unknown;
        }
        self.held_button = true;
        let pressed = self.desktop.primary_button(true).is_ok();
        let released = self.release_button();
        if pressed && released {
            Delivery::Delivered
        } else {
            Delivery::Unknown
        }
    }

    fn release_button(&mut self) -> bool {
        if self.held_button && self.desktop.primary_button(false).is_ok() {
            self.held_button = false;
        }
        !self.held_button
    }
}

impl<D: LinuxDesktop> PlatformExecutor for LinuxExecutor<D> {
    fn platform_name(&self) -> &'static str {
        "linux"
    }

    fn supports(&self, class: InputClass) -> Result<(), String> {
        match class {
            InputClass::Semantic | InputClass::Insertion => Ok(()),
            InputClass::Keyboard | InputClass::Pointer if self.desktop.has_input_device() => Ok(()),
            InputClass::Keyboard | InputClass::Pointer => Err(WAYLAND_INPUT_GAP.into()),
        }
    }

    fn takeover_monitor_healthy(&self) -> bool {
        self.desktop.takeover_monitor_healthy()
    }

    fn foreground_window(&mut self) -> Result<WindowIdentity, PlatformError> {
        self.desktop.active_window()
    }

    fn window(&mut self, known: &WindowIdentity) -> Result<WindowIdentity, PlatformError> {
        self.desktop.window(&known.window)
    }

    fn scan(&mut self, window: &WindowIdentity) -> Result<WindowScan, PlatformError> {
        let (objects, complete) = self.desktop.objects(window)?;
        let controls = objects
            .iter()
            // A password box counts even when it is out of view.
            .filter(|object| (object.has(state::SHOWING) && object.has(state::VISIBLE)) || is_password(object))
            .map(control_state)
            .collect();
        Ok(WindowScan { controls, complete })
    }

    fn read_control(&mut self, _window: &WindowIdentity, control: &ControlHandle) -> Result<ControlState, PlatformError> {
        self.desktop.object(&control.0).map(|object| control_state(&object))
    }

    fn hit_test(&mut self, window: &WindowIdentity, x: i32, y: i32) -> Result<Option<ControlHandle>, PlatformError> {
        // A click on a button usually lands on the text or picture inside it.
        Ok(self
            .desktop
            .objects_at(window, x, y)?
            .iter()
            .find(|object| !matches!(role(object), Role::StaticText | Role::Group))
            .map(|object| ControlHandle(object.handle.clone())))
    }

    fn perform(&mut self, window: &WindowIdentity, op: &NativeOp, commit: WriteCommit) -> Delivery {
        if !commit.still_active() {
            return not_sent("Stopped before the action. Nothing was sent.");
        }
        match op {
            NativeOp::Press { control, method } => self.press(control, *method),
            NativeOp::Focus { control } => self.desktop.grab_focus(&control.0),
            NativeOp::SetValue { control, text } => self.desktop.set_text(&control.0, text),
            NativeOp::Insert { control, text, selection } => self.insert(window, control, text, *selection),
            NativeOp::Chord(chord) => self.chord(window, &chord.keys(), &commit),
            NativeOp::Click { x, y, .. } => self.click(window, *x, *y, &commit),
        }
    }

    fn release_inputs(&mut self) -> usize {
        let mut released = usize::from(self.held_button);
        self.release_button();
        let desktop = &mut self.desktop;
        let held = self.held_keys.len();
        self.held_keys.retain(|&code| desktop.key(code, false).is_err());
        released += held - self.held_keys.len();
        released
    }
}

/// The key that gives this symbol without Shift in the layout in use. `map`
/// lists `per_key` symbols for every key: two for the first layout, then two
/// for the second.
pub fn find_keycode(map: &[u32], per_key: usize, first: u8, layout: usize, keysym: u32) -> Option<u8> {
    if per_key == 0 || layout > 1 {
        return None;
    }
    let index = map.chunks(per_key).position(|key| {
        let own = key.get(layout * 2).copied().unwrap_or(0);
        // A key without symbols in the second layout keeps those of the first.
        let used = if own == 0 { key[0] } else { own };
        used == keysym
    })?;
    u8::try_from(usize::from(first) + index).ok()
}

/// Programs can report positions in enlarged units. A click is only aimed when
/// the window has about the same place and size for the X server. Shadows and
/// title bars explain small differences.
pub fn same_scale(reported: Bounds, actual: Bounds) -> bool {
    let size = |one: i32, other: i32| one > 0 && other > 0 && one.abs_diff(other) <= 120 && {
        let (one, other) = (i64::from(one), i64::from(other));
        one * 5 < other * 6 && other * 5 < one * 6
    };
    size(reported.width, actual.width)
        && size(reported.height, actual.height)
        && reported.x.abs_diff(actual.x) <= 60
        && reported.y.abs_diff(actual.y) <= 60
}

fn not_sent(reason: &str) -> Delivery {
    Delivery::NotSent(reason.into())
}

/// ATK counts the bytes of inserted text and Qt counts its UTF-16 units.
fn insert_length(toolkit: &str, text: &str) -> usize {
    if toolkit.to_ascii_lowercase().contains("qt") {
        text.encode_utf16().count()
    } else {
        text.len()
    }
}

pub fn is_password(object: &AtSpiObject) -> bool {
    let entry = matches!(object.role.as_str(), "entry" | "text" | "editbar") || object.has(state::EDITABLE);
    object.role == "password text" || (entry && object.name.to_lowercase().contains("password"))
}

fn role(object: &AtSpiObject) -> Role {
    match object.role.as_str() {
        "push button" | "button" | "toggle button" => Role::Button,
        "push button menu" => Role::PopUpButton,
        "check box" | "switch" => Role::CheckBox,
        "radio button" => Role::RadioButton,
        "page tab" => Role::Tab,
        "link" => Role::Link,
        "password text" => Role::TextField,
        "combo box" | "autocomplete" if object.has(state::EDITABLE) => Role::ComboBox,
        "combo box" | "autocomplete" => Role::PopUpButton,
        "menu item" | "check menu item" | "radio menu item" | "tearoff menu item" => Role::MenuItem,
        "menu" => Role::MenuBarItem,
        "list item" | "table cell" | "table row" | "tree item" | "icon" => Role::Cell,
        "slider" | "spin button" | "scroll bar" => Role::Slider,
        "document web" | "document frame" => Role::WebArea,
        "terminal" => Role::TextArea,
        "label" | "static" | "heading" | "caption" => Role::StaticText,
        _ if object.has(state::EDITABLE) && object.has(state::MULTI_LINE) => Role::TextArea,
        _ if object.has(state::EDITABLE) => Role::TextField,
        "entry" => Role::TextField,
        "text" | "paragraph" => Role::StaticText,
        _ => Role::Group,
    }
}

/// The position of the ordinary press among the object's actions, and what it
/// would do now.
fn press_action(object: &AtSpiObject) -> Option<(i32, PressMethod)> {
    const PRESSES: &[&str] = &["click", "press", "activate", "jump", "toggle", "select", "switch", "expand or contract"];
    let index = object.actions.iter().position(|name| PRESSES.contains(&name.to_lowercase().as_str()))?;
    let method = match role(object) {
        Role::Tab | Role::RadioButton => PressMethod::Select,
        Role::CheckBox => PressMethod::Toggle,
        _ if object.role == "toggle button" || object.role == "check menu item" => PressMethod::Toggle,
        _ if object.has(state::EXPANDABLE) && object.has(state::EXPANDED) => PressMethod::Collapse,
        _ if object.has(state::EXPANDABLE) => PressMethod::Expand,
        _ => PressMethod::Invoke,
    };
    Some((i32::try_from(index).ok()?, method))
}

pub fn control_state(object: &AtSpiObject) -> ControlState {
    let role = role(object);
    let secure = is_password(object);
    let on = object.has(state::CHECKED) || object.has(state::PRESSED);
    let press = press_action(object).map(|(_, method)| method);
    let editable = role.is_editor() && object.has(state::EDITABLE) && !object.has(state::READ_ONLY) && !secure;
    let value = if secure { None } else { object.text.as_deref().map(normalize_newlines) };
    // Offsets count the original characters. They only agree with the value
    // shown to the engine when no line ending was shortened.
    let same_offsets = value == object.text;
    let selection = object.selection.or_else(|| object.caret.map(|caret| (caret, caret)));
    let state = ControlState::new(object.handle.clone(), role, object.name.clone());
    ControlState {
        bounds: object.bounds,
        enabled: object.has(state::ENABLED) && object.has(state::SENSITIVE),
        focused: object.has(state::FOCUSED),
        secure,
        web: object.in_web_page || role == Role::WebArea,
        in_dialog: object.in_dialog,
        is_default: object.has(state::IS_DEFAULT),
        toggled: (press == Some(PressMethod::Toggle) && !object.has(state::INDETERMINATE)).then_some(on),
        selected: (press == Some(PressMethod::Select)).then_some(object.has(state::SELECTED) || on),
        expanded: object.has(state::EXPANDABLE).then_some(object.has(state::EXPANDED)),
        selection: if secure { None } else { selection.filter(|_| same_offsets) },
        // An editor is given the keyboard. Its "activate" would submit it.
        press: press.filter(|_| !role.is_editor() && !secure),
        accepts_focus: object.has(state::FOCUSABLE),
        accepts_value: editable && object.editable_text && value.is_some(),
        accepts_insertion: editable && object.editable_text && selection.is_some_and(|(start, end)| start == end),
        value,
        ..state
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn object(role: &str, extra: &[u32]) -> AtSpiObject {
        AtSpiObject {
            handle: ":1.5|/a/1".into(),
            role: role.into(),
            name: "Name".into(),
            states: states(&[state::ENABLED, state::SENSITIVE, state::SHOWING, state::VISIBLE]) | states(extra),
            ..Default::default()
        }
    }

    #[test]
    fn password_boxes_are_secure_and_lose_their_contents() {
        for (role, name) in [("password text", "Pass"), ("entry", "Your Password")] {
            let mut raw = object(role, &[state::EDITABLE]);
            raw.name = name.into();
            raw.text = Some("hunter2".into());
            raw.caret = Some(7);
            raw.editable_text = true;
            let control = control_state(&raw);
            assert!(control.secure && !control.accepts_value && !control.accepts_insertion);
            assert!(!format!("{control:?}").contains("hunter2"));
            assert_eq!(control.selection, None);
        }
        let mut button = object("push button", &[]);
        button.name = "Show password".into();
        assert!(!control_state(&button).secure);
    }

    #[test]
    fn presses_follow_the_role_and_current_state() {
        let method = |role: &str, extra: &[u32]| {
            let mut raw = object(role, extra);
            raw.actions = vec!["show menu".into(), "Click".into()];
            assert!(press_action(&raw).is_none_or(|(index, _)| index == 1));
            let control = control_state(&raw);
            (control.press, control.toggled, control.selected, control.expanded)
        };
        use PressMethod::*;
        assert_eq!(method("button", &[]), (Some(Invoke), None, None, None));
        assert_eq!(method("check box", &[state::CHECKED]), (Some(Toggle), Some(true), None, None));
        assert_eq!(method("check box", &[state::INDETERMINATE]), (Some(Toggle), None, None, None));
        assert_eq!(method("toggle button", &[]), (Some(Toggle), Some(false), None, None));
        assert_eq!(method("page tab", &[state::SELECTED]), (Some(Select), None, Some(true), None));
        assert_eq!(method("tree item", &[state::EXPANDABLE]), (Some(Expand), None, None, Some(false)));
        // "activate" on a text field usually submits it.
        assert_eq!(method("entry", &[state::EDITABLE]).0, None);
        let mut unknown = object("button", &[]);
        unknown.actions = vec!["delete forever".into()];
        assert_eq!(control_state(&unknown).press, None);
    }

    #[test]
    fn a_selection_shortened_line_ending_or_read_only_field_blocks_insertion() {
        let field = |change: &dyn Fn(&mut AtSpiObject)| {
            let mut raw = object("text", &[state::EDITABLE, state::MULTI_LINE]);
            raw.text = Some("ab".into());
            raw.caret = Some(1);
            raw.editable_text = true;
            change(&mut raw);
            control_state(&raw)
        };
        assert!(field(&|_| {}).accepts_insertion);
        assert!(!field(&|raw| raw.selection = Some((0, 2))).accepts_insertion);
        assert!(!field(&|raw| raw.states |= states(&[state::READ_ONLY])).accepts_insertion);
        assert!(!field(&|raw| raw.editable_text = false).accepts_insertion);
        assert_eq!(field(&|raw| raw.text = Some("a\r\nb".into())).selection, None);
    }

    #[test]
    fn insert_length_matches_the_toolkit() {
        assert_eq!(insert_length("gtk", "नमस्ते"), 18);
        assert_eq!(insert_length("Gecko", "é"), 2);
        assert_eq!(insert_length("Qt", "नमस्ते"), 6);
        assert_eq!(insert_length("Qt", "😀"), 2);
    }

    #[test]
    fn keys_are_found_in_the_layout_in_use_and_never_with_shift() {
        // Key 8: a/A and Cyrillic. Key 9: Return in one layout. Key 10: 1/!.
        let map = [0x61, 0x41, 0x6C6, 0x6E6, 0xFF0D, 0, 0, 0, 0x31, 0x21, 0x31, 0x21];
        let find = |layout, keysym| find_keycode(&map, 4, 8, layout, keysym);
        assert_eq!(find(0, 0x61), Some(8));
        assert_eq!(find(1, 0x61), None);
        assert_eq!(find(1, 0xFF0D), Some(9));
        assert_eq!(find(0, 0x21), None);
        assert_eq!(find(2, 0x61), None);
        assert_eq!(find_keycode(&map, 0, 8, 0, 0x61), None);
    }

    #[test]
    fn an_enlarged_or_moved_window_is_not_clicked() {
        let at = |x, width, height| Bounds { x, y: 50, width, height };
        assert!(same_scale(at(100, 800, 600), at(90, 852, 652)));
        assert!(!same_scale(at(100, 800, 600), at(200, 1600, 1200)));
        assert!(!same_scale(at(100, 80, 60), at(100, 160, 120)));
        assert!(!same_scale(at(0, 800, 600), at(300, 800, 600)));
        assert!(!same_scale(Bounds::default(), Bounds::default()));
    }
}
