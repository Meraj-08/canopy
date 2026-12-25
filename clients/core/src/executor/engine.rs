//! Turns one signed command into at most one native input, and says honestly
//! what is known about its effect.
//!
//! Order matters and is the same for every platform:
//! permit, target, risk, question, target again, commit, one write, readback.

use super::authority::{ExecutionAuthority, StopCause};
use super::platform::{
    normalize_newlines, Bounds, Chord, ControlHandle, ControlState, Delivery, InputClass, NativeOp,
    PlatformExecutor, PressMethod, Role, WindowIdentity, WindowScan,
};
use super::risk::{self, Risk};
use super::wire::{ActionRequest, ActionResult, DispatchCertainty, PermitScope};
use crate::request_secrets;
use crate::safety::PrivacyFilter;
use canopy_protocol::json::JsonValue;
use canopy_protocol::ExecutionMode;
use std::collections::{HashMap, HashSet};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const TARGET_CHANGED: &str = "The window changed before the action. Nothing was sent.";
const STOPPED: &str = "Stopped before the action. Nothing was sent.";
const OBSERVE_FIRST: &str = "The window must be read again first.";

pub trait Clock {
    /// Seconds since 1970, as in the permit.
    fn wall(&self) -> f64;
    /// Never goes back when the computer's time is changed.
    fn elapsed(&self) -> Duration;
    fn sleep(&self, duration: Duration);
}

#[derive(Debug)]
pub struct SystemClock(Instant);

impl Default for SystemClock {
    fn default() -> Self {
        Self(Instant::now())
    }
}

impl Clock for SystemClock {
    fn wall(&self) -> f64 {
        // A clock set before 1970 makes every permit look expired or early.
        SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs_f64()).unwrap_or(0.0)
    }

    fn elapsed(&self) -> Duration {
        self.0.elapsed()
    }

    fn sleep(&self, duration: Duration) {
        std::thread::sleep(duration);
    }
}

#[derive(Debug, Clone)]
pub struct ExecutorConfig {
    pub session_id: String,
    /// The loopback owner token. It signs permits and is never sent or logged.
    pub owner_token: Vec<u8>,
    pub mode: ExecutionMode,
    /// The person agreed that Canopy may control this computer.
    pub control_consent: bool,
    /// How long to look for the effect. Only reading is repeated.
    pub settle: Duration,
    pub interval: Duration,
    /// Give the same authority to the input monitor before the executor is made.
    pub authority: ExecutionAuthority,
}

impl ExecutorConfig {
    pub fn new(session_id: impl Into<String>, owner_token: impl Into<Vec<u8>>, mode: ExecutionMode) -> Self {
        Self {
            session_id: session_id.into(),
            owner_token: owner_token.into(),
            mode,
            control_consent: false,
            settle: Duration::from_millis(1200),
            interval: Duration::from_millis(80),
            authority: ExecutionAuthority::new(),
        }
    }
}

/// What the person is asked. Built only from what this computer read. The
/// planner's own reasoning is never shown as a reason to agree.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ApprovalRequest {
    pub app: String,
    pub window: String,
    pub question: String,
    pub reason: String,
    /// The exact text or shortcut to be sent, in full.
    pub text: Option<String>,
    /// Text that would be lost.
    pub before: Option<String>,
    /// Where the control is on screen, to outline it.
    pub bounds: Option<Bounds>,
    pub repeated: bool,
}

/// One control as the brain sees it.
#[derive(Debug, Clone, PartialEq)]
pub struct ObservedControl {
    pub reference: u64,
    pub ambiguous: bool,
    state: ControlState,
}

