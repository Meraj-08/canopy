//! Which inputs run, which ask first and which never happen.
//!
//! The Mac app recognizes risky words and safe names. Here only exact names of
//! reversible controls run. Every other name asks, in any language, so a word
//! missing from a list can cost one extra question and never a silent send.

use super::platform::{Chord, ControlState, Role};
use crate::request_secrets;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Risk {
    Run,
    Ask(&'static str),
    Refuse(&'static str),
}

impl Risk {
    /// The brain can ask for more care, never less.
    pub fn at_least_ask(self, reason: &'static str) -> Self {
        if self == Risk::Run {
            Risk::Ask(reason)
        } else {
            self
        }
    }
}

const REVERSIBLE: &[&str] = &[
    "back", "go back", "go forward", "forward", "previous", "previous page", "next", "next page", "home", "top",
    "zoom in", "zoom out", "actual size", "zoom to fit", "full screen", "exit full screen", "expand", "collapse",
    "expand all", "collapse all", "more", "more options", "more info", "see more", "see all", "view more",
    "load more", "read more", "view all", "details", "options", "view options", "filter", "filters", "sort",
    "sort by", "menu", "main menu", "sidebar", "toolbar", "list view", "icon view", "grid view", "today", "day",
    "week", "month", "year", "search", "find", "play", "pause", "mute", "bold", "italic", "underline",
    "align left", "align center", "align right", "copy", "select all", "new tab", "new window", "new note",
    "new document", "new folder", "new message", "compose", "show sidebar", "hide sidebar", "show toolbar",
    "hide toolbar", "show status bar", "hide status bar", "show details", "hide details", "show more", "show less",
    "वापस", "पीछे", "पिछला", "और देखें", "अधिक देखें", "विवरण", "विकल्प", "मेनू", "खोज", "खोजें", "अगला", "आगे",
    "कॉपी", "कॉपी करें", "सभी चुनें", "नया टैब", "नई विंडो", "साइडबार दिखाएं", "साइडबार छिपाएं", "wapas", "peeche",
    "aage", "agla", "aur dekho", "khojo", "copy karo", "sab chuno", "naya tab", "nayi window", "sidebar dikhao",
    "sidebar chhupao", "toolbar dikhao", "toolbar chhupao",
];

/// Checkboxes that only show or hide part of a window.
const VIEW_SWITCHES: &[&str] = &[
    "sidebar", "toolbar", "status bar", "line numbers", "ruler", "grid", "show sidebar", "show toolbar",
    "show status bar", "show line numbers", "show ruler", "show grid",
];

const PROTECTED_APPS: &[&str] = &[
    "consent", "logonui", "lockapp", "credentialuibroker", "securityhealth", "winlogon", "useraccountcontrolsettings",
    "polkit", "pinentry", "gcr-prompter", "ssh-askpass", "ksshaskpass", "gnome-screensaver", "kscreenlocker",
    "swaylock", "i3lock", "xscreensaver", "gdm", "sddm", "lightdm", "gnome-keyring", "xdg-desktop-portal",
];

/// These run many different programs under one file name. A permit for one
/// would cover all of them, so none is operated.
const SHARED_HOSTS: &[&str] = &[
    "applicationframehost", "python", "java", "electron", "node", "gjs", "gjs-console", "wine", "xdg-dbus-proxy",
    "bwrap", "mshta", "rundll32", "dllhost", "svchost",
];

/// Typed text can run as a command, or the app may save and run it by itself.
const COMMAND_APPS: &[&str] = &[
    "cmd", "powershell", "pwsh", "windowsterminal", "openconsole", "conhost", "wt", "mintty", "putty", "bash",
    "gnome-terminal", "gnome-terminal-server", "konsole", "xterm", "kitty", "alacritty", "wezterm", "wezterm-gui",
    "ghostty", "foot", "tilix", "terminator", "xfce4-terminal", "ptyxis", "kgx", "code", "code-insiders", "codium",
    "cursor", "devenv", "idea", "idea64", "pycharm", "pycharm64", "zed", "regedit", "mmc", "explorer",
];

const HUMAN_CHECKS: &[&str] = &["captcha", "not a robot", "verify you are human", "human verification"];

const CREDENTIAL_WORDS: &[&str] = &[
    "password", "passcode", "passphrase", "pin", "otp", "cvv", "cvc", "card", "iban", "ssn", "aadhaar", "upi",
    "secret", "token", "credential", "username", "code", "verification", "authentication", "security", "recovery",
    "seed", "account", "key", "pwd", "पासवर्ड", "पिन", "ओटीपी", "कार्ड", "आधार", "कोड", "खाता",
];

fn program(app_id: &str) -> String {
    let lower = app_id.trim().to_lowercase();
    lower.strip_suffix(".exe").unwrap_or(&lower).to_string()
}

pub fn protected_app(app_id: &str) -> bool {
    let id = program(app_id);
    // `python3.12`, `pythonw`, `javaw` and `wine64` are the same hosts.
    let host = id.trim_end_matches(|c: char| c.is_ascii_digit() || c == '.');
    let host = host.strip_suffix('w').unwrap_or(host);
    id.is_empty() || SHARED_HOSTS.contains(&host) || PROTECTED_APPS.iter().any(|name| id.starts_with(name))
}

fn runs_commands(app_id: &str) -> bool {
    COMMAND_APPS.contains(&program(app_id).as_str())
}

/// Case, outer spaces and a trailing ellipsis do not change a name. Anything
/// else, including hidden characters, makes it unknown.
fn phrase(label: &str) -> String {
    label.trim().trim_end_matches(['.', '…', ' ']).to_lowercase()
}

fn common(control: &ControlState, app_id: &str) -> Option<Risk> {
    if control.secure {
        return Some(Risk::Refuse("Canopy does not operate secure fields."));
    }
    if protected_app(app_id) {
        return Some(Risk::Refuse("Canopy does not operate this app."));
    }
    let label = control.label.to_lowercase();
    if HUMAN_CHECKS.iter().any(|check| label.contains(check)) {
        return Some(Risk::Refuse("Complete human verification yourself."));
    }
    None
}

pub fn press(control: &ControlState, app_id: &str) -> Risk {
    if let Some(risk) = common(control, app_id) {
        return risk;
    }
    if control.web || control.role == Role::Link {
        return Risk::Ask("Check that you want to follow this link or use this page control.");
    }
    if control.label.trim().is_empty() {
        return Risk::Ask("This control has no readable name.");
    }
    if control.in_dialog {
        return Risk::Ask("This button answers a dialog.");
    }
    if control.is_default {
        return Risk::Ask("This is the default button and may submit the window.");
    }
    let known = match control.role {
        Role::Button | Role::MenuItem | Role::Disclosure => REVERSIBLE,
        Role::CheckBox => VIEW_SWITCHES,
        // Opening a top menu only shows its commands.
        Role::MenuBarItem => return Risk::Run,
        _ => &[],
    };
    if known.contains(&phrase(&control.label).as_str()) {
        Risk::Run
    } else {
        Risk::Ask("Canopy cannot be sure what this control does.")
    }
}

/// Giving an ordinary field the keyboard changes nothing by itself.
pub fn focus(control: &ControlState, app_id: &str) -> Risk {
    match common(control, app_id) {
        Some(risk) => risk,
        None if control.role.is_editor() => Risk::Run,
        None => Risk::Refuse("Focus requires an ordinary text field."),
    }
}

/// `approved` means the person already agreed to an edit of this very field.
pub fn text(text: &str, field: &ControlState, app_id: &str, replaces: bool, approved: bool) -> Risk {
    if let Some(risk) = common(field, app_id) {
        return risk;
    }
    if !field.role.is_editor() {
        return Risk::Refuse("Text needs an ordinary editable field.");
    }
    if text.is_empty() || text.encode_utf16().count() > 8192 {
        return Risk::Refuse("This text cannot be typed in one step.");
    }
    if text.chars().any(|c| c.is_control() && !matches!(c, '\n' | '\r' | '\t')) {
        return Risk::Refuse("This text contains control characters.");
    }
    if text.chars().any(|c| matches!(c, '\u{202A}'..='\u{202E}' | '\u{2066}'..='\u{2069}')) {
        return Risk::Refuse("This text contains hidden formatting.");
    }
    if request_secrets::blocks(text) {
        return Risk::Refuse("This looks like a password, code or card number. Type it yourself.");
    }
    if runs_commands(app_id) {
        return Risk::Ask("Text in this app can run commands or change files.");
    }
    if text.contains(['\n', '\r', '\t', '\u{2028}', '\u{2029}']) {
        return Risk::Ask("A line break or tab can submit what is typed.");
    }
    let label = field.label.to_lowercase();
    if label.split(|c: char| !c.is_alphanumeric() && !is_mark(c)).any(|word| CREDENTIAL_WORDS.contains(&word)) {
        return Risk::Ask("This looks like a password, code or payment detail.");
    }
    if field.web {
        return Risk::Ask("Others may see this text as soon as it is typed.");
    }
    if replaces {
        return Risk::Ask("This replaces text that is already there.");
    }
    if approved {
        return Risk::Run;
    }
    Risk::Ask("Others may see this text as soon as it is typed. Review this edit before applying it.")
}

/// Vowel signs and nukta are part of a Devanagari word.
fn is_mark(c: char) -> bool {
    matches!(c, '\u{0900}'..='\u{0903}' | '\u{093A}'..='\u{094F}')
}

pub fn chord(chord: &Chord, focused: Option<&ControlState>, app_id: &str) -> Risk {
    if let Some(field) = focused {
        if let Some(risk) = common(field, app_id) {
            return risk;
        }
    } else if protected_app(app_id) {
        return Risk::Refuse("Canopy does not operate this app.");
    }
    let keys = chord.canonical();
    if matches!(
        keys.as_str(),
        "ctrl+alt+delete" | "alt+tab" | "alt+shift+tab" | "ctrl+escape" | "ctrl+shift+escape" | "alt+space" | "alt+escape"
    ) || (chord.ctrl && chord.alt)
    {
        return Risk::Refuse("Canopy does not use system-wide shortcuts.");
    }
    let native_editor = focused.is_some_and(|field| field.role.is_editor() && !field.web);
    match chord.key.as_str() {
        "pageup" | "pagedown" | "home" | "end" | "left" | "right" | "up" | "down"
            if native_editor && !chord.alt && !runs_commands(app_id) =>
        {
            Risk::Run
        }
        "return" => Risk::Ask("Return can insert a new line or submit."),
        "backspace" | "delete" => Risk::Ask("This may delete or discard something."),
        "escape" => Risk::Ask("Escape may discard what is open."),
        _ if keys == "ctrl+v" => Risk::Ask("Canopy cannot see what would be pasted."),
        _ if keys == "ctrl+s" => Risk::Ask("Saving replaces the previous version."),
        _ if keys == "ctrl+w" || keys == "ctrl+q" => Risk::Ask("Closing this may discard unsaved changes."),
        _ => Risk::Ask("Canopy cannot be sure what this shortcut does here."),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use canopy_protocol::json::JsonValue;

    fn button(label: &str) -> ControlState {
        ControlState::new("b", Role::Button, label)
    }

    fn field(label: &str) -> ControlState {
        ControlState::new("f", Role::TextArea, label)
    }

    /// The file the Mac app and the brain are both tested against.
    #[test]
    fn shared_risk_words_always_ask_and_shared_safe_labels_run() {
        let shared = JsonValue::parse(include_str!("../../../../protocol/risk-words-v1.json")).unwrap();
        let Some(JsonValue::Array(cases)) = shared.get("ask_cases") else { panic!("ask_cases") };
        assert!(cases.len() >= 88);
        for case in cases {
            let label = case.get("text").and_then(|t| t.as_str()).unwrap();
            for role in [Role::Button, Role::CheckBox, Role::MenuItem, Role::Tab, Role::Cell] {
                let control = ControlState { role, ..button(label) };
                assert!(matches!(press(&control, "gedit"), Risk::Ask(_)), "{label} {role:?}");
            }
        }
        let Some(JsonValue::Array(safe)) = shared.get("safe_labels") else { panic!("safe_labels") };
        for label in safe {
            let label = label.as_str().unwrap();
            assert_eq!(press(&button(label), "gedit"), Risk::Run, "{label}");
        }
    }

    #[test]
    fn a_safe_name_does_not_help_a_page_dialog_default_or_disguised_control() {
        for control in [
            ControlState { web: true, ..button("Next") },
            ControlState { in_dialog: true, ..button("Next") },
            ControlState { is_default: true, ..button("Next") },
            button("Ne\u{200B}xt"),
            button("N\u{0435}xt"),
            button("Next: pay now"),
            button(""),
        ] {
            assert!(matches!(press(&control, "gedit"), Risk::Ask(_)), "{control:?}");
        }
    }

    #[test]
    fn secure_fields_protected_apps_and_human_checks_are_refused() {
        let secure = ControlState { secure: true, ..field("Notes") };
        assert!(matches!(text("hi", &secure, "gedit", false, true), Risk::Refuse(_)));
        assert!(matches!(press(&secure, "gedit"), Risk::Refuse(_)));
        for app in ["consent.exe", "LogonUI.exe", "polkit-gnome-authentication-agent-1", "pinentry-gtk-2", "", "ApplicationFrameHost.exe", "python3.12", "javaw.exe"] {
            assert!(matches!(press(&button("Next"), app), Risk::Refuse(_)), "{app}");
            assert!(matches!(chord(&Chord::parse("home").unwrap(), None, app), Risk::Refuse(_)), "{app}");
        }
        assert!(matches!(press(&button("I'm not a robot"), "firefox"), Risk::Refuse(_)));
    }

    #[test]
    fn earlier_approval_only_covers_ordinary_text() {
        let notes = field("Notes");
        assert_eq!(text("hello", &notes, "gedit", false, true), Risk::Run);
        assert!(matches!(text("hello", &notes, "gedit", false, false), Risk::Ask(_)));
        assert!(matches!(text("hello", &notes, "gedit", true, true), Risk::Ask(_)));
        assert!(matches!(text("hello\n", &notes, "gedit", false, true), Risk::Ask(_)));
        assert!(matches!(text("hello", &notes, "WindowsTerminal.exe", false, true), Risk::Ask(_)));
        assert!(matches!(text("hello", &field("Account number"), "gedit", false, true), Risk::Ask(_)));
        assert!(matches!(text("hello", &field("पासवर्ड"), "gedit", false, true), Risk::Ask(_)));
        for refused in ["", "a\u{1b}b", "a\u{202E}b", "my password is hunter2", &"a".repeat(8193)] {
            assert!(matches!(text(refused, &notes, "gedit", false, true), Risk::Refuse(_)), "{refused:?}");
        }
    }

    #[test]
    fn keys_that_leave_the_app_are_refused_and_the_rest_ask() {
        let editor = field("Notes");
        for keys in ["ctrl+alt+delete", "alt+tab", "ctrl+escape", "ctrl+alt+t"] {
            assert!(matches!(chord(&Chord::parse(keys).unwrap(), Some(&editor), "gedit"), Risk::Refuse(_)), "{keys}");
        }
        for keys in ["return", "ctrl+s", "ctrl+w", "ctrl+v", "delete", "escape", "tab", "a", "ctrl+z"] {
            assert!(matches!(chord(&Chord::parse(keys).unwrap(), Some(&editor), "gedit"), Risk::Ask(_)), "{keys}");
        }
        assert_eq!(chord(&Chord::parse("shift+left").unwrap(), Some(&editor), "gedit"), Risk::Run);
        assert!(matches!(chord(&Chord::parse("up").unwrap(), Some(&editor), "xterm"), Risk::Ask(_)));
        assert!(matches!(chord(&Chord::parse("up").unwrap(), None, "gedit"), Risk::Ask(_)));
    }
}
