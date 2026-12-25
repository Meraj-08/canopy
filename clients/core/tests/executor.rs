//! The shared desktop executor against a scripted desktop. No display, input
//! device, accessibility service or network is used.

use canopy_client_core::executor::testing::{FakeClock, FakeDesktop};
use canopy_client_core::executor::*;
use canopy_protocol::json::JsonValue;
use canopy_protocol::ExecutionMode;

const TOKEN: &[u8] = b"0123456789abcdef0123456789abcdef";
const NOW: f64 = 1_000.0;

type Engine = DesktopExecutor<FakeDesktop, FakeClock>;

fn button(label: &str) -> ControlState {
    ControlState {
        press: Some(PressMethod::Invoke),
        bounds: Bounds { x: 10, y: 10, width: 40, height: 20 },
        ..ControlState::new(format!("h-{label}"), Role::Button, label)
    }
}

fn editor(value: &str) -> ControlState {
    let caret = value.chars().count();
    ControlState {
        value: Some(value.into()),
        selection: Some((caret, caret)),
        focused: true,
        accepts_focus: true,
        accepts_value: true,
        accepts_insertion: true,
        bounds: Bounds { x: 0, y: 50, width: 400, height: 300 },
        ..ControlState::new("h-body", Role::TextArea, "Body")
    }
}

fn engine_in(mode: ExecutionMode, controls: Vec<ControlState>) -> (Engine, FakeClock) {
    let clock = FakeClock::at(NOW);
    let mut config = ExecutorConfig::new("session-1", TOKEN, mode);
    config.control_consent = true;
    (DesktopExecutor::with_clock(FakeDesktop::new(controls), config, clock.clone()).unwrap(), clock)
}

fn drive(controls: Vec<ControlState>) -> (Engine, FakeClock) {
    engine_in(ExecutionMode::Drive, controls)
}

/// A command signed for this observation, as the brain would send it.
fn command(seen: &Observation, id: &str, kind: &str, element: Option<u64>, args: ActionArgs) -> ActionRequest {
    let mut request = ActionRequest {
        cmd_id: id.into(),
        kind: kind.into(),
        element: element.map(|n| n as i64),
        args,
        permit: WirePermit {
            permit_id: format!("permit-{id}"),
            session_id: "session-1".into(),
            cmd_id: id.into(),
            target_app: seen.window.app_id.clone(),
            frame_seq: 0,
            issued_at: NOW,
            expires_at: NOW + 35.0,
            signature: String::new(),
            capture_generation: Some(seen.generation as i64),
            window_id: Some(seen.window_id as i64),
            display_id: None,
            display_scale: None,
        },
        action_proof: String::new(),
    };
    sign_for_tests(&mut request, TOKEN);
    request
}

fn press(seen: &Observation, id: &str, label: &str) -> ActionRequest {
    command(seen, id, "ax_press", seen.reference(label), ActionArgs::default())
}

fn typed(seen: &Observation, id: &str, text: &str) -> ActionRequest {
    command(seen, id, "type", None, ActionArgs { text: Some(text.into()), ..Default::default() })
}

fn keys(seen: &Observation, id: &str, keys: &str) -> ActionRequest {
    command(seen, id, "press", None, ActionArgs { keys: Some(keys.into()), ..Default::default() })
}

fn yes(_: &ApprovalRequest) -> bool {
    true
}

fn never(request: &ApprovalRequest) -> bool {
    panic!("asked: {request:?}")
}

#[track_caller]
fn assert_nothing_sent(engine: &Engine, result: &ActionResult) {
    assert!(engine.platform().sent.is_empty(), "{:?}", engine.platform().sent);
    assert_eq!(result.certainty, DispatchCertainty::NotSent, "{result:?}");
    assert!(!result.ok);
}

// MARK: admission

#[test]
fn acting_needs_a_session_consent_a_writing_mode_and_a_takeover_monitor() {
    let build = |change: &dyn Fn(&mut ExecutorConfig, &FakeDesktop)| {
        let desktop = FakeDesktop::new(vec![]);
        let mut config = ExecutorConfig::new("session-1", TOKEN, ExecutionMode::Drive);
        config.control_consent = true;
        change(&mut config, &desktop);
        DesktopExecutor::new(desktop, config).map(|_| ())
    };
    assert!(build(&|_, _| {}).is_ok());
    assert!(build(&|c, _| c.control_consent = false).is_err());
    assert!(build(&|c, _| c.mode = ExecutionMode::DryRun).is_err());
    assert!(build(&|c, _| c.mode = ExecutionMode::Guide).is_err());
    assert!(build(&|c, _| c.owner_token = b"short".to_vec()).is_err());
    assert!(build(&|c, _| c.session_id.clear()).is_err());
    assert!(build(&|_, d| d.world.borrow_mut().monitor_healthy = false).is_err());
    assert!(build(&|c, d| {
        c.mode = ExecutionMode::Background;
        d.world.borrow_mut().monitor_healthy = false;
    })
    .is_ok());
}