impl ObservedControl {
    pub fn state(&self) -> &ControlState {
        &self.state
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct Observation {
    pub window: WindowIdentity,
    pub window_id: u64,
    pub generation: u64,
    pub complete: bool,
    pub controls: Vec<ObservedControl>,
}

impl Observation {
    pub fn has_secure_control(&self) -> bool {
        self.controls.iter().any(|control| control.state.secure)
    }

    pub fn reference(&self, label: &str) -> Option<u64> {
        self.controls.iter().find(|control| control.state.label == label).map(|control| control.reference)
    }

    /// The `data` of an `ax.elements` message. Field contents and window titles
    /// stay on this computer; the first version of this client shares neither.
    pub fn to_json(&self, after_command: Option<&str>) -> JsonValue {
        let elements = self
            .controls
            .iter()
            .map(|control| {
                let state = &control.state;
                let label = if state.secure || request_secrets::blocks(&state.label) {
                    "Private".to_string()
                } else {
                    state.label.chars().take(160).collect()
                };
                let bounds = state.bounds;
                JsonValue::obj(vec![
                    ("ref", JsonValue::Number(control.reference as f64)),
                    ("role", JsonValue::String(state.role.wire_name().into())),
                    ("label", JsonValue::String(label)),
                    (
                        "frame",
                        JsonValue::Array(
                            [bounds.x, bounds.y, bounds.width, bounds.height]
                                .map(|n| JsonValue::Number(f64::from(n)))
                                .to_vec(),
                        ),
                    ),
                    ("enabled", JsonValue::Bool(state.enabled)),
                    ("focused", JsonValue::Bool(state.focused)),
                    ("secure", JsonValue::Bool(state.secure)),
                    ("ambiguous", JsonValue::Bool(control.ambiguous)),
                ])
            })
            .collect();
        let mut entries = vec![
            ("active_app", JsonValue::String(self.window.app_id.clone())),
            ("elements", JsonValue::Array(elements)),
            (
                "scan_status",
                JsonValue::String(if self.complete { "complete" } else { "truncated" }.into()),
            ),
            ("capture_generation", JsonValue::Number(self.generation as f64)),
            ("window_id", JsonValue::Number(self.window_id as f64)),
        ];
        if let Some(cmd_id) = after_command {
            entries.push(("cmd_id", JsonValue::String(cmd_id.into())));
        }
        JsonValue::obj(entries)
    }
}

/// An input as the person would recognize it. Names, not native handles, so a
/// redrawn button does not look like a new one.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct InputKey {
    app: String,
    kind: &'static str,
    role: Option<Role>,
    label: String,
    content: String,
}

/// The exact field an earlier approval was given for.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct FieldKey {
    pid: u32,
    process_start: u64,
    window: String,
    control: ControlHandle,
    label: String,
}

/// The proof that would show this input did its work.
#[derive(Debug, Clone, PartialEq, Eq)]
enum Proof {
    Text(String),
    Focused,
    Toggled(bool),
    Selected,
    Expanded(bool),
    /// Only a change can be seen, which is not proof.
    None,
}

struct Plan {
    op: NativeOp,
    target: Option<ControlState>,
    proof: Proof,
    risk: Risk,
    question: String,
    text: Option<String>,
    before: Option<String>,
    key: InputKey,
    field: Option<FieldKey>,
}

/// A bounded fingerprint of the window's structure. Labels are left out: a
/// clock or a counter changes on its own.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Picture {
    window: WindowIdentity,
    focused: Option<ControlHandle>,
    structure: Vec<(ControlHandle, Role)>,
    target: Option<ControlState>,
}

pub struct DesktopExecutor<P: PlatformExecutor, C: Clock = SystemClock> {
    platform: P,
    clock: C,
    config: ExecutorConfig,
    authority: ExecutionAuthority,
    privacy: PrivacyFilter,
    observation: Option<Observation>,
    generation: u64,
    windows: Vec<WindowIdentity>,
    references: HashMap<(u64, ControlHandle), u64>,
    used_permits: HashSet<String>,
    used_commands: HashSet<String>,
    sent: HashSet<InputKey>,
    /// The last press, once its effect was seen. Pressing "Next" again after
    /// the page moved is a new step, not a repeat.
    reopened: Option<InputKey>,
    approved_fields: HashSet<FieldKey>,
}

impl<P: PlatformExecutor> DesktopExecutor<P, SystemClock> {
    pub fn new(platform: P, config: ExecutorConfig) -> Result<Self, String> {
        Self::with_clock(platform, config, SystemClock::default())
    }
}

