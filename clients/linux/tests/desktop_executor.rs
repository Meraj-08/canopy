//! The Linux adapter under the shared executor, with a fake bus and X server.

use canopy_client_core::executor::testing::FakeClock;
use canopy_client_core::executor::*;
use canopy_linux::executor::*;
use canopy_protocol::ExecutionMode;

const TOKEN: &[u8] = b"0123456789abcdef0123456789abcdef";

struct FakeLinux {
    window: WindowIdentity,
    objects: Vec<AtSpiObject>,
    under_pointer: Vec<AtSpiObject>,
    toolkit: String,
    input: bool,
    keyboard_owner: Option<u32>,
    missing_key: Option<u32>,
    holding: bool,
    /// This input event, counted from 1, fails.
    fail_event: Option<usize>,
    /// Stop when this event is sent.
    stop_at: Option<(usize, ExecutionAuthority)>,
    delivery: Delivery,
    log: Vec<String>,
    events: usize,
}

impl FakeLinux {
    fn new(objects: Vec<AtSpiObject>) -> Self {
        Self {
            window: WindowIdentity {
                pid: 4_000_000_001,
                process_start: 5,
                window: ":1.5|/window".into(),
                app_id: "gedit".into(),
                title: "notes".into(),
            },
            under_pointer: objects.clone(),
            objects,
            toolkit: "gtk".into(),
            input: true,
            keyboard_owner: Some(4_000_000_001),
            missing_key: None,
            holding: false,
            fail_event: None,
            stop_at: None,
            delivery: Delivery::Delivered,
            log: Vec::new(),
            events: 0,
        }
    }

    fn event(&mut self, name: String) -> Result<(), InputLost> {
        self.events += 1;
        self.log.push(name);
        if let Some((at, authority)) = &self.stop_at {
            if *at == self.events {
                authority.stop(StopCause::Stop);
            }
        }
        if self.fail_event == Some(self.events) { Err(InputLost) } else { Ok(()) }
    }

    fn target(&mut self, handle: &str) -> &mut AtSpiObject {
        self.objects.iter_mut().find(|object| object.handle == handle).unwrap()
    }
}

impl LinuxDesktop for FakeLinux {
    fn active_window(&mut self) -> Result<WindowIdentity, PlatformError> {
        Ok(self.window.clone())
    }
    fn window(&mut self, _window: &str) -> Result<WindowIdentity, PlatformError> {
        Ok(self.window.clone())
    }
    fn objects(&mut self, _window: &WindowIdentity) -> Result<(Vec<AtSpiObject>, bool), PlatformError> {
        Ok((self.objects.clone(), true))
    }
    fn object(&mut self, handle: &str) -> Result<AtSpiObject, PlatformError> {
        self.objects.iter().find(|o| o.handle == handle).cloned().ok_or_else(|| PlatformError::new("gone"))
    }
    fn objects_at(&mut self, _window: &WindowIdentity, _x: i32, _y: i32) -> Result<Vec<AtSpiObject>, PlatformError> {
        Ok(self.under_pointer.clone())
    }
    fn toolkit(&mut self, _window: &WindowIdentity) -> String {
        self.toolkit.clone()
    }
    fn do_action(&mut self, handle: &str, index: i32) -> Delivery {
        self.log.push(format!("action {index}"));
        if self.delivery == Delivery::Delivered {
            self.target(handle).states ^= states(&[state::CHECKED]);
        }
        self.delivery.clone()
    }
    fn grab_focus(&mut self, handle: &str) -> Delivery {
        self.log.push("focus".into());
        self.target(handle).states |= states(&[state::FOCUSED]);
        self.delivery.clone()
    }
    fn set_text(&mut self, handle: &str, text: &str) -> Delivery {
        self.log.push(format!("set {text}"));
        self.target(handle).text = Some(text.into());
        self.delivery.clone()
    }
    fn insert_text(&mut self, handle: &str, position: i32, text: &str, length: i32) -> Delivery {
        self.log.push(format!("insert {position} {length}"));
        let object = self.target(handle);
        let old = object.text.clone().unwrap();
        let head: String = old.chars().take(position as usize).collect();
        let tail: String = old.chars().skip(position as usize).collect();
        object.text = Some(format!("{head}{text}{tail}"));
        self.delivery.clone()
    }
    fn has_input_device(&self) -> bool {
        self.input
    }
    fn takeover_monitor_healthy(&self) -> bool {
        self.input
    }
    fn keyboard_owner(&mut self) -> Option<u32> {
        self.keyboard_owner
    }
    fn person_holds_keys(&mut self) -> bool {
        self.holding
    }
    fn keycode(&mut self, keysym: u32) -> Option<u8> {
        (self.missing_key != Some(keysym)).then_some((keysym & 0xFF) as u8)
    }
    fn key(&mut self, keycode: u8, down: bool) -> Result<(), InputLost> {
        self.event(format!("{}{keycode:02x}", if down { '+' } else { '-' }))
    }
    fn move_pointer(&mut self, x: i32, y: i32) -> Result<(), InputLost> {
        self.event(format!("move {x},{y}"))
    }
    fn primary_button(&mut self, down: bool) -> Result<(), InputLost> {
        self.event(if down { "+button" } else { "-button" }.into())
    }
}