#[test]
fn password_managers_system_prompts_and_canopy_itself_are_never_observed() {
    let (mut engine, _) = drive(vec![button("Next")]);
    for app in ["1Password.exe", "keepassxc", "consent.exe", "polkit-kde-authentication-agent-1"] {
        engine.platform().world.borrow_mut().window.app_id = app.into();
        assert!(engine.observe().is_err(), "{app}");
    }
    let mut world = engine.platform().world.borrow_mut();
    world.window.app_id = "gedit".into();
    world.window.pid = std::process::id();
    drop(world);
    assert!(engine.observe().is_err());
}

// MARK: permits

#[test]
fn a_permit_is_bound_to_every_part_of_the_command_and_observation() {
    type Change = fn(&mut ActionRequest);
    let changes: Vec<(&str, Change, bool)> = vec![
        // The third field says whether the forger can sign again.
        ("another kind", |r| r.kind = "focus".into(), false),
        ("another control", |r| r.element = Some(2), false),
        ("another text", |r| r.args.text = Some("x".into()), false),
        ("review removed", |r| r.args.review = Some("no".into()), false),
        ("another signature", |r| r.permit.signature = "0".repeat(64), false),
        ("another proof", |r| r.action_proof = "0".repeat(64), false),
        ("another session", |r| r.permit.session_id = "session-2".into(), true),
        ("another app", |r| r.permit.target_app = "firefox".into(), true),
        ("any app", |r| r.permit.target_app = "*".into(), true),
        ("another command", |r| r.permit.cmd_id = "other".into(), true),
        ("older observation", |r| r.permit.capture_generation = Some(0), true),
        ("no observation", |r| r.permit.capture_generation = None, true),
        ("another window", |r| r.permit.window_id = Some(9), true),
        ("no window", |r| r.permit.window_id = None, true),
        ("expired", |r| r.permit.expires_at = NOW, true),
        ("from the future", |r| r.permit.issued_at = NOW + 5.0, true),
    ];
    for (name, change, sign_again) in changes {
        let (mut engine, _) = drive(vec![button("Next"), button("Back")]);
        let seen = engine.observe().unwrap();
        let mut request = press(&seen, "c1", "Next");
        change(&mut request);
        if sign_again {
            sign_for_tests(&mut request, TOKEN);
        }
        let result = engine.execute(&request, &mut never);
        assert_nothing_sent(&engine, &result);
        assert!(!result.retryable, "{name}");
    }
}

#[test]
fn a_permit_and_a_command_id_work_once() {
    let (mut engine, _) = drive(vec![button("Next")]);
    let seen = engine.observe().unwrap();
    let request = press(&seen, "c1", "Next");
    assert!(engine.execute(&request, &mut never).ok);
    // The old observation is spent, so even the same bytes cannot run.
    assert_eq!(engine.execute(&request, &mut yes).certainty, DispatchCertainty::NotSent);
    let seen = engine.observe().unwrap();
    let again = press(&seen, "c1", "Next");
    assert_eq!(engine.execute(&again, &mut yes).message, "Permit already used");
    assert_eq!(engine.platform().sent.len(), 1);
}

#[test]
fn a_permit_that_expires_while_the_person_decides_sends_nothing() {
    let (mut engine, clock) = drive(vec![button("Send")]);
    let seen = engine.observe().unwrap();
    let result = engine.execute(&press(&seen, "c1", "Send"), &mut |_| {
        clock.now.set(NOW + 36.0);
        true
    });
    assert_nothing_sent(&engine, &result);
}

// MARK: target