impl<P: PlatformExecutor, C: Clock> DesktopExecutor<P, C> {
    pub fn with_clock(platform: P, config: ExecutorConfig, clock: C) -> Result<Self, String> {
        if config.owner_token.len() < 32 || config.session_id.is_empty() {
            return Err("Canopy needs an authenticated session before it can act.".into());
        }
        if !config.mode.allows_ax_mutation() {
            return Err("This mode does not change anything on the computer.".into());
        }
        if !config.control_consent {
            return Err("Canopy will not control this computer without consent.".into());
        }
        if config.mode == ExecutionMode::Drive && !platform.takeover_monitor_healthy() {
            return Err("Canopy cannot notice when you take over, so Drive stays off.".into());
        }
        if !config.authority.is_active() {
            return Err("This session was stopped. Start a new one.".into());
        }
        Ok(Self {
            platform,
            clock,
            authority: config.authority.clone(),
            config,
            privacy: PrivacyFilter::default(),
            observation: None,
            generation: 0,
            windows: Vec::new(),
            references: HashMap::new(),
            used_permits: HashSet::new(),
            used_commands: HashSet::new(),
            sent: HashSet::new(),
            reopened: None,
            approved_fields: HashSet::new(),
        })
    }

    pub fn platform(&self) -> &P {
        &self.platform
    }

    pub fn platform_mut(&mut self) -> &mut P {
        &mut self.platform
    }

    /// For Stop buttons, the socket reader and input hooks on other threads.
    pub fn authority(&self) -> ExecutionAuthority {
        self.authority.clone()
    }

    pub fn stop(&mut self, cause: StopCause) {
        self.authority.stop(cause);
        self.observation = None;
        self.platform.release_inputs();
    }

    fn check_monitor(&mut self) {
        if self.config.mode == ExecutionMode::Drive && !self.platform.takeover_monitor_healthy() {
            self.authority.stop(StopCause::MonitorLost);
        }
    }

    /// Read the window in front. Each reading replaces the last one, and a
    /// permit is valid only for the reading it was signed for.
    pub fn observe(&mut self) -> Result<Observation, String> {
        self.observation = None;
        self.check_monitor();
        if !self.authority.is_active() {
            return Err("Stopped.".into());
        }
        let window = self.platform.foreground_window().map_err(|error| error.0)?;
        if window.pid == std::process::id() {
            return Err("Canopy does not act on its own window.".into());
        }
        self.privacy.is_app_allowed(&window.app_id, &window.title)?;
        if risk::protected_app(&window.app_id) {
            return Err("Canopy does not operate this app.".into());
        }
        let mut scan = self.platform.scan(&window).map_err(|error| error.0)?;
        if self.platform.foreground_window().map_err(|error| error.0)? != window {
            return Err("The window changed while it was being read.".into());
        }
        scrub(&mut scan);
        self.generation += 1;
        let window_id = match self.windows.iter().position(|known| known.same_window(&window)) {
            Some(index) => index as u64 + 1,
            None => {
                self.windows.push(window.clone());
                self.windows.len() as u64
            }
        };
        let mut handles = HashSet::new();
        let unique = scan.controls.iter().all(|control| handles.insert(control.handle.clone()));
        let names = name_counts(&scan);
        let controls = scan
            .controls
            .into_iter()
            .map(|state| {
                // A number is never reused, so an old one cannot reach a new control.
                let next = self.references.len() as u64 + 1;
                let reference = *self.references.entry((window_id, state.handle.clone())).or_insert(next);
                let ambiguous = names[&(state.role, state.label.clone())] > 1;
                ObservedControl { reference, ambiguous, state }
            })
            .collect();
        let observation = Observation {
            window,
            window_id,
            generation: self.generation,
            complete: scan.complete && unique,
            controls,
        };
        self.observation = Some(observation.clone());
        Ok(observation)
    }

    /// Handle the `data` of one `action.execute` and return the `data` of its
    /// `action.result`. `ask` blocks until the person answers.
    pub fn handle(&mut self, data: &JsonValue, ask: &mut dyn FnMut(&ApprovalRequest) -> bool) -> JsonValue {
        match ActionRequest::parse(data) {
            Ok(request) => self.execute(&request, ask).to_json(&request.cmd_id),
            Err(error) => {
                let cmd_id = data.get("cmd_id").and_then(|id| id.as_str()).unwrap_or("");
                ActionResult::refused(&error).to_json(cmd_id)
            }
        }
    }

    pub fn execute(&mut self, request: &ActionRequest, ask: &mut dyn FnMut(&ApprovalRequest) -> bool) -> ActionResult {
        self.check_monitor();
        let turn = match self.authority.begin() {
            Ok(turn) => turn,
            Err(reason) => return ActionResult::refused(reason),
        };
        let result = self.run(request, turn, ask);
        self.authority.end();
        if !self.authority.is_active() {
            self.platform.release_inputs();
        }
        result
    }

