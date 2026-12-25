//! Windows adapter for the shared desktop executor.
//!
//! UI Automation reads the window, presses controls and sets values. Inserted
//! text, shortcuts and clicks use `SendInput`. [`WindowsDesktop`] is the whole
//! boundary to the system, so everything above it is tested on any computer.

use crate::win_keys::{map_key_name_to_vk, VK_DELETE, VK_DOWN, VK_PRIOR, VK_RETURN, VK_TAB};
use canopy_client_core::executor::{
    normalize_newlines, Bounds, ControlHandle, ControlState, Delivery, InputClass, NativeOp, PlatformError,
    PlatformExecutor, PressMethod, Role, WindowIdentity, WindowScan, WriteCommit,
};

/// UI Automation control type numbers.
pub mod control_type {
    pub const BUTTON: i32 = 50000;
    pub const CHECK_BOX: i32 = 50002;
    pub const COMBO_BOX: i32 = 50003;
    pub const EDIT: i32 = 50004;
    pub const HYPERLINK: i32 = 50005;
    pub const IMAGE: i32 = 50006;
    pub const LIST_ITEM: i32 = 50007;
    pub const MENU_ITEM: i32 = 50011;
    pub const RADIO_BUTTON: i32 = 50013;
    pub const SCROLL_BAR: i32 = 50014;
    pub const SLIDER: i32 = 50015;
    pub const SPINNER: i32 = 50016;
    pub const TAB_ITEM: i32 = 50019;
    pub const TEXT: i32 = 50020;
    pub const TREE_ITEM: i32 = 50024;
    pub const DATA_ITEM: i32 = 50029;
    pub const DOCUMENT: i32 = 50030;
    pub const SPLIT_BUTTON: i32 = 50031;
}

/// One UI Automation element. The text fields must not be read for a password box.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct UiaObject {
    /// Runtime id.
    pub handle: String,
    pub control_type: i32,
    pub name: String,
    pub bounds: Bounds,
    pub enabled: bool,
    pub offscreen: bool,
    pub focused: bool,
    pub focusable: bool,
    pub password: bool,
    pub multi_line: bool,
    pub in_web_page: bool,
    pub in_dialog: bool,
    pub is_default: bool,
    pub value: Option<String>,
    /// `ValuePattern` exists and is not read-only.
    pub value_writable: bool,
    /// Text before the selection and the selected text, for exactly one selection.
    pub selection: Option<(String, String)>,
    pub invoke: bool,
    /// `TogglePattern` state: 0 off, 1 on, 2 mixed.
    pub toggle: Option<i32>,
    /// `SelectionItemPattern`.
    pub selected: Option<bool>,
    /// `ExpandCollapsePattern` state: 0 collapsed, 1 expanded, 2 partly, 3 leaf.
    pub expand: Option<i32>,
}

/// One event for `SendInput`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum InputEvent {
    Key { vk: u16, extended: bool, up: bool },
    /// One UTF-16 unit typed without a key.
    Unicode { unit: u16, up: bool },
    /// Position on the virtual screen, from 0 to 65535.
    Move { x: i32, y: i32 },
    Button { secondary: bool, up: bool },
}

/// The system calls. A writing method is called at most once per operation.
pub trait WindowsDesktop {
    fn foreground_window(&mut self) -> Result<WindowIdentity, PlatformError>;
    fn window(&mut self, window: &str) -> Result<WindowIdentity, PlatformError>;
    /// Every element, and whether all of them could be read.
    fn elements(&mut self, window: &WindowIdentity) -> Result<(Vec<UiaObject>, bool), PlatformError>;
    /// The current state of an element from the latest reading.
    fn element(&mut self, handle: &str) -> Result<UiaObject, PlatformError>;
    /// The element under a point first, then each of its parents.
    fn elements_at(&mut self, window: &WindowIdentity, x: i32, y: i32) -> Result<Vec<UiaObject>, PlatformError>;

    fn press(&mut self, handle: &str, method: PressMethod) -> Delivery;
    fn set_focus(&mut self, handle: &str) -> Delivery;
    fn set_value(&mut self, handle: &str, text: &str) -> Delivery;