#[test]
fn any_change_of_the_window_or_control_stops_the_action() {
    type Change = fn(&mut testing::FakeWorld);
    let changes: Vec<(&str, Change)> = vec![
        ("another window", |w| w.window.window = "window-2".into()),
        ("another document", |w| w.window.title = "other.txt".into()),
        ("reused process", |w| w.window.process_start = 11),
        ("another app", |w| w.window.app_id = "firefox".into()),
        ("moved", |w| w.control("Send").bounds.x += 1),
        ("disabled", |w| w.control("Send").enabled = false),
        ("redrawn", |w| w.control("Send").handle = ControlHandle("new".into())),
        ("now in a dialog", |w| w.control("Send").in_dialog = true),
        ("renamed", |w| w.control("Send").label = "Delete".into()),
        ("gone", |w| w.scan.controls.clear()),
        ("twin", |w| {
            let twin = ControlState { handle: ControlHandle("twin".into()), ..w.control("Send").clone() };
            w.scan.controls.push(twin);
        }),
        ("password box appeared", |w| {
            w.scan.controls.push(ControlState { secure: true, ..ControlState::new("p", Role::TextField, "Password") });
        }),
        ("no longer readable", |w| w.scan.complete = false),
    ];
    for (name, change) in changes {
        // Before the question: the person is not asked about a stale target.
        let (mut engine, _) = drive(vec![button("Send")]);
        let seen = engine.observe().unwrap();
        change(&mut engine.platform().world.borrow_mut());
        let result = engine.execute(&press(&seen, "c1", "Send"), &mut never);
        assert_nothing_sent(&engine, &result);

        // During the question: the answer was for what was shown.
        let (mut engine, _) = drive(vec![button("Send")]);
        let seen = engine.observe().unwrap();
        let world = engine.platform().world.clone();
        let result = engine.execute(&press(&seen, "c1", "Send"), &mut |_| {
            change(&mut world.borrow_mut());
            true
        });
        assert_nothing_sent(&engine, &result);
        assert!(!result.retryable, "{name}: do not ask again at once");
        assert!(!engine.authority().has_unresolved_write(), "{name}");
    }
}

#[test]
fn unclear_references_and_unread_windows_are_refused() {
    let twin = ControlState { handle: ControlHandle("twin".into()), ..button("Next") };
    let (mut engine, _) = drive(vec![button("Next"), twin]);
    let seen = engine.observe().unwrap();
    assert!(seen.controls.iter().all(|control| control.ambiguous));
    let result = engine.execute(&press(&seen, "c1", "Next"), &mut never);
    assert_nothing_sent(&engine, &result);
    let result = engine.execute(&command(&seen, "c2", "ax_press", Some(99), ActionArgs::default()), &mut never);
    assert_nothing_sent(&engine, &result);

    let (mut engine, _) = drive(vec![button("Next")]);
    let blind = engine.execute(&command(&seen, "c3", "ax_press", Some(1), ActionArgs::default()), &mut never);
    assert_nothing_sent(&engine, &blind);

    engine.platform().world.borrow_mut().scan.complete = false;
    let seen = engine.observe().unwrap();
    let result = engine.execute(&press(&seen, "c4", "Next"), &mut never);
    assert_nothing_sent(&engine, &result);
    assert!(result.retryable);
}

#[test]
fn a_reference_is_kept_for_its_control_and_never_reused() {
    let (mut engine, _) = drive(vec![button("Next"), button("Back")]);
    let first = engine.observe().unwrap();
    engine.platform().world.borrow_mut().scan.controls.remove(0);
    engine.platform().world.borrow_mut().scan.controls.push(button("Home"));
    let second = engine.observe().unwrap();
    assert_eq!(first.reference("Back"), second.reference("Back"));
    assert_ne!(first.reference("Next"), second.reference("Home"));
    assert_eq!(second.generation, first.generation + 1);
    assert_eq!(second.window_id, first.window_id);
}

#[test]
fn a_covered_control_is_not_clicked() {
    let plain = ControlState { press: None, ..button("Next") };
    let (mut engine, _) = drive(vec![plain.clone()]);
    let seen = engine.observe().unwrap();
    engine.platform().world.borrow_mut().covered = true;
    let result = engine.execute(&press(&seen, "c1", "Next"), &mut yes);
    assert_nothing_sent(&engine, &result);

    let (mut engine, _) = drive(vec![plain]);
    let seen = engine.observe().unwrap();
    assert!(engine.execute(&press(&seen, "c1", "Next"), &mut never).ok);
    assert!(matches!(engine.platform().sent[..], [NativeOp::Click { x: 30, y: 20, .. }]));
}

// MARK: risk and approval

#[test]
fn a_consequential_press_waits_for_the_person() {
    let (mut engine, _) = drive(vec![button("Send\u{202E} now")]);
    let seen = engine.observe().unwrap();
    let mut shown = None;
    let request = command(&seen, "c1", "ax_press", Some(1), ActionArgs::default());
    let result = engine.execute(&request, &mut |question| {
        shown = Some(question.clone());
        false
    });
    assert_nothing_sent(&engine, &result);
    let shown = shown.unwrap();
    assert_eq!(shown.question, "Press “Send now”?");
    assert_eq!(shown.window, "“notes.txt”");
    assert_eq!(shown.bounds, Some(Bounds { x: 10, y: 10, width: 40, height: 20 }));

    let request = command(&seen, "c2", "ax_press", Some(1), ActionArgs::default());
    let result = engine.execute(&request, &mut yes);
    assert_eq!(engine.platform().sent.len(), 1);
    assert!(result.approved);
}