    fn run(
        &mut self,
        request: &ActionRequest,
        turn: u64,
        ask: &mut dyn FnMut(&ApprovalRequest) -> bool,
    ) -> ActionResult {
        let Some(observed) = self.observation.clone() else {
            return ActionResult::stale(OBSERVE_FIRST);
        };
        if let Err(reason) = request.authorize(&PermitScope {
            owner_token: &self.config.owner_token,
            session_id: &self.config.session_id,
            app_id: &observed.window.app_id,
            capture_generation: observed.generation,
            window_id: observed.window_id,
            now: self.clock.wall(),
        }) {
            return ActionResult::refused(reason);
        }
        // Spent now, whatever happens next. Only a new permit can try again.
        let new_permit = self.used_permits.insert(request.permit.permit_id.clone());
        let new_command = self.used_commands.insert(request.cmd_id.clone());
        if !new_permit || !new_command {
            return ActionResult::refused("Permit already used");
        }
        match request.args.review.as_deref() {
            None | Some("required") => {}
            Some(_) => return ActionResult::refused("Unknown review request"),
        }
        if request.args.repeat.is_some() {
            return ActionResult::refused("Repeated presses are not available on this computer.");
        }
        if matches!(request.kind.as_str(), "inspect" | "verify") {
            return self.inspect(request, &observed);
        }
        if observed.has_secure_control() {
            return ActionResult::refused("Secure control detected. Nothing was sent.");
        }
        if !observed.complete {
            return ActionResult::stale("The window could not be read completely. Nothing was sent.");
        }
        let plan = match self.plan(request, &observed) {
            Ok(plan) => plan,
            Err(refusal) => return refusal,
        };
        if let Err(reason) = self.allowed(plan.op.class()) {
            return ActionResult::refused(&reason);
        }
        // Do not bother the person about a target that is already gone.
        if let Err(refusal) = self.recheck(&observed, &plan) {
            return refusal;
        }
        let repeated = self.sent.contains(&plan.key) && self.reopened.as_ref() != Some(&plan.key);
        let mut decision = plan.risk;
        if request.args.review.is_some() {
            decision = decision.at_least_ask("This step was flagged for your approval.");
        }
        if repeated {
            decision = decision.at_least_ask("This may already have been sent.");
        }
        let asked = match decision {
            Risk::Refuse(reason) => return ActionResult::refused(reason),
            Risk::Run => false,
            Risk::Ask(reason) => {
                let approval = ApprovalRequest {
                    app: quoted(&observed.window.app_id),
                    window: quoted(&observed.window.title),
                    question: plan.question.clone(),
                    reason: if repeated && reason != "This may already have been sent." {
                        format!("This may already have been sent. {reason}")
                    } else {
                        reason.to_string()
                    },
                    text: plan.text.clone(),
                    before: plan.before.clone(),
                    bounds: plan.target.as_ref().map(|target| target.bounds),
                    repeated,
                };
                self.authority.set_asking(true);
                let approved = ask(&approval);
                let rested = approved && self.wait_for_rest();
                self.authority.set_asking(false);
                if !approved {
                    return ActionResult::refused("You did not approve this step.");
                }
                if !rested {
                    return ActionResult::refused("The mouse or keyboard was still in use. Nothing was sent.");
                }
                true
            }
        };
        let mut result = self.send(request, turn, &observed, &plan, asked);
        result.approved = asked;
        result
    }

    /// The hand that pressed Allow is still on the mouse. Wait for it to rest,
    /// so its last movement is neither a takeover nor mixed into the action.
    fn wait_for_rest(&self) -> bool {
        if self.config.mode != ExecutionMode::Drive {
            return true;
        }
        for _ in 0..20 {
            let before = self.authority.answers();
            self.clock.sleep(Duration::from_millis(250));
            if !self.authority.is_active() || self.authority.answers() == before {
                return true;
            }
        }
        false
    }

    fn inspect(&mut self, request: &ActionRequest, observed: &Observation) -> ActionResult {
        if request.kind == "verify" && request.args.expect.as_deref() != Some(observed.window.app_id.as_str()) {
            return ActionResult::refused("Canopy cannot check that here.");
        }
        match self.platform.foreground_window() {
            Ok(window) if window.same_window(&observed.window) => {
                ActionResult::inspected("Foreground application identity matched")
            }
            _ => ActionResult::stale("Expected application is not in front."),
        }
    }