    /// All monitors together, in physical pixels.
    fn virtual_screen(&self) -> Bounds;
    fn buttons_swapped(&self) -> bool;
    /// Any modifier or mouse button is physically down.
    fn person_holds_keys(&mut self) -> bool;
    fn takeover_monitor_healthy(&self) -> bool;
    /// How many events the system accepted, counted from the first.
    fn send_input(&mut self, events: &[InputEvent]) -> usize;
}

pub struct WindowsExecutor<D: WindowsDesktop> {
    desktop: D,
    /// Releases that are still owed to the system.
    held: Vec<InputEvent>,
}

/// Small enough that Stop interrupts long text almost at once.
const TEXT_CHUNK: usize = 32;

impl<D: WindowsDesktop> WindowsExecutor<D> {
    pub fn new(desktop: D) -> Self {
        Self { desktop, held: Vec::new() }
    }

    pub fn desktop(&self) -> &D {
        &self.desktop
    }

    pub fn desktop_mut(&mut self) -> &mut D {
        &mut self.desktop
    }

    /// The last check before input that goes wherever the keyboard is.
    fn ready(&mut self, window: &WindowIdentity, commit: &WriteCommit) -> Result<(), &'static str> {
        if self.desktop.person_holds_keys() {
            return Err("A key or mouse button is being held. Nothing was sent.");
        }
        if !self.desktop.foreground_window().is_ok_and(|front| front == *window) {
            return Err("Another window came to the front. Nothing was sent.");
        }
        if !commit.still_active() {
            return Err("Stopped before the action. Nothing was sent.");
        }
        Ok(())
    }

    /// `SendInput` puts one call into the input stream without a gap.
    fn send(&mut self, events: &[InputEvent]) -> Delivery {
        let accepted = self.desktop.send_input(events).min(events.len());
        if accepted == events.len() {
            return Delivery::Delivered;
        }
        if accepted == 0 {
            return not_sent("Windows did not accept the input. Nothing was sent.");
        }
        self.held.extend(outstanding(&events[..accepted]));
        self.release_inputs();
        Delivery::Unknown
    }

    fn insert(&mut self, window: &WindowIdentity, control: &ControlHandle, text: &str, commit: &WriteCommit) -> Delivery {
        let Ok(object) = self.desktop.element(&control.0) else {
            return not_sent("The field is gone.");
        };
        if !object.focused {
            return not_sent("The field no longer has the keyboard. Nothing was sent.");
        }
        let text = normalize_newlines(text);
        // In a form or a chat box these keys submit or move on, and the rest
        // of the text would land somewhere else.
        if text.contains(['\n', '\t']) && (role(&object) != Role::TextArea || object.in_web_page) {
            return not_sent("Line breaks and tabs cannot be typed safely in this field.");
        }
        let characters: Vec<char> = text.chars().collect();
        for (index, chunk) in characters.chunks(TEXT_CHUNK).enumerate() {
            if index == 0 {
                if let Err(reason) = self.ready(window, commit) {
                    return not_sent(reason);
                }
            } else if !commit.still_active()
                || !self.desktop.foreground_window().is_ok_and(|front| front.same_window(window))
                || !self.desktop.element(&control.0).is_ok_and(|now| now.focused)
            {
                return Delivery::Unknown;
            }
            match self.send(&text_events(chunk)) {
                Delivery::Delivered => {}
                Delivery::NotSent(_) if index > 0 => return Delivery::Unknown,
                other => return other,
            }
        }
        Delivery::Delivered
    }

    fn click(&mut self, x: i32, y: i32) -> Delivery {
        let Some((x, y)) = absolute(self.desktop.virtual_screen(), x, y) else {
            return not_sent("This control is outside the screen.");
        };
        let secondary = self.desktop.buttons_swapped();
        self.send(&[
            InputEvent::Move { x, y },
            InputEvent::Button { secondary, up: false },
            InputEvent::Button { secondary, up: true },
        ])
    }

    fn chord(&mut self, keys: &[String]) -> Delivery {
        match chord_events(keys) {
            Some(events) => self.send(&events),
            None => not_sent("Unknown shortcut."),
        }
    }
}