#[test]
fn the_brain_can_only_add_a_question() {
    let (mut engine, _) = drive(vec![button("Next")]);
    let seen = engine.observe().unwrap();
    let review = |value: &str| ActionArgs { review: Some(value.into()), ..Default::default() };
    let flagged = command(&seen, "c1", "ax_press", Some(1), review("required"));
    let result = engine.execute(&flagged, &mut |_| false);
    assert_nothing_sent(&engine, &result);
    let waived = command(&seen, "c2", "ax_press", Some(1), review("approved"));
    let result = engine.execute(&waived, &mut never);
    assert_nothing_sent(&engine, &result);
}

#[test]
fn secure_controls_block_the_window_and_their_contents_never_leave() {
    let mut secret = editor("hunter2");
    secret.secure = true;
    let (mut engine, _) = drive(vec![secret, button("Next")]);
    let seen = engine.observe().unwrap();
    let wire = seen.to_json(None).to_json_string();
    assert!(!format!("{seen:?}{wire}").contains("hunter2"));
    let result = engine.execute(&press(&seen, "c1", "Next"), &mut never);
    assert_nothing_sent(&engine, &result);
}

#[test]
fn an_observation_carries_no_field_contents_titles_or_native_handles() {
    let (mut engine, _) = drive(vec![editor("private diary"), button("my password is hunter2")]);
    let wire = engine.observe().unwrap().to_json(Some("c9")).to_json_string();
    for private in ["diary", "hunter2", "notes.txt", "h-body", "window-1"] {
        assert!(!wire.contains(private), "{private} in {wire}");
    }
    assert!(wire.contains("\"cmd_id\":\"c9\"") && wire.contains("\"active_app\":\"gedit\""));
}

#[test]
fn approval_of_an_edit_covers_only_that_field() {
    let (mut engine, _) = drive(vec![editor("")]);
    let seen = engine.observe().unwrap();
    let mut questions = 0;
    let mut ask = |_: &ApprovalRequest| {
        questions += 1;
        true
    };
    assert!(engine.execute(&typed(&seen, "c1", "one "), &mut ask).verified);
    let seen = engine.observe().unwrap();
    assert!(engine.execute(&typed(&seen, "c2", "two"), &mut ask).verified);
    assert_eq!(questions, 1);

    let handle = ControlHandle("h-other".into());
    engine.platform().world.borrow_mut().scan.controls[0].handle = handle;
    let seen = engine.observe().unwrap();
    let result = engine.execute(&typed(&seen, "c3", "three"), &mut |_| false);
    assert_eq!(result.certainty, DispatchCertainty::NotSent);
    assert_eq!(engine.platform().sent.len(), 2);
}

#[test]
fn replacing_text_shows_what_would_be_lost() {
    let mut field = editor("keep this");
    field.selection = Some((0, 4));
    let (mut engine, _) = drive(vec![field]);
    let seen = engine.observe().unwrap();
    let mut shown = None;
    let mut ask = |question: &ApprovalRequest| {
        shown = Some(question.clone());
        true
    };
    assert!(engine.execute(&typed(&seen, "c1", "drop"), &mut ask).verified);
    let shown = shown.unwrap();
    assert_eq!((shown.text.as_deref(), shown.before.as_deref()), (Some("drop"), Some("keep")));
    assert_eq!(engine.platform().world.borrow().scan.controls[0].value.as_deref(), Some("drop this"));
}

// MARK: readback

#[test]
fn success_needs_the_exact_effect() {
    // Text: characters are counted, not bytes.
    let (mut engine, _) = drive(vec![editor("नमस्ते")]);
    let seen = engine.observe().unwrap();
    let result = engine.execute(&typed(&seen, "c1", " दुनिया"), &mut yes);
    assert!(result.verified);
    assert_eq!(result.certainty, DispatchCertainty::ObservedEffect);

    // An app that changes the text is not a success, and blocks the next step.
    let (mut engine, _) = drive(vec![editor("")]);
    engine.platform_mut().reaction = Box::new(|world, _| {
        world.control("Body").value = Some("autocorrected".into());
        Delivery::Delivered
    });
    let seen = engine.observe().unwrap();
    let result = engine.execute(&typed(&seen, "c1", "teh"), &mut yes);
    assert!(!result.ok && !result.retryable);
    assert_eq!(result.certainty, DispatchCertainty::PossiblySent);
    assert!(engine.authority().has_unresolved_write());
}

