//! The Windows adapter under the shared executor, with fake UI Automation and
//! a fake input stream.

use canopy_client_core::executor::testing::FakeClock;
use canopy_client_core::executor::*;
use canopy_protocol::ExecutionMode;
use canopy_windows::executor::*;

const TOKEN: &[u8] = b"0123456789abcdef0123456789abcdef";

struct FakeWindows {
    window: WindowIdentity,
    elements: Vec<UiaObject>,
    under_pointer: Vec<UiaObject>,
    front: bool,
    holding: bool,
    swapped: bool,
    healthy: bool,
    /// The system accepts this many more events.
    room: usize,
    stop_after_first_send: Option<ExecutionAuthority>,
    lose_focus_after_first_send: bool,
    delivery: Delivery,
    calls: Vec<String>,
    events: Vec<InputEvent>,
    sends: usize,
    /// First half of a character that needs two units.
    half: Vec<u16>,
}

impl FakeWindows {
    fn new(elements: Vec<UiaObject>) -> Self {
        Self {
            window: WindowIdentity {
                pid: 4_000_000_001,
                process_start: 5,
                window: "hwnd:77".into(),
                app_id: "notepad.exe".into(),
                title: "notes".into(),
            },
            under_pointer: elements.clone(),
            elements,
            front: true,
            holding: false,
            swapped: false,
            healthy: true,
            room: usize::MAX,
            stop_after_first_send: None,
            lose_focus_after_first_send: false,
            delivery: Delivery::Delivered,
            calls: Vec::new(),
            events: Vec::new(),
            sends: 0,
            half: Vec::new(),
        }
    }

    fn target(&mut self, handle: &str) -> &mut UiaObject {
        self.elements.iter_mut().find(|element| element.handle == handle).unwrap()
    }

    /// What Notepad does with typed units.
    fn type_unit(&mut self, unit: u16) {
        let Some(field) = self.elements.iter_mut().find(|element| element.focused) else { return };
        let (Some(value), Some((before, selected))) = (field.value.clone(), field.selection.clone()) else { return };
        let after = value[before.len() + selected.len()..].to_string();
        self.half.push(unit);
        if let Ok(character) = String::from_utf16(&self.half) {
            self.half.clear();
            let head = before + &character;
            field.value = Some(format!("{head}{after}"));
            field.selection = Some((head, String::new()));
        }
    }
}

impl WindowsDesktop for FakeWindows {
    fn foreground_window(&mut self) -> Result<WindowIdentity, PlatformError> {
        if self.front { Ok(self.window.clone()) } else { Err(PlatformError::new("none")) }
    }
    fn window(&mut self, _window: &str) -> Result<WindowIdentity, PlatformError> {
        Ok(self.window.clone())
    }
    fn elements(&mut self, _window: &WindowIdentity) -> Result<(Vec<UiaObject>, bool), PlatformError> {
        Ok((self.elements.clone(), true))
    }
    fn element(&mut self, handle: &str) -> Result<UiaObject, PlatformError> {
        self.elements.iter().find(|e| e.handle == handle).cloned().ok_or_else(|| PlatformError::new("gone"))
    }
    fn elements_at(&mut self, _window: &WindowIdentity, _x: i32, _y: i32) -> Result<Vec<UiaObject>, PlatformError> {
        Ok(self.under_pointer.clone())
    }
    fn press(&mut self, handle: &str, method: PressMethod) -> Delivery {
        self.calls.push(format!("{method:?}"));
        if self.delivery == Delivery::Delivered && method == PressMethod::Toggle {
            let element = self.target(handle);
            element.toggle = element.toggle.map(|state| 1 - state);
        }
        self.delivery.clone()
    }
    fn set_focus(&mut self, handle: &str) -> Delivery {
        self.calls.push("focus".into());
        self.target(handle).focused = true;
        self.delivery.clone()
    }
    fn set_value(&mut self, handle: &str, text: &str) -> Delivery {
        self.calls.push(format!("set {text}"));
        self.target(handle).value = Some(text.into());
        self.delivery.clone()
    }
    fn virtual_screen(&self) -> Bounds {
        Bounds { x: -100, y: 0, width: 2048, height: 1024 }
    }
    fn buttons_swapped(&self) -> bool {
        self.swapped
    }
    fn person_holds_keys(&mut self) -> bool {
        self.holding
    }
    fn takeover_monitor_healthy(&self) -> bool {
        self.healthy
    }
    fn send_input(&mut self, events: &[InputEvent]) -> usize {
        self.sends += 1;
        let accepted = events.len().min(self.room);
        // Releases sent afterwards are accepted again.
        self.room = usize::MAX;
        for event in &events[..accepted] {
            self.events.push(*event);
            if let InputEvent::Unicode { unit, up: false } = event {
                self.type_unit(*unit);
            }
        }
        if let Some(authority) = self.stop_after_first_send.take() {
            authority.stop(StopCause::Stop);
        }
        if std::mem::take(&mut self.lose_focus_after_first_send) {
            self.elements.iter_mut().for_each(|element| element.focused = false);
        }
        accepted
    }
}