fn object(role: &str, name: &str, extra: &[u32]) -> AtSpiObject {
    AtSpiObject {
        handle: format!(":1.5|/{name}"),
        role: role.into(),
        name: name.into(),
        states: states(&[state::ENABLED, state::SENSITIVE, state::SHOWING, state::VISIBLE]) | states(extra),
        bounds: Bounds { x: 10, y: 20, width: 100, height: 40 },
        ..Default::default()
    }
}

fn body(text: &str) -> AtSpiObject {
    AtSpiObject {
        text: Some(text.into()),
        caret: Some(text.chars().count()),
        editable_text: true,
        ..object("text", "Body", &[state::EDITABLE, state::MULTI_LINE, state::FOCUSABLE, state::FOCUSED])
    }
}

type Engine = DesktopExecutor<LinuxExecutor<FakeLinux>, FakeClock>;

fn engine(desktop: FakeLinux, mode: ExecutionMode) -> Engine {
    let mut config = ExecutorConfig::new("s", TOKEN, mode);
    config.control_consent = true;
    DesktopExecutor::with_clock(LinuxExecutor::new(desktop), config, FakeClock::at(100.0)).unwrap()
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
            target_app: "gedit".into(),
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

fn keys(keys: &str) -> ActionArgs {
    ActionArgs { keys: Some(keys.into()), ..Default::default() }
}

fn log(engine: &Engine) -> &[String] {
    &engine.platform().desktop().log
}

#[test]
fn a_check_box_is_pressed_through_its_own_action_and_read_back() {
    let mut check = object("check box", "Show Sidebar", &[]);
    check.actions = vec!["show menu".into(), "toggle".into()];
    for mode in [ExecutionMode::Background, ExecutionMode::Drive] {
        let mut engine = engine(FakeLinux::new(vec![check.clone()]), mode);
        let result = run(&mut engine, "ax_press", Some("Show Sidebar"), ActionArgs::default());
        assert!(result.verified, "{result:?}");
        assert_eq!(log(&engine), ["action 1"]);
    }
}

#[test]
fn text_goes_to_the_caret_with_the_toolkits_own_length() {
    for (toolkit, length) in [("gtk", 18), ("Qt", 6)] {
        let mut desktop = FakeLinux::new(vec![body("ab")]);
        desktop.toolkit = toolkit.into();
        desktop.objects[0].caret = Some(1);
        let mut engine = engine(desktop, ExecutionMode::Drive);
        let text = ActionArgs { text: Some("नमस्ते".into()), ..Default::default() };
        let result = run(&mut engine, "type", None, text);
        assert!(result.verified, "{result:?}");
        assert_eq!(log(&engine), [format!("insert 1 {length}")]);
    }
}

#[test]
fn a_bus_error_is_uncertain_and_is_not_sent_again() {
    let mut check = object("check box", "Show Sidebar", &[]);
    check.actions = vec!["toggle".into()];
    let mut desktop = FakeLinux::new(vec![check]);
    desktop.delivery = Delivery::Unknown;
    let mut engine = engine(desktop, ExecutionMode::Background);
    let result = run(&mut engine, "ax_press", Some("Show Sidebar"), ActionArgs::default());
    assert_eq!(result.certainty, DispatchCertainty::PossiblySent);
    let result = run(&mut engine, "ax_press", Some("Show Sidebar"), ActionArgs::default());
    assert_eq!(result.certainty, DispatchCertainty::NotSent);
    assert_eq!(log(&engine).len(), 1);
}

#[test]
fn a_chord_goes_down_in_order_and_up_in_reverse() {
    let mut engine = engine(FakeLinux::new(vec![body("ab")]), ExecutionMode::Drive);
    run(&mut engine, "press", None, keys("ctrl+shift+s"));
    assert_eq!(log(&engine), ["+e3", "+e1", "+73", "-73", "-e1", "-e3"]);
}

#[test]
fn an_unmapped_key_or_another_keyboard_owner_sends_nothing() {
    for change in [
        (|d: &mut FakeLinux| d.missing_key = Some(0x73)) as fn(&mut FakeLinux),
        |d| d.keyboard_owner = Some(1),
        |d| d.keyboard_owner = None,
        |d| d.holding = true,
    ] {
        let mut desktop = FakeLinux::new(vec![body("ab")]);
        change(&mut desktop);
        let mut engine = engine(desktop, ExecutionMode::Drive);
        let result = run(&mut engine, "press", None, keys("ctrl+s"));
        assert_eq!(result.certainty, DispatchCertainty::NotSent);
        assert!(log(&engine).is_empty());
        assert!(!engine.authority().has_unresolved_write());
    }
}

#[test]
fn a_broken_or_stopped_chord_lets_go_of_every_key() {
    for stop in [false, true] {
        let mut engine = engine(FakeLinux::new(vec![body("ab")]), ExecutionMode::Drive);
        let authority = engine.authority();
        let desktop = engine.platform_mut().desktop_mut();
        if stop {
            desktop.stop_at = Some((2, authority));
        } else {
            desktop.fail_event = Some(2);
        }
        let result = run(&mut engine, "press", None, keys("ctrl+shift+s"));
        assert_eq!(result.certainty, DispatchCertainty::PossiblySent);
        let log = log(&engine);
        assert!(!log.contains(&"+73".to_string()), "the last key never went down: {log:?}");
        for key in ["e3", "e1"] {
            assert!(log.contains(&format!("-{key}")), "{key} is still held: {log:?}");
        }
    }
}

#[test]
fn a_click_needs_the_control_itself_under_the_pointer() {
    let plain = object("button", "Next", &[]);
    let label = object("label", "Next text", &[]);
    let mut desktop = FakeLinux::new(vec![plain.clone()]);
    desktop.under_pointer = vec![label, plain.clone()];
    let mut clicked = engine(desktop, ExecutionMode::Drive);
    assert!(run(&mut clicked, "ax_press", Some("Next"), ActionArgs::default()).ok);
    assert_eq!(log(&clicked), ["move 60,40", "+button", "-button"]);

    let mut desktop = FakeLinux::new(vec![plain]);
    desktop.under_pointer = vec![object("button", "Other", &[])];
    let mut covered = engine(desktop, ExecutionMode::Drive);
    let result = run(&mut covered, "ax_press", Some("Next"), ActionArgs::default());
    assert_eq!(result.certainty, DispatchCertainty::NotSent);
    assert!(log(&covered).is_empty());
}

#[test]
fn wayland_keeps_background_actions_and_refuses_drive() {
    let mut desktop = FakeLinux::new(vec![object("button", "Next", &[])]);
    desktop.input = false;
    let executor = LinuxExecutor::new(desktop);
    assert!(executor.supports(InputClass::Semantic).is_ok());
    assert!(executor.supports(InputClass::Keyboard).unwrap_err().contains("Wayland"));
    let mut config = ExecutorConfig::new("s", TOKEN, ExecutionMode::Drive);
    config.control_consent = true;
    assert!(DesktopExecutor::new(executor, config).is_err());
}

#[test]
fn a_password_box_blocks_the_whole_window() {
    let secret = AtSpiObject { text: Some("hunter2".into()), ..object("password text", "Pass", &[state::EDITABLE]) };
    let mut engine = engine(FakeLinux::new(vec![object("button", "Next", &[]), secret]), ExecutionMode::Drive);
    assert!(!engine.observe().unwrap().to_json(None).to_json_string().contains("hunter2"));
    let result = run(&mut engine, "ax_press", Some("Next"), ActionArgs::default());
    assert_eq!(result.certainty, DispatchCertainty::NotSent);
    assert!(log(&engine).is_empty());
}