#[test]
fn toggles_selections_and_sections_are_verified_by_their_state() {
    for (method, change) in [
        (PressMethod::Toggle, ControlState { toggled: Some(false), ..button("Sidebar") }),
        (PressMethod::Select, ControlState { selected: Some(false), ..button("Sidebar") }),
        (PressMethod::Expand, ControlState { expanded: Some(false), ..button("Sidebar") }),
        (PressMethod::Collapse, ControlState { expanded: Some(true), ..button("Sidebar") }),
    ] {
        let control = ControlState { press: Some(method), ..change };
        let (mut engine, _) = drive(vec![control.clone()]);
        let seen = engine.observe().unwrap();
        assert!(engine.execute(&press(&seen, "c1", "Sidebar"), &mut yes).verified, "{method:?}");

        let (mut engine, _) = drive(vec![control]);
        engine.platform_mut().reaction = Box::new(|_, _| Delivery::Delivered);
        let seen = engine.observe().unwrap();
        let result = engine.execute(&press(&seen, "c1", "Sidebar"), &mut yes);
        assert!(!result.verified, "{method:?}");
        assert_eq!(engine.platform().sent.len(), 1, "{method:?}: only reading is repeated");
    }
}

#[test]
fn a_visible_change_is_reported_as_sent_and_not_as_verified() {
    let (mut engine, _) = drive(vec![button("Next")]);
    engine.platform_mut().reaction = Box::new(|world, _| {
        world.scan.controls.push(button("Page 2"));
        Delivery::Delivered
    });
    let seen = engine.observe().unwrap();
    let result = engine.execute(&press(&seen, "c1", "Next"), &mut never);
    assert_eq!((result.ok, result.verified, result.change_observed), (true, false, true));
    assert_eq!(result.certainty, DispatchCertainty::Dispatched);
}

#[test]
fn an_approved_press_with_no_visible_effect_is_uncertain() {
    let (mut engine, _) = drive(vec![button("Send")]);
    let seen = engine.observe().unwrap();
    let result = engine.execute(&press(&seen, "c1", "Send"), &mut yes);
    assert_eq!(result.certainty, DispatchCertainty::PossiblySent);
    assert!(engine.authority().has_unresolved_write());
}

// MARK: uncertain writes and repeats

#[test]
fn an_uncertain_write_blocks_everything_until_the_person_has_looked() {
    let (mut engine, _) = drive(vec![button("Next"), button("Back")]);
    // Even a visible change does not settle an input the system did not confirm.
    engine.platform_mut().reaction = Box::new(|world, _| {
        world.scan.controls.push(button("Page 2"));
        Delivery::Unknown
    });
    let seen = engine.observe().unwrap();
    let result = engine.execute(&press(&seen, "c1", "Next"), &mut never);
    assert_eq!(result.certainty, DispatchCertainty::PossiblySent);
    assert!(!result.retryable);
    assert_eq!(engine.platform().sent.len(), 1);

    let seen = engine.observe().expect("looking is still allowed");
    for (id, label) in [("c2", "Next"), ("c3", "Back")] {
        let blocked = engine.execute(&press(&seen, id, label), &mut yes);
        assert_eq!(blocked.certainty, DispatchCertainty::NotSent);
    }
    assert_eq!(engine.platform().sent.len(), 1);

    engine.authority().person_checked_result();
    let mut repeated = false;
    let result = engine.execute(&press(&seen, "c4", "Next"), &mut |question| {
        repeated = question.repeated;
        false
    });
    assert!(repeated, "a harmless name still asks when it may already have been sent");
    assert_eq!(result.certainty, DispatchCertainty::NotSent);
    assert_eq!(engine.platform().sent.len(), 1);
}

#[test]
fn the_same_input_asks_unless_its_effect_was_seen() {
    let (mut engine, _) = drive(vec![button("Next")]);
    let mut page = 1;
    engine.platform_mut().reaction = Box::new(move |world, _| {
        page += 1;
        world.scan.controls.push(button(&format!("Page {page}")));
        Delivery::Delivered
    });
    for id in ["c1", "c2", "c3"] {
        let seen = engine.observe().unwrap();
        assert!(engine.execute(&press(&seen, id, "Next"), &mut never).change_observed);
    }
    engine.platform_mut().reaction = Box::new(|_, _| Delivery::Delivered);
    let seen = engine.observe().unwrap();
    assert!(!engine.execute(&press(&seen, "c4", "Next"), &mut never).change_observed);
    let seen = engine.observe().unwrap();
    let result = engine.execute(&press(&seen, "c5", "Next"), &mut |question| {
        assert!(question.repeated);
        false
    });
    assert_eq!(result.certainty, DispatchCertainty::NotSent);
    assert_eq!(engine.platform().sent.len(), 4);
}