impl<D: WindowsDesktop> PlatformExecutor for WindowsExecutor<D> {
    fn platform_name(&self) -> &'static str {
        "windows"
    }

    fn supports(&self, _class: InputClass) -> Result<(), String> {
        Ok(())
    }

    fn takeover_monitor_healthy(&self) -> bool {
        self.desktop.takeover_monitor_healthy()
    }

    fn foreground_window(&mut self) -> Result<WindowIdentity, PlatformError> {
        self.desktop.foreground_window()
    }

    fn window(&mut self, known: &WindowIdentity) -> Result<WindowIdentity, PlatformError> {
        self.desktop.window(&known.window)
    }

    fn scan(&mut self, window: &WindowIdentity) -> Result<WindowScan, PlatformError> {
        let (objects, complete) = self.desktop.elements(window)?;
        // A password box counts even when it is scrolled out of view.
        let controls =
            objects.iter().filter(|object| !object.offscreen || is_password(object)).map(control_state).collect();
        Ok(WindowScan { controls, complete })
    }

    fn read_control(&mut self, _window: &WindowIdentity, control: &ControlHandle) -> Result<ControlState, PlatformError> {
        self.desktop.element(&control.0).map(|object| control_state(&object))
    }

    fn hit_test(&mut self, window: &WindowIdentity, x: i32, y: i32) -> Result<Option<ControlHandle>, PlatformError> {
        // A click on a button usually lands on the text or picture inside it.
        Ok(self
            .desktop
            .elements_at(window, x, y)?
            .iter()
            .find(|object| !matches!(role(object), Role::StaticText | Role::Group))
            .map(|object| ControlHandle(object.handle.clone())))
    }

    fn perform(&mut self, window: &WindowIdentity, op: &NativeOp, commit: WriteCommit) -> Delivery {
        if !commit.still_active() {
            return not_sent("Stopped before the action. Nothing was sent.");
        }
        match op {
            NativeOp::Press { control, method } => match self.desktop.element(&control.0) {
                Ok(object) if press_method(&object) == Some(*method) => self.desktop.press(&control.0, *method),
                _ => not_sent("The control no longer offers this action."),
            },
            NativeOp::Focus { control } => self.desktop.set_focus(&control.0),
            NativeOp::SetValue { control, text } => self.desktop.set_value(&control.0, text),
            // Typing replaces the selection by itself, as the engine expects.
            NativeOp::Insert { control, text, .. } => self.insert(window, control, text, &commit),
            NativeOp::Chord(_) | NativeOp::Click { .. } => {
                if let Err(reason) = self.ready(window, &commit) {
                    return not_sent(reason);
                }
                match op {
                    NativeOp::Click { x, y, .. } => self.click(*x, *y),
                    NativeOp::Chord(chord) => self.chord(&chord.keys()),
                    _ => unreachable!("matched above"),
                }
            }
        }
    }

    fn release_inputs(&mut self) -> usize {
        let desktop = &mut self.desktop;
        let held = self.held.len();
        self.held.retain(|release| desktop.send_input(&[*release]) == 0);
        held - self.held.len()
    }
}

fn not_sent(reason: &str) -> Delivery {
    Delivery::NotSent(reason.into())
}

fn key(vk: u16, up: bool) -> InputEvent {
    // Without this flag Windows takes these for the number pad.
    let extended = (VK_PRIOR..=VK_DOWN).contains(&vk) || vk == VK_DELETE;
    InputEvent::Key { vk, extended, up }
}

fn chord_events(keys: &[String]) -> Option<Vec<InputEvent>> {
    let codes: Vec<u16> = keys.iter().map(|name| map_key_name_to_vk(name)).collect::<Option<_>>()?;
    let down = codes.iter().map(|&vk| key(vk, false));
    Some(down.chain(codes.iter().rev().map(|&vk| key(vk, true))).collect())
}

fn text_events(text: &[char]) -> Vec<InputEvent> {
    let mut events = Vec::new();
    for &character in text {
        match character {
            '\n' => events.extend([key(VK_RETURN, false), key(VK_RETURN, true)]),
            '\t' => events.extend([key(VK_TAB, false), key(VK_TAB, true)]),
            _ => {
                for unit in character.encode_utf16(&mut [0; 2]) {
                    let unit = *unit;
                    events.extend([InputEvent::Unicode { unit, up: false }, InputEvent::Unicode { unit, up: true }]);
                }
            }
        }
    }
    events
}

