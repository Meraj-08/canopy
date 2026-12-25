//! What an operating system must provide. Adapters read and send; they never
//! decide whether an action is allowed, already done or worth trying again.

use super::authority::WriteCommit;

/// One window of one running process. A reused process number has another
/// start time, and a reused window shows another title.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct WindowIdentity {
    pub pid: u32,
    pub process_start: u64,
    /// Opaque native window reference.
    pub window: String,
    /// The program's own file name, such as `notepad.exe` or `gedit`.
    pub app_id: String,
    pub title: String,
}

impl WindowIdentity {
    /// The same native window. Its title may have changed, for example because
    /// an edit marked the document as unsaved.
    pub fn same_window(&self, other: &Self) -> bool {
        self.pid == other.pid
            && self.process_start == other.process_start
            && self.window == other.window
            && self.app_id == other.app_id
    }
}

/// Opaque native control reference. It never leaves this computer.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct ControlHandle(pub String);

/// The brain plans in one role vocabulary for every operating system.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Role {
    Button,
    CheckBox,
    RadioButton,
    Tab,
    Link,
    TextField,
    TextArea,
    ComboBox,
    PopUpButton,
    Disclosure,
    MenuItem,
    MenuBarItem,
    Cell,
    Slider,
    StaticText,
    WebArea,
    Group,
}

impl Role {
    pub fn wire_name(self) -> &'static str {
        match self {
            Role::Button => "AXButton",
            Role::CheckBox => "AXCheckBox",
            Role::RadioButton => "AXRadioButton",
            Role::Tab => "AXTab",
            Role::Link => "AXLink",
            Role::TextField => "AXTextField",
            Role::TextArea => "AXTextArea",
            Role::ComboBox => "AXComboBox",
            Role::PopUpButton => "AXPopUpButton",
            Role::Disclosure => "AXDisclosureTriangle",
            Role::MenuItem => "AXMenuItem",
            Role::MenuBarItem => "AXMenuBarItem",
            Role::Cell => "AXCell",
            Role::Slider => "AXSlider",
            Role::StaticText => "AXStaticText",
            Role::WebArea => "AXWebArea",
            Role::Group => "AXGroup",
        }
    }

    pub fn is_editor(self) -> bool {
        matches!(self, Role::TextField | Role::TextArea | Role::ComboBox)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub struct Bounds {
    pub x: i32,
    pub y: i32,
    pub width: i32,
    pub height: i32,
}

impl Bounds {
    pub fn center(self) -> Option<(i32, i32)> {
        (self.width > 0 && self.height > 0)
            .then(|| (self.x.saturating_add(self.width / 2), self.y.saturating_add(self.height / 2)))
    }
}

/// How this control accepts a press through accessibility.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum PressMethod {
    Invoke,
    Toggle,
    Select,
    Expand,
    Collapse,
}

/// Everything read about one control at one moment. Two equal states are the
/// proof that the control the brain saw is the one about to receive input.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ControlState {
    pub handle: ControlHandle,
    pub role: Role,
    pub label: String,
    /// Local readback only. Always `None` for a secure control.
    pub value: Option<String>,
    pub bounds: Bounds,
    pub enabled: bool,
    pub focused: bool,
    pub secure: bool,
    /// Drawn by a web page, which chooses its own names and roles.
    pub web: bool,
    pub in_dialog: bool,
    pub is_default: bool,
    pub toggled: Option<bool>,
    pub selected: Option<bool>,
    pub expanded: Option<bool>,
    /// Selected range in characters of `value`.
    pub selection: Option<(usize, usize)>,
    pub press: Option<PressMethod>,
    pub accepts_focus: bool,
    pub accepts_value: bool,
    pub accepts_insertion: bool,
}