    fn allowed(&self, class: InputClass) -> Result<(), String> {
        if self.config.mode == ExecutionMode::Background && class != InputClass::Semantic {
            return Err("Background mode does not use your keyboard or pointer.".into());
        }
        self.platform.supports(class)
    }

    fn plan(&self, request: &ActionRequest, observed: &Observation) -> Result<Plan, ActionResult> {
        let args = &request.args;
        let app = observed.window.app_id.as_str();
        let referenced = |reference: Option<i64>| -> Result<ControlState, ActionResult> {
            let control = observed
                .controls
                .iter()
                .find(|control| Some(control.reference) == reference.and_then(|r| u64::try_from(r).ok()))
                .ok_or_else(|| ActionResult::stale("Use an observed control."))?;
            if control.ambiguous || !control.state.enabled {
                return Err(ActionResult::stale("This control is disabled or shares its name with another."));
            }
            Ok(control.state.clone())
        };
        // Keys go wherever the focus is, so it has to be known exactly.
        let focused = || -> Result<ControlState, ActionResult> {
            let mut all = observed.controls.iter().filter(|control| control.state.focused);
            match (all.next(), all.next()) {
                (Some(only), None) if request.element.is_none() || request.element == Some(only.reference as i64) => {
                    referenced(Some(only.reference as i64))
                }
                _ => Err(ActionResult::stale("The focused control is not known.")),
            }
        };
        let key = |kind: &'static str, control: Option<&ControlState>, content: &str| InputKey {
            app: app.to_string(),
            kind,
            role: control.map(|c| c.role),
            label: control.map(|c| c.label.clone()).unwrap_or_default(),
            content: content.to_string(),
        };
        match request.kind.as_str() {
            "ax_press" | "click" => {
                if args.x.is_some()
                    || args.y.is_some()
                    || args.button.as_deref().unwrap_or("left") != "left"
                    || args.count.unwrap_or(1) != 1
                {
                    return Err(ActionResult::refused("Only a single ordinary press is supported."));
                }
                let control = referenced(request.element)?;
                if control.role.is_editor() && control.press.is_none() {
                    return self.plan_focus(control, app, key);
                }
                if control.selected == Some(true) && control.press == Some(PressMethod::Select) {
                    return Err(ActionResult::stale("This is already selected."));
                }
                let proof = match control.press {
                    Some(PressMethod::Toggle) => match control.toggled {
                        Some(on) => Proof::Toggled(!on),
                        None => Proof::None,
                    },
                    Some(PressMethod::Select) => Proof::Selected,
                    Some(PressMethod::Expand) => Proof::Expanded(true),
                    Some(PressMethod::Collapse) => Proof::Expanded(false),
                    Some(PressMethod::Invoke) | None => Proof::None,
                };
                let op = match (control.press, control.bounds.center()) {
                    (Some(method), _) => NativeOp::Press { control: control.handle.clone(), method },
                    (None, Some((x, y))) => NativeOp::Click { control: control.handle.clone(), x, y },
                    (None, None) => return Err(ActionResult::stale("This control cannot be pressed.")),
                };
                Ok(Plan {
                    op,
                    proof,
                    risk: risk::press(&control, app),
                    question: format!("Press {}?", quoted(&control.label)),
                    text: None,
                    before: None,
                    key: key("press", Some(&control), ""),
                    field: None,
                    target: Some(control),
                })
            }
            "focus" => self.plan_focus(referenced(request.element)?, app, key),
            "ax_set" => {
                let control = referenced(request.element)?;
                let text = args.value.clone().ok_or_else(|| ActionResult::refused("Missing value"))?;
                if !control.accepts_value {
                    return Err(ActionResult::stale("This field is not writable."));
                }
                let op = NativeOp::SetValue { control: control.handle.clone(), text: text.clone() };
                let prior = control.value.clone();
                let expected = text.clone();
                self.plan_text(control, observed, op, text, prior, expected, true, key)
            }
            "type" => {
                let control = focused()?;
                let text = args.text.clone().ok_or_else(|| ActionResult::refused("Missing text"))?;
                let (Some(prior), Some((start, end))) = (control.value.clone(), control.selection) else {
                    return Err(ActionResult::stale("The insertion point is not readable."));
                };
                let length = prior.chars().count();
                if !control.accepts_insertion || start > end || end > length {
                    return Err(ActionResult::stale("This field does not accept inserted text."));
                }
                let head: String = prior.chars().take(start).collect();
                let tail: String = prior.chars().skip(end).collect();
                let lost: String = prior.chars().skip(start).take(end - start).collect();
                let expected = format!("{head}{text}{tail}");
                let op = NativeOp::Insert {
                    control: control.handle.clone(),
                    text: text.clone(),
                    selection: (start, end),
                };
                self.plan_text(control, observed, op, text, Some(prior), expected, false, key).map(|mut plan| {
                    if !lost.is_empty() {
                        plan.before = Some(lost);
                    }
                    plan
                })
            }
            "press" => {
                let chord = args
                    .keys
                    .as_deref()
                    .ok_or("Missing keys")
                    .and_then(Chord::parse)
                    .map_err(ActionResult::refused)?;
                let control = focused()?;
                let keys = chord.canonical();
                Ok(Plan {
                    proof: Proof::None,
                    risk: risk::chord(&chord, Some(&control), app),
                    question: format!("Press the keys {}?", quoted(&keys)),
                    text: Some(keys.clone()),
                    before: None,
                    key: key("keys", Some(&control), &keys),
                    field: None,
                    op: NativeOp::Chord(chord),
                    target: Some(control),
                })
            }
            _ => Err(ActionResult::refused("This action is not available on this computer.")),
        }
    }

    fn plan_focus(
        &self,
        control: ControlState,
        app: &str,
        key: impl Fn(&'static str, Option<&ControlState>, &str) -> InputKey,
    ) -> Result<Plan, ActionResult> {
        if self.config.mode == ExecutionMode::Background {
            return Err(ActionResult::refused("Background mode does not move your keyboard focus."));
        }
        if control.focused {
            return Err(ActionResult::stale("This field already has the keyboard."));
        }
        if !control.accepts_focus {
            return Err(ActionResult::stale("This field cannot take the keyboard."));
        }
        Ok(Plan {
            op: NativeOp::Focus { control: control.handle.clone() },
            proof: Proof::Focused,
            risk: risk::focus(&control, app),
            question: format!("Use the field {}?", quoted(&control.label)),
            text: None,
            before: None,
            key: key("focus", Some(&control), ""),
            field: None,
            target: Some(control),
        })
    }

    #[allow(clippy::too_many_arguments)]
    fn plan_text(
        &self,
        control: ControlState,
        observed: &Observation,
        op: NativeOp,
        text: String,
        prior: Option<String>,
        expected: String,
        whole: bool,
        key: impl Fn(&'static str, Option<&ControlState>, &str) -> InputKey,
    ) -> Result<Plan, ActionResult> {
        let Some(prior) = prior else {
            return Err(ActionResult::stale("The text already in this field is not readable."));
        };
        if normalize_newlines(&prior) == normalize_newlines(&expected) {
            return Err(ActionResult::stale("The field already has this text."));
        }
        let replaces = match (&op, whole) {
            (NativeOp::Insert { selection: (start, end), .. }, _) => start != end,
            _ => !prior.is_empty(),
        };
        // The person could not judge what is lost without being shown it.
        if replaces && request_secrets::blocks(&prior) {
            return Err(ActionResult::refused("Canopy cannot review private text."));
        }
        let window = &observed.window;
        let field = FieldKey {
            pid: window.pid,
            process_start: window.process_start,
            window: window.window.clone(),
            control: control.handle.clone(),
            label: control.label.clone(),
        };
        let approved = self.approved_fields.contains(&field);
        Ok(Plan {
            op,
            risk: risk::text(&text, &control, &window.app_id, replaces, approved),
            question: format!(
                "{} {}?",
                if replaces { "Replace text in" } else { "Type in" },
                quoted(&control.label)
            ),
            key: key(if whole { "set" } else { "type" }, Some(&control), &text),
            text: Some(text),
            before: (replaces && whole).then_some(prior),
            proof: Proof::Text(normalize_newlines(&expected)),
            field: Some(field),
            target: Some(control),
        })
    }

    /// True only while the window and the control are exactly what was read.
    fn recheck(&mut self, observed: &Observation, plan: &Plan) -> Result<Picture, ActionResult> {
        let changed = || ActionResult::stale(TARGET_CHANGED);
        let window = self.current_window(&observed.window).ok_or_else(changed)?;
        if window != observed.window {
            return Err(changed());
        }
        let mut scan = self.platform.scan(&window).map_err(|_| changed())?;
        scrub(&mut scan);
        if scan.controls.iter().any(|control| control.secure) {
            return Err(ActionResult::refused("Secure control detected. Nothing was sent."));
        }
        if !scan.complete {
            return Err(ActionResult::stale("The window could not be read completely. Nothing was sent."));
        }
        if let Some(target) = &plan.target {
            let same: Vec<_> = scan.controls.iter().filter(|control| control.handle == target.handle).collect();
            if same.len() != 1 || same[0] != target {
                return Err(changed());
            }
            if name_counts(&scan)[&(target.role, target.label.clone())] != 1 {
                return Err(ActionResult::stale("Another control now has the same name. Nothing was sent."));
            }
        }
        if let NativeOp::Click { control, x, y } = &plan.op {
            if self.platform.hit_test(&window, *x, *y).ok().flatten().as_ref() != Some(control) {
                return Err(ActionResult::stale("Something covers this control. Nothing was sent."));
            }
        }
        // Reading takes time. The window can lose the keyboard meanwhile.
        if self.current_window(&observed.window).as_ref() != Some(&observed.window) {
            return Err(changed());
        }
        Ok(picture(window, &scan, plan))
    }

    fn current_window(&mut self, known: &WindowIdentity) -> Option<WindowIdentity> {
        if self.config.mode == ExecutionMode::Drive {
            self.platform.foreground_window().ok()
        } else {
            self.platform.window(known).ok()
        }
    }

    fn send(
        &mut self,
        request: &ActionRequest,
        turn: u64,
        observed: &Observation,
        plan: &Plan,
        asked: bool,
    ) -> ActionResult {
        let before = match self.recheck(observed, plan) {
            Ok(before) => before,
            // An answer covers one moment. Asking again at once would be nagging.
            Err(refusal) if asked => return ActionResult::refused(&refusal.message),
            Err(refusal) => return refusal,
        };
        self.check_monitor();
        if self.clock.wall() >= request.permit.expires_at {
            return ActionResult::refused("The permit expired. Nothing was sent.");
        }
        let Some(commit) = self.authority.commit(turn) else {
            return ActionResult::refused(STOPPED);
        };
        // The old reading is spent. The next command needs a new one.
        self.observation = None;
        self.reopened = None;
        let first = self.sent.insert(plan.key.clone());
        let delivery = self.platform.perform(&observed.window, &plan.op, commit);
        if let Delivery::NotSent(reason) = &delivery {
            if first {
                self.sent.remove(&plan.key);
            }
            self.authority.settle();
            return ActionResult::refused(reason);
        }
        let result = self.read_back(turn, observed, plan, &before, &delivery, asked);
        if result.certainty != DispatchCertainty::PossiblySent {
            self.authority.settle();
            if plan.key.kind == "press" && (result.verified || result.change_observed) {
                self.reopened = Some(plan.key.clone());
            }
            if let (true, true, Some(field)) = (asked, result.verified, &plan.field) {
                self.approved_fields.insert(field.clone());
            }
        }
        result
    }

    /// Look for the effect. Nothing in here can send.
    fn read_back(
        &mut self,
        turn: u64,
        observed: &Observation,
        plan: &Plan,
        before: &Picture,
        delivery: &Delivery,
        asked: bool,
    ) -> ActionResult {
        const STOPPED_AFTER: &str = "Stopped after the input was sent. Check the app before continuing.";
        let deadline = self.clock.elapsed() + self.config.settle;
        let mut changed = false;
        loop {
            if !self.authority.is_current(turn) {
                return ActionResult::uncertain(STOPPED_AFTER);
            }
            if let Some(evidence) = self.proof(observed, plan) {
                if !self.authority.is_current(turn) {
                    return ActionResult::uncertain(STOPPED_AFTER);
                }
                return ActionResult::verified(evidence);
            }
            changed = changed || self.has_changed(observed, plan, before);
            if self.clock.elapsed() >= deadline {
                break;
            }
            self.clock.sleep(self.config.interval);
        }
        if !self.authority.is_current(turn) {
            return ActionResult::uncertain(STOPPED_AFTER);
        }
        // Something else can change at the same moment, so a change does not
        // settle an input the system never confirmed.
        if *delivery != Delivery::Delivered {
            return ActionResult::uncertain("The app did not confirm the input. Check the app before continuing.");
        }
        if matches!(plan.proof, Proof::Text(_) | Proof::Focused) {
            return ActionResult::uncertain("Could not verify the edit. Check the app before continuing.");
        }
        if changed {
            return ActionResult::dispatched("Sent once. The app changed. The result is not verified.", true);
        }
        // Silence after a harmless input is harmless. Silence after something
        // that needed approval is not.
        if asked {
            return ActionResult::uncertain("Sent, but nothing visibly changed. Check the app before continuing.");
        }
        ActionResult::dispatched("Sent once. No visible change.", false)
    }

    fn proof(&mut self, observed: &Observation, plan: &Plan) -> Option<&'static str> {
        let target = plan.target.as_ref()?;
        if plan.proof == Proof::None {
            return None;
        }
        let window = self.current_window(&observed.window)?;
        if !window.same_window(&observed.window) {
            return None;
        }
        let now = self.platform.read_control(&window, &target.handle).ok()?;
        if now.handle != target.handle || now.role != target.role || now.label != target.label || now.secure {
            return None;
        }
        match &plan.proof {
            Proof::Text(expected) => (normalize_newlines(now.value.as_deref()?) == *expected)
                .then_some(match plan.op {
                    NativeOp::Insert { .. } => "Inserted text matched",
                    _ => "Field value matched",
                }),
            Proof::Focused => now.focused.then_some("Focus matched"),
            Proof::Toggled(on) => (now.toggled == Some(*on)).then_some("Control changed to the opposite state"),
            Proof::Selected => (now.selected == Some(true)).then_some("Control is selected"),
            Proof::Expanded(open) => (now.expanded == Some(*open)).then_some("Section opened or closed as asked"),
            Proof::None => None,
        }
    }

    fn has_changed(&mut self, observed: &Observation, plan: &Plan, before: &Picture) -> bool {
        let window = match self.current_window(&observed.window) {
            Some(window) => window,
            // Unreadable is no evidence either way.
            None => return false,
        };
        if !window.same_window(&observed.window) {
            return true;
        }
        match self.platform.scan(&window) {
            Ok(mut scan) if scan.complete => {
                scrub(&mut scan);
                picture(window, &scan, plan) != *before
            }
            _ => false,
        }
    }
}