/// The releases, last pressed first, for everything these events left down.
fn outstanding(events: &[InputEvent]) -> Vec<InputEvent> {
    let mut held: Vec<InputEvent> = Vec::new();
    for event in events {
        let release = match *event {
            InputEvent::Key { vk, extended, .. } => InputEvent::Key { vk, extended, up: true },
            InputEvent::Unicode { unit, .. } => InputEvent::Unicode { unit, up: true },
            InputEvent::Button { secondary, .. } => InputEvent::Button { secondary, up: true },
            InputEvent::Move { .. } => continue,
        };
        if release == *event {
            held.retain(|other| *other != release);
        } else {
            held.insert(0, release);
        }
    }
    held
}

/// Windows turns the number back into `n * size / 65536`, rounded down.
fn absolute(screen: Bounds, x: i32, y: i32) -> Option<(i32, i32)> {
    let axis = |at: i32, start: i32, size: i32| {
        let offset = i64::from(at) - i64::from(start);
        let size = i64::from(size);
        (size > 0 && (0..size).contains(&offset)).then(|| ((offset * 65_536 + size - 1) / size) as i32)
    };
    Some((axis(x, screen.x, screen.width)?, axis(y, screen.y, screen.height)?))
}

pub fn is_password(object: &UiaObject) -> bool {
    use control_type::*;
    object.password
        || (matches!(object.control_type, EDIT | COMBO_BOX | DOCUMENT)
            && object.name.to_lowercase().contains("password"))
}

fn role(object: &UiaObject) -> Role {
    use control_type::*;
    match object.control_type {
        BUTTON => Role::Button,
        SPLIT_BUTTON => Role::PopUpButton,
        CHECK_BOX => Role::CheckBox,
        RADIO_BUTTON => Role::RadioButton,
        TAB_ITEM => Role::Tab,
        HYPERLINK => Role::Link,
        COMBO_BOX if object.value_writable => Role::ComboBox,
        COMBO_BOX => Role::PopUpButton,
        MENU_ITEM => Role::MenuItem,
        LIST_ITEM | TREE_ITEM | DATA_ITEM => Role::Cell,
        SLIDER | SPINNER | SCROLL_BAR => Role::Slider,
        DOCUMENT if object.in_web_page && !object.value_writable => Role::WebArea,
        DOCUMENT => Role::TextArea,
        EDIT if object.multi_line => Role::TextArea,
        EDIT => Role::TextField,
        TEXT | IMAGE => Role::StaticText,
        _ => Role::Group,
    }
}

fn press_method(object: &UiaObject) -> Option<PressMethod> {
    use control_type::*;
    let role = role(object);
    if role.is_editor() || is_password(object) {
        return None;
    }
    let toggle = object.toggle.map(|_| PressMethod::Toggle);
    let select = object.selected.map(|_| PressMethod::Select);
    let expand = match object.expand {
        Some(0) => Some(PressMethod::Expand),
        Some(1) => Some(PressMethod::Collapse),
        _ => None,
    };
    let invoke = object.invoke.then_some(PressMethod::Invoke);
    match object.control_type {
        TAB_ITEM | RADIO_BUTTON | LIST_ITEM => select.or(invoke),
        CHECK_BOX => toggle,
        // The main part of a split button is its ordinary action.
        SPLIT_BUTTON => invoke.or(expand),
        _ => expand.or(invoke).or(toggle).or(select),
    }
}