impl ControlState {
    pub fn new(handle: impl Into<String>, role: Role, label: impl Into<String>) -> Self {
        Self {
            handle: ControlHandle(handle.into()),
            role,
            label: label.into(),
            value: None,
            bounds: Bounds::default(),
            enabled: true,
            focused: false,
            secure: false,
            web: false,
            in_dialog: false,
            is_default: false,
            toggled: None,
            selected: None,
            expanded: None,
            selection: None,
            press: None,
            accepts_focus: false,
            accepts_value: false,
            accepts_insertion: false,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct WindowScan {
    pub controls: Vec<ControlState>,
    /// False when any part could not be read or a limit was reached. A control
    /// that was not read could be a password box, so nothing is sent then.
    pub complete: bool,
}

/// Modifiers and one key. The Windows and Super keys belong to the system and
/// cannot be expressed.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct Chord {
    pub ctrl: bool,
    pub alt: bool,
    pub shift: bool,
    pub key: String,
}

impl Chord {
    pub fn parse(keys: &str) -> Result<Self, &'static str> {
        if keys.len() > 48 {
            return Err("Unknown shortcut.");
        }
        let mut chord = Self { ctrl: false, alt: false, shift: false, key: String::new() };
        let parts: Vec<String> = keys.split('+').map(|part| part.trim().to_ascii_lowercase()).collect();
        let (key, modifiers) = parts.split_last().ok_or("Unknown shortcut.")?;
        for modifier in modifiers {
            let slot = match modifier.as_str() {
                "ctrl" | "control" => &mut chord.ctrl,
                "alt" | "opt" | "option" => &mut chord.alt,
                "shift" => &mut chord.shift,
                // Command on a Mac is not the Windows key here. Guessing could
                // lock the screen or open a system panel.
                "cmd" | "command" | "win" | "super" | "meta" => {
                    return Err("Canopy does not use system-wide shortcuts.")
                }
                _ => return Err("Unknown shortcut."),
            };
            if std::mem::replace(slot, true) {
                return Err("Unknown shortcut.");
            }
        }
        chord.key = match key.as_str() {
            "enter" => "return",
            "esc" => "escape",
            "back" => "backspace",
            "del" => "delete",
            "pgup" => "pageup",
            "pgdn" => "pagedown",
            other => other,
        }
        .to_string();
        const NAMED: &[&str] = &[
            "return", "escape", "tab", "space", "backspace", "delete", "left", "right", "up", "down",
            "home", "end", "pageup", "pagedown",
        ];
        let single = chord.key.len() == 1 && chord.key.as_bytes()[0].is_ascii_lowercase();
        if single || NAMED.contains(&chord.key.as_str()) {
            Ok(chord)
        } else {
            Err("Unknown shortcut.")
        }
    }

    /// Modifiers first, then the key, in the order they go down.
    pub fn keys(&self) -> Vec<String> {
        let mut keys = Vec::new();
        for (held, name) in [(self.ctrl, "ctrl"), (self.alt, "alt"), (self.shift, "shift")] {
            if held {
                keys.push(name.to_string());
            }
        }
        keys.push(self.key.clone());
        keys
    }

    pub fn canonical(&self) -> String {
        self.keys().join("+")
    }
}

/// One native input.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum NativeOp {
    Press { control: ControlHandle, method: PressMethod },
    Focus { control: ControlHandle },
    /// Replace the whole value.
    SetValue { control: ControlHandle, text: String },
    /// Put text at the current insertion point of the focused control.
    Insert { control: ControlHandle, text: String, selection: (usize, usize) },
    /// Only when accessibility offers no press. The engine hit-tests first.
    Click { control: ControlHandle, x: i32, y: i32 },
    Chord(Chord),
}

/// What a platform can send at all, before any target is considered.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum InputClass {
    Semantic,
    Insertion,
    Keyboard,
    Pointer,
}

impl NativeOp {
    pub fn class(&self) -> InputClass {
        match self {
            NativeOp::Press { .. } | NativeOp::Focus { .. } | NativeOp::SetValue { .. } => InputClass::Semantic,
            NativeOp::Insert { .. } => InputClass::Insertion,
            NativeOp::Chord(_) => InputClass::Keyboard,
            NativeOp::Click { .. } => InputClass::Pointer,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Delivery {
    /// Proven: no part of the input left Canopy.
    NotSent(String),
    /// The system accepted all of it. Its effect is still unknown.
    Delivered,
    /// Some or all of it may have arrived. Any doubt belongs here.
    Unknown,
}

/// A failed read. Reads can be repeated; the engine never repeats a write.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PlatformError(pub String);

impl PlatformError {
    pub fn new(message: impl Into<String>) -> Self {
        Self(message.into())
    }
}

/// Implemented for Linux, Windows and the scripted test desktop.
pub trait PlatformExecutor {
    fn platform_name(&self) -> &'static str;

    /// `Err` explains in plain words why this kind of input is unavailable.
    fn supports(&self, class: InputClass) -> Result<(), String>;

    /// True only while the person's own input is being watched. Drive needs it.
    fn takeover_monitor_healthy(&self) -> bool;

    /// The window that would receive keyboard input now.
    fn foreground_window(&mut self) -> Result<WindowIdentity, PlatformError>;

    /// Read the same native window again, in front or not.
    fn window(&mut self, known: &WindowIdentity) -> Result<WindowIdentity, PlatformError>;

    fn scan(&mut self, window: &WindowIdentity) -> Result<WindowScan, PlatformError>;

    fn read_control(
        &mut self,
        window: &WindowIdentity,
        control: &ControlHandle,
    ) -> Result<ControlState, PlatformError>;

    /// The control that would receive a click at this point.
    fn hit_test(
        &mut self,
        window: &WindowIdentity,
        x: i32,
        y: i32,
    ) -> Result<Option<ControlHandle>, PlatformError>;

    /// Send once. Never retry, fall back to another route or wait for an effect.
    fn perform(&mut self, window: &WindowIdentity, op: &NativeOp, commit: WriteCommit) -> Delivery;

    /// Let go of every key and button still held by Canopy.
    fn release_inputs(&mut self) -> usize;
}

/// Native text uses several line endings for the same line break.
pub fn normalize_newlines(text: &str) -> String {
    text.replace("\r\n", "\n").replace('\r', "\n")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn chords_have_one_spelling_and_no_system_keys() {
        assert_eq!(Chord::parse("Shift+Control+S").unwrap().canonical(), "ctrl+shift+s");
        assert_eq!(Chord::parse("esc").unwrap().canonical(), "escape");
        for refused in ["cmd+s", "win+l", "super+d", "ctrl+ctrl+a", "", "ctrl+", "ctrl+é", "f4", "fn+a"] {
            assert!(Chord::parse(refused).is_err(), "{refused}");
        }
    }

    #[test]
    fn a_reused_process_number_is_another_window() {
        let one = WindowIdentity {
            pid: 7,
            process_start: 1,
            window: "w".into(),
            app_id: "gedit".into(),
            title: "a".into(),
        };
        let edited = WindowIdentity { title: "*a".into(), ..one.clone() };
        let reused = WindowIdentity { process_start: 2, ..one.clone() };
        assert!(one.same_window(&edited) && one != edited);
        assert!(!one.same_window(&reused));
    }
}