fn picture(window: WindowIdentity, scan: &WindowScan, plan: &Plan) -> Picture {
    let target = plan.target.as_ref().map(|target| &target.handle);
    Picture {
        window,
        focused: scan.controls.iter().find(|control| control.focused).map(|control| control.handle.clone()),
        structure: scan.controls.iter().map(|control| (control.handle.clone(), control.role)).collect(),
        target: scan.controls.iter().find(|control| Some(&control.handle) == target).cloned(),
    }
}

fn name_counts(scan: &WindowScan) -> HashMap<(Role, String), usize> {
    let mut counts = HashMap::new();
    for control in &scan.controls {
        *counts.entry((control.role, control.label.clone())).or_insert(0) += 1;
    }
    counts
}

/// An adapter must not return secure contents. Do not depend on it.
fn scrub(scan: &mut WindowScan) {
    for control in scan.controls.iter_mut().filter(|control| control.secure) {
        control.value = None;
        control.selection = None;
    }
}

/// Names come from other programs. Show them on one line, bounded, without
/// characters that hide or reorder text.
fn quoted(text: &str) -> String {
    let visible: String = text
        .chars()
        .filter(|c| {
            !matches!(c, '\u{00AD}' | '\u{200B}' | '\u{200E}' | '\u{200F}' | '\u{202A}'..='\u{202E}'
                | '\u{2060}'..='\u{206F}' | '\u{FEFF}')
        })
        .map(|c| if c.is_control() || matches!(c, '\u{2028}' | '\u{2029}') { ' ' } else { c })
        .collect();
    let line = visible.split_whitespace().collect::<Vec<_>>().join(" ");
    if line.is_empty() {
        return "(no name)".into();
    }
    if line.chars().count() > 160 {
        return format!("“{}…”", line.chars().take(160).collect::<String>());
    }
    format!("“{line}”")
}