pub fn control_state(object: &UiaObject) -> ControlState {
    let role = role(object);
    let secure = is_password(object);
    let press = press_method(object);
    let value = if secure { None } else { object.value.as_deref().map(normalize_newlines) };
    let selection = value.as_deref().and_then(|value| {
        let (before, selected) = object.selection.as_ref()?;
        let (before, selected) = (normalize_newlines(before), normalize_newlines(selected));
        // Offsets from the text pattern are only useful in the same text.
        value.strip_prefix(before.as_str())?.strip_prefix(selected.as_str())?;
        let start = before.chars().count();
        Some((start, start + selected.chars().count()))
    });
    let editable = role.is_editor() && object.value_writable && !secure;
    let state = ControlState::new(object.handle.clone(), role, object.name.clone());
    ControlState {
        bounds: object.bounds,
        enabled: object.enabled,
        focused: object.focused,
        secure,
        web: object.in_web_page,
        in_dialog: object.in_dialog,
        is_default: object.is_default,
        toggled: match object.toggle {
            Some(0) => Some(false),
            Some(1) => Some(true),
            _ => None,
        },
        selected: object.selected,
        expanded: match object.expand {
            Some(0) => Some(false),
            Some(1) => Some(true),
            _ => None,
        },
        selection,
        press,
        accepts_focus: object.focusable,
        accepts_value: editable && value.is_some(),
        accepts_insertion: editable && selection.is_some(),
        value,
        ..state
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn object(control_type: i32) -> UiaObject {
        UiaObject { handle: "1.2".into(), control_type, name: "Name".into(), enabled: true, ..Default::default() }
    }

    #[test]
    fn password_boxes_are_secure_and_lose_their_contents() {
        for (password, name) in [(true, "Pass"), (false, "Your Password")] {
            let control = control_state(&UiaObject {
                password,
                name: name.into(),
                value: Some("hunter2".into()),
                value_writable: true,
                selection: Some(("hunter2".into(), String::new())),
                ..object(control_type::EDIT)
            });
            assert!(control.secure && !control.accepts_value && !control.accepts_insertion);
            assert!(!format!("{control:?}").contains("hunter2"));
        }
    }

    #[test]
    fn presses_use_the_pattern_that_matches_the_control() {
        use control_type::*;
        use PressMethod::*;
        let all = |kind| UiaObject {
            invoke: true,
            toggle: Some(0),
            selected: Some(false),
            expand: Some(0),
            ..object(kind)
        };
        for (kind, method) in [
            (TAB_ITEM, Some(Select)),
            (LIST_ITEM, Some(Select)),
            (CHECK_BOX, Some(Toggle)),
            (SPLIT_BUTTON, Some(Invoke)),
            (TREE_ITEM, Some(Expand)),
            (EDIT, None),
        ] {
            assert_eq!(press_method(&all(kind)), method, "{kind}");
        }
        let open = UiaObject { expand: Some(1), ..object(MENU_ITEM) };
        assert_eq!(press_method(&open), Some(Collapse));
        let leaf = UiaObject { expand: Some(3), invoke: true, ..object(MENU_ITEM) };
        assert_eq!(press_method(&leaf), Some(Invoke));
        let mixed = control_state(&UiaObject { toggle: Some(2), ..object(CHECK_BOX) });
        assert_eq!(mixed.toggled, None);
    }

    #[test]
    fn selection_offsets_count_characters_after_line_endings_are_shortened() {
        let field = |value: &str, before: &str, selected: &str| {
            control_state(&UiaObject {
                value: Some(value.into()),
                value_writable: true,
                selection: Some((before.into(), selected.into())),
                ..object(control_type::DOCUMENT)
            })
        };
        assert_eq!(field("é\r\n😀b", "é\r", "😀").selection, Some((2, 3)));
        let other = field("abc", "x", "");
        assert!(other.selection.is_none() && !other.accepts_insertion);
    }

    #[test]
    fn absolute_positions_return_to_the_same_pixel() {
        for screen in [
            Bounds { x: 0, y: 0, width: 1920, height: 1080 },
            Bounds { x: -2560, y: -300, width: 6400, height: 2881 },
        ] {
            for x in screen.x..screen.x + screen.width {
                let (n, _) = absolute(screen, x, screen.y).unwrap();
                assert!((0..=65_535).contains(&n));
                assert_eq!(screen.x + ((i64::from(n) * i64::from(screen.width)) >> 16) as i32, x);
            }
            assert_eq!(absolute(screen, screen.x - 1, screen.y), None);
            assert_eq!(absolute(screen, screen.x, screen.y + screen.height), None);
        }
    }

    #[test]
    fn outstanding_releases_undo_only_what_is_down() {
        let events = chord_events(&["ctrl".into(), "shift".into(), "s".into()]).unwrap();
        assert_eq!(outstanding(&events), []);
        assert_eq!(outstanding(&events[..2]), [key(0x10, true), key(0x11, true)]);
        assert_eq!(outstanding(&events[..4]), [key(0x10, true), key(0x11, true)]);
        assert!(matches!(key(0x25, false), InputEvent::Key { extended: true, .. }));
        assert!(matches!(key(0x20, false), InputEvent::Key { extended: false, .. }));
    }
}