#[test]
fn typing_the_same_text_again_always_asks() {
    let (mut engine, _) = drive(vec![editor("")]);
    let seen = engine.observe().unwrap();
    assert!(engine.execute(&typed(&seen, "c1", "hello"), &mut yes).verified);
    let seen = engine.observe().unwrap();
    let result = engine.execute(&typed(&seen, "c2", "hello"), &mut |question| {
        assert!(question.repeated);
        false
    });
    assert_eq!(result.certainty, DispatchCertainty::NotSent);
    assert_eq!(engine.platform().sent.len(), 1);
}

#[test]
fn a_proven_failure_to_send_leaves_nothing_uncertain() {
    let (mut engine, _) = drive(vec![button("Next")]);
    engine.platform_mut().reaction = Box::new(|_, _| Delivery::NotSent("The input was blocked.".into()));
    let seen = engine.observe().unwrap();
    let result = engine.execute(&press(&seen, "c1", "Next"), &mut never);
    assert_eq!(result.certainty, DispatchCertainty::NotSent);
    assert!(!engine.authority().has_unresolved_write());
    engine.platform_mut().reaction = Box::new(|_, _| Delivery::Delivered);
    let seen = engine.observe().unwrap();
    assert!(engine.execute(&press(&seen, "c2", "Next"), &mut never).ok);
}

// MARK: Stop

#[test]
fn stop_before_during_and_after_the_question_sends_nothing() {
    let (mut engine, _) = drive(vec![button("Send")]);
    let seen = engine.observe().unwrap();
    let authority = engine.authority();
    let result = engine.execute(&press(&seen, "c1", "Send"), &mut |_| {
        // Another thread presses Stop, then the person's Yes arrives late.
        let authority = authority.clone();
        std::thread::spawn(move || authority.stop(StopCause::Stop)).join().unwrap();
        true
    });
    assert_nothing_sent(&engine, &result);
    assert!(engine.platform().released > 0);
    let result = engine.execute(&press(&seen, "c2", "Send"), &mut never);
    assert_nothing_sent(&engine, &result);
    assert!(engine.observe().is_err(), "a stopped session does not read the screen either");
}

#[test]
fn a_new_request_fences_an_approved_command() {
    let (mut engine, _) = drive(vec![button("Send")]);
    let seen = engine.observe().unwrap();
    let authority = engine.authority();
    let result = engine.execute(&press(&seen, "c1", "Send"), &mut |_| {
        authority.next_turn();
        true
    });
    assert_nothing_sent(&engine, &result);
}

#[test]
fn stop_during_readback_reports_uncertainty_and_never_success() {
    let (mut engine, clock) = drive(vec![editor("")]);
    let seen = engine.observe().unwrap();
    let (authority, sleeping) = (engine.authority(), clock.clone());
    engine.platform_mut().reaction = Box::new(move |_, _| {
        sleeping.stop_during_readback(authority.clone());
        Delivery::Delivered
    });
    let result = engine.execute(&typed(&seen, "c1", "hi"), &mut yes);
    assert_eq!(result.certainty, DispatchCertainty::PossiblySent);
    assert!(!result.ok);
    assert_eq!(engine.platform().sent.len(), 1);
    assert!(engine.authority().has_unresolved_write());
}

#[test]
fn stop_while_the_input_is_going_out_is_not_a_success() {
    let (mut engine, _) = drive(vec![editor("")]);
    let authority = engine.authority();
    engine.platform_mut().reaction = Box::new(move |world, op| {
        authority.stop(StopCause::Takeover);
        world.apply(op);
        Delivery::Delivered
    });
    let seen = engine.observe().unwrap();
    let result = engine.execute(&typed(&seen, "c1", "hi"), &mut yes);
    assert_eq!(result.certainty, DispatchCertainty::PossiblySent);
    assert!(engine.platform().released > 0, "held keys are let go");
}

#[test]
fn losing_the_takeover_monitor_stops_drive() {
    let (mut engine, _) = drive(vec![button("Send")]);
    let seen = engine.observe().unwrap();
    let world = engine.platform().world.clone();
    let result = engine.execute(&press(&seen, "c1", "Send"), &mut |_| {
        world.borrow_mut().monitor_healthy = false;
        true
    });
    assert_nothing_sent(&engine, &result);
    assert_eq!(engine.authority().stop_cause(), Some(StopCause::MonitorLost));
}