fn object(kind: i32, name: &str) -> UiaObject {
    UiaObject {
        handle: format!("42.{name}"),
        control_type: kind,
        name: name.into(),
        enabled: true,
        bounds: Bounds { x: 10, y: 20, width: 100, height: 40 },
        ..Default::default()
    }
}

fn body(before: &str, selected: &str, after: &str) -> UiaObject {
    UiaObject {
        value: Some(format!("{before}{selected}{after}")),
        value_writable: true,
        selection: Some((before.into(), selected.into())),
        focused: true,
        focusable: true,
        ..object(control_type::DOCUMENT, "Body")
    }
}

type Engine = DesktopExecutor<WindowsExecutor<FakeWindows>, FakeClock>;

fn engine(desktop: FakeWindows, mode: ExecutionMode) -> Engine {
    let mut config = ExecutorConfig::new("s", TOKEN, mode);
    config.control_consent = true;
    DesktopExecutor::with_clock(WindowsExecutor::new(desktop), config, FakeClock::at(100.0)).unwrap()
}

fn run(engine: &mut Engine, kind: &str, element: Option<&str>, args: ActionArgs) -> ActionResult {
    let seen = engine.observe().unwrap();
    let id = format!("c{}", seen.generation);
    let mut request = ActionRequest {
        cmd_id: id.clone(),
        kind: kind.into(),
        element: element.map(|name| seen.reference(name).unwrap() as i64),
        args,
        permit: WirePermit {
            permit_id: id.clone(),
            session_id: "s".into(),
            cmd_id: id,
            target_app: "notepad.exe".into(),
            frame_seq: 0,
            issued_at: 100.0,
            expires_at: 1_000.0,
            signature: String::new(),
            capture_generation: Some(seen.generation as i64),
            window_id: Some(seen.window_id as i64),
            display_id: None,
            display_scale: None,
        },
        action_proof: String::new(),
    };
    sign_for_tests(&mut request, TOKEN);
    engine.execute(&request, &mut |_| true)
}

fn typed(engine: &mut Engine, text: &str) -> ActionResult {
    run(engine, "type", None, ActionArgs { text: Some(text.into()), ..Default::default() })
}

fn keys(engine: &mut Engine, keys: &str) -> ActionResult {
    run(engine, "press", None, ActionArgs { keys: Some(keys.into()), ..Default::default() })
}

fn system(engine: &Engine) -> &FakeWindows {
    engine.platform().desktop()
}

#[test]
fn a_check_box_is_toggled_through_automation_and_read_back() {
    let check = UiaObject { toggle: Some(0), invoke: true, ..object(control_type::CHECK_BOX, "Word Wrap") };
    for mode in [ExecutionMode::Background, ExecutionMode::Drive] {
        let mut engine = engine(FakeWindows::new(vec![check.clone()]), mode);
        let result = run(&mut engine, "ax_press", Some("Word Wrap"), ActionArgs::default());
        assert!(result.verified, "{result:?}");
        assert_eq!(system(&engine).calls, ["Toggle"]);
        assert!(system(&engine).events.is_empty());
    }
}

#[test]
fn an_automation_error_is_uncertain_and_is_not_sent_again() {
    let check = UiaObject { toggle: Some(0), ..object(control_type::CHECK_BOX, "Word Wrap") };
    let mut desktop = FakeWindows::new(vec![check]);
    desktop.delivery = Delivery::Unknown;
    let mut engine = engine(desktop, ExecutionMode::Background);
    let first = run(&mut engine, "ax_press", Some("Word Wrap"), ActionArgs::default());
    assert_eq!(first.certainty, DispatchCertainty::PossiblySent);
    let second = run(&mut engine, "ax_press", Some("Word Wrap"), ActionArgs::default());
    assert_eq!(second.certainty, DispatchCertainty::NotSent);
    assert_eq!(system(&engine).calls.len(), 1);
}

#[test]
fn typed_text_lands_at_the_caret_and_replaces_the_selection() {
    let mut engine = engine(FakeWindows::new(vec![body("a", "XX", "b")]), ExecutionMode::Drive);
    let text = "नमस्ते 😀 ".repeat(9);
    let result = typed(&mut engine, &text);
    assert!(result.verified, "{result:?}");
    assert_eq!(system(&engine).elements[0].value.as_deref(), Some(format!("a{text}b").as_str()));
    assert_eq!(system(&engine).sends, text.chars().count().div_ceil(32));
}

#[test]
fn stop_or_lost_focus_ends_long_text_after_the_current_piece() {
    for stop in [true, false] {
        let mut engine = engine(FakeWindows::new(vec![body("", "", "")]), ExecutionMode::Drive);
        let authority = engine.authority();
        let desktop = engine.platform_mut().desktop_mut();
        desktop.stop_after_first_send = stop.then_some(authority);
        desktop.lose_focus_after_first_send = !stop;
        let result = typed(&mut engine, &"a".repeat(100));
        assert_eq!(result.certainty, DispatchCertainty::PossiblySent);
        assert_eq!(system(&engine).sends, 1);
        assert_eq!(system(&engine).events.len(), 64);
        if stop {
            assert!(engine.observe().is_err());
        } else {
            assert_eq!(typed(&mut engine, "b").certainty, DispatchCertainty::NotSent);
            assert_eq!(system(&engine).sends, 1);
        }
    }
}