#[test]
fn answering_a_question_is_not_a_takeover_but_the_hand_must_rest() {
    let edit = |moves_for: f64| {
        let (mut engine, clock) = drive(vec![editor("")]);
        let seen = engine.observe().unwrap();
        let authority = engine.authority();
        let result = engine.execute(&typed(&seen, "c1", "hi"), &mut |_| {
            authority.person_used_input();
            clock.person_moves_until(authority.clone(), NOW + moves_for);
            true
        });
        (engine, result)
    };
    let (_, result) = edit(1.0);
    assert!(result.verified, "{result:?}");
    let (engine, result) = edit(60.0);
    assert_nothing_sent(&engine, &result);
    assert!(engine.authority().is_active());
}

#[test]
fn the_persons_input_during_readback_is_a_takeover() {
    let (mut engine, clock) = drive(vec![editor("")]);
    let seen = engine.observe().unwrap();
    let authority = engine.authority();
    engine.platform_mut().reaction = Box::new(move |_, _| {
        clock.person_moves_until(authority.clone(), NOW + 60.0);
        Delivery::Delivered
    });
    let result = engine.execute(&typed(&seen, "c1", "hi"), &mut yes);
    assert_eq!(result.certainty, DispatchCertainty::PossiblySent);
    assert_eq!(engine.authority().stop_cause(), Some(StopCause::Takeover));
}

// MARK: modes and vocabulary

#[test]
fn background_mode_never_uses_the_keyboard_pointer_or_focus() {
    let plain = ControlState { press: None, ..button("Next") };
    let mut idle = editor("");
    idle.focused = false;
    for (kind, element, args, controls) in [
        ("type", None, ActionArgs { text: Some("hi".into()), ..Default::default() }, vec![editor("")]),
        ("press", None, ActionArgs { keys: Some("home".into()), ..Default::default() }, vec![editor("")]),
        ("focus", Some(1), ActionArgs::default(), vec![idle]),
        ("ax_press", Some(1), ActionArgs::default(), vec![plain]),
    ] {
        let (mut engine, _) = engine_in(ExecutionMode::Background, controls);
        let seen = engine.observe().unwrap();
        let result = engine.execute(&command(&seen, "c1", kind, element, args), &mut yes);
        assert_nothing_sent(&engine, &result);
    }
    let (mut engine, _) = engine_in(ExecutionMode::Background, vec![button("Next")]);
    let seen = engine.observe().unwrap();
    assert!(engine.execute(&press(&seen, "c1", "Next"), &mut never).ok);
}

#[test]
fn an_input_the_platform_cannot_send_is_refused_before_asking() {
    let (mut engine, _) = drive(vec![editor("")]);
    engine.platform().world.borrow_mut().unsupported = vec![InputClass::Insertion, InputClass::Keyboard];
    let seen = engine.observe().unwrap();
    let result = engine.execute(&typed(&seen, "c1", "hi"), &mut never);
    assert_nothing_sent(&engine, &result);
    let result = engine.execute(&keys(&seen, "c2", "home"), &mut never);
    assert_nothing_sent(&engine, &result);
}

#[test]
fn unsupported_and_malformed_commands_send_nothing() {
    let (mut engine, _) = drive(vec![editor(""), button("Next")]);
    let seen = engine.observe().unwrap();
    for (n, kind) in ["pixel_click", "drag", "open", "menu", "select", "undo", "scroll", "shell", ""].iter().enumerate() {
        let request = command(&seen, &format!("c{n}"), kind, seen.reference("Next"), ActionArgs::default());
        let result = engine.execute(&request, &mut never);
        assert_nothing_sent(&engine, &result);
    }
    for (n, args) in [
        ActionArgs { count: Some(2), ..Default::default() },
        ActionArgs { button: Some("right".into()), ..Default::default() },
        ActionArgs { x: Some(3), y: Some(4), ..Default::default() },
        ActionArgs { repeat: Some((1, 3)), ..Default::default() },
    ]
    .into_iter()
    .enumerate()
    {
        let request = command(&seen, &format!("d{n}"), "ax_press", seen.reference("Next"), args);
        let result = engine.execute(&request, &mut never);
        assert_nothing_sent(&engine, &result);
    }
    let result = engine.execute(&keys(&seen, "e1", "cmd+s"), &mut never);
    assert_nothing_sent(&engine, &result);

    for raw in [
        r#"{}"#,
        r#"{"cmd_id":"x","kind":"type"}"#,
        r#"{"cmd_id":"x","kind":"type","args":{"x":1.5},"permit":{},"action_proof":""}"#,
        r#"{"cmd_id":"x","kind":"type","args":{"text":7},"permit":{},"action_proof":""}"#,
        r#"{"cmd_id":"x","kind":"type","args":[],"permit":{},"action_proof":""}"#,
    ] {
        let reply = engine.handle(&JsonValue::parse(raw).unwrap(), &mut never);
        assert_eq!(reply.get("dispatch_certainty").and_then(|v| v.as_str()), Some("not_sent"), "{raw}");
        assert_eq!(reply.get("ok").and_then(|v| v.as_bool()), Some(false));
    }
    assert!(engine.platform().sent.is_empty());
}