#[test]
fn enter_and_tab_are_typed_only_in_a_native_document() {
    let mut document = engine(FakeWindows::new(vec![body("", "", "")]), ExecutionMode::Drive);
    typed(&mut document, "a\nb");
    let enter = InputEvent::Key { vk: 0x0D, extended: false, up: false };
    assert!(system(&document).events.contains(&enter));

    let single = UiaObject { control_type: control_type::EDIT, ..body("", "", "") };
    let web = UiaObject { in_web_page: true, multi_line: true, ..single.clone() };
    for field in [single, web] {
        for text in ["a\nb", "a\tb"] {
            let mut engine = engine(FakeWindows::new(vec![field.clone()]), ExecutionMode::Drive);
            assert_eq!(typed(&mut engine, text).certainty, DispatchCertainty::NotSent);
            assert!(system(&engine).events.is_empty());
        }
    }
}

#[test]
fn a_refused_chord_is_not_sent_and_a_partial_one_is_released() {
    let mut refused = engine(FakeWindows::new(vec![body("", "", "")]), ExecutionMode::Drive);
    refused.platform_mut().desktop_mut().room = 0;
    assert_eq!(keys(&mut refused, "ctrl+s").certainty, DispatchCertainty::NotSent);
    assert!(system(&refused).events.is_empty() && !refused.authority().has_unresolved_write());

    let mut partial = engine(FakeWindows::new(vec![body("", "", "")]), ExecutionMode::Drive);
    partial.platform_mut().desktop_mut().room = 2;
    assert_eq!(keys(&mut partial, "ctrl+shift+s").certainty, DispatchCertainty::PossiblySent);
    let key = |vk, up| InputEvent::Key { vk, extended: false, up };
    assert_eq!(system(&partial).events, [key(0x11, false), key(0x10, false), key(0x10, true), key(0x11, true)]);
}

#[test]
fn a_held_key_or_a_lost_window_sends_nothing() {
    let mut held = engine(FakeWindows::new(vec![body("", "", "")]), ExecutionMode::Drive);
    held.platform_mut().desktop_mut().holding = true;
    assert_eq!(keys(&mut held, "ctrl+s").certainty, DispatchCertainty::NotSent);
    assert_eq!(typed(&mut held, "a").certainty, DispatchCertainty::NotSent);
    assert!(system(&held).events.is_empty());
}

#[test]
fn a_click_needs_the_control_itself_and_follows_swapped_buttons() {
    let plain = object(control_type::BUTTON, "Next");
    for swapped in [false, true] {
        let mut desktop = FakeWindows::new(vec![plain.clone()]);
        desktop.swapped = swapped;
        desktop.under_pointer = vec![object(control_type::TEXT, "Next text"), plain.clone()];
        let mut engine = engine(desktop, ExecutionMode::Drive);
        assert!(run(&mut engine, "ax_press", Some("Next"), ActionArgs::default()).ok);
        assert_eq!(
            system(&engine).events,
            [
                InputEvent::Move { x: 160 * 32, y: 40 * 64 },
                InputEvent::Button { secondary: swapped, up: false },
                InputEvent::Button { secondary: swapped, up: true },
            ]
        );
    }
    let mut desktop = FakeWindows::new(vec![plain]);
    desktop.under_pointer = vec![object(control_type::BUTTON, "Other")];
    let mut covered = engine(desktop, ExecutionMode::Drive);
    let result = run(&mut covered, "ax_press", Some("Next"), ActionArgs::default());
    assert_eq!(result.certainty, DispatchCertainty::NotSent);
    assert!(system(&covered).events.is_empty());
}

#[test]
fn drive_needs_the_takeover_monitor() {
    let mut desktop = FakeWindows::new(vec![body("", "", "")]);
    desktop.healthy = false;
    let mut config = ExecutorConfig::new("s", TOKEN, ExecutionMode::Drive);
    config.control_consent = true;
    assert!(DesktopExecutor::new(WindowsExecutor::new(desktop), config).is_err());
}

#[test]
fn a_password_box_blocks_the_window_even_out_of_view() {
    let secret = UiaObject {
        password: true,
        offscreen: true,
        value: Some("hunter2".into()),
        ..object(control_type::EDIT, "Pass")
    };
    let next = UiaObject { invoke: true, ..object(control_type::BUTTON, "Next") };
    let mut engine = engine(FakeWindows::new(vec![next, secret]), ExecutionMode::Drive);
    assert!(!engine.observe().unwrap().to_json(None).to_json_string().contains("hunter2"));
    let result = run(&mut engine, "ax_press", Some("Next"), ActionArgs::default());
    assert_eq!(result.certainty, DispatchCertainty::NotSent);
    assert!(system(&engine).calls.is_empty());
}