#[test]
fn looking_is_reported_as_verified_without_a_write() {
    let (mut engine, _) = drive(vec![button("Next")]);
    let seen = engine.observe().unwrap();
    let expect = ActionArgs { expect: Some("gedit".into()), ..Default::default() };
    let result = engine.execute(&command(&seen, "c1", "verify", None, expect.clone()), &mut never);
    assert!(result.verified);
    assert_eq!(result.certainty, DispatchCertainty::NotSent);
    engine.platform().world.borrow_mut().window.window = "other".into();
    let result = engine.execute(&command(&seen, "c2", "verify", None, expect), &mut never);
    assert_nothing_sent(&engine, &result);
}

// MARK: the real brain

fn python(script: &str, argument: &str) -> Option<String> {
    let brain = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../brain/src");
    let python = std::env::var("CANOPY_TEST_BRAIN_PYTHON").unwrap_or_else(|_| "python3".into());
    let run = |args: &[&str]| std::process::Command::new(&python).env("PYTHONPATH", &brain).args(args).output();
    if !run(&["-c", "import canopy_brain, websockets"]).is_ok_and(|out| out.status.success()) {
        eprintln!("skipped brain comparison: canopy_brain does not import");
        return None;
    }
    let out = run(&["-c", script, argument]).unwrap();
    assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
    Some(String::from_utf8(out.stdout).unwrap())
}

#[test]
fn commands_signed_by_the_brain_run_and_their_results_are_understood() {
    let sign = r#"
import json
from canopy_brain.safety import PermitIssuer
issuer = PermitIssuer(secret=b"0123456789abcdef0123456789abcdef")
rows = [
    ("type", None, {"text": "नमस्ते: \"दुनिया\" 😀"}, {}),
    ("ax_press", 1, {"review": "required"}, {"display_id": 3, "display_scale": 1.5}),
    ("ax_press", 1, {}, {}),
    ("verify", None, {"expect": "gedit"}, {}),
]
for number, (kind, element, args, extra) in enumerate(rows, 1):
    command = {"cmd_id": f"cmd-{number}", "kind": kind, "line": "", "args": args}
    if element is not None:
        command["element"] = element
    permit = issuer.issue(session_id="session-1", cmd_id=command["cmd_id"], target_app="gedit", frame_seq=0,
                          now=1000.0004, native_question=True, capture_generation=number, window_id=1, **extra)
    command["action_proof"] = issuer.action_proof(command, permit)
    print(json.dumps({**command, "permit": permit.to_dict()}))
"#;
    let Some(commands) = python(sign, "") else { return };
    let (mut engine, clock) = drive(vec![button("Next"), editor("")]);
    clock.now.set(1_000.001);
    let mut rows = Vec::new();
    for line in commands.lines() {
        engine.observe().unwrap();
        let data = JsonValue::parse(line).unwrap();
        let result = engine.handle(&data, &mut yes);
        if engine.authority().has_unresolved_write() {
            engine.authority().person_checked_result();
        }
        rows.push(JsonValue::obj(vec![("command", data), ("result", result)]));
    }
    assert_eq!(engine.platform().sent.len(), 3);

    let read = r#"
import asyncio, json, sys
from canopy_brain.dispatch import DesktopDispatch
from canopy_brain.protocol import Envelope
async def main():
    for row in json.loads(sys.argv[1]):
        command = row["command"]
        permit = command.pop("permit")
        async def send(_):
            assert dispatch.receive(Envelope("action.result", row["result"], session="session-1"))
        dispatch = DesktopDispatch("session-1", send, 5)
        dispatch.general = True
        result = await dispatch.execute(command, permit)
        print(command["kind"], result["ok"], result["status"], str(result["dispatch_certainty"].value), result.get("retryable"))
asyncio.run(main())
"#;
    let seen = python(read, &JsonValue::Array(rows).to_json_string()).unwrap();
    let seen: Vec<&str> = seen.lines().collect();
    assert_eq!(
        seen,
        [
            "type True verified observed_effect None",
            // Approved, then nothing visibly changed: uncertain, never retried.
            "ax_press False failed possibly_sent False",
            // The same press again was asked about, answered, and is again uncertain.
            "ax_press False failed possibly_sent False",
            "verify True verified not_sent None",
        ]
    );
}
