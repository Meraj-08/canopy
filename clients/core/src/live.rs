//! Authenticated loopback session for the Windows and Linux clients.
//!
//! The first slice speaks the same owner proof as the Mac app: connect, send one
//! text request, show written replies and status, and let Stop win over anything
//! that arrives later. Desktop actions stay refused until this client can check
//! both the target and the result.

use crate::ws_client::{LoopbackWsClient, WsMessage};
use canopy_protocol::crypto::{constant_time_eq, hex_encode, hmac_sha256};
use canopy_protocol::json::JsonValue;
use canopy_protocol::ExecutionMode;
use std::io;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

pub const ACTION_UNAVAILABLE: &str =
    "This action is not available. Canopy cannot check the target and the result.";
pub const WAYLAND_INPUT_GAP: &str = "Wayland keyboard and mouse control is not available. Canopy can connect and reply in writing.";
pub const UNKNOWN_MESSAGE: &str =
    "Canopy does not recognize that message, so nothing was changed.";
pub const SECRET_REFUSAL: &str =
    "Canopy will not send that. It looks like a password, code or card number. Type it into the app yourself.";
pub const PASSWORD_FIELD: &str = "Canopy will not read or change a password field.";
pub const LATE_AFTER_STOP: &str = "Stopped. A late reply was ignored and nothing was changed.";
pub const NO_CONSENT: &str = "Canopy will not share or control anything without consent.";

const KNOWN_TYPES: &[&str] = &[
    "session.created",
    "assistant.text",
    "status",
    "task.status",
    "task.updated",
    "error",
    "action.execute",
    "confirm.request",
    "ax.query",
    "overlay.draw",
    "draw",
    "overlay.clear",
    "draw.clear",
    "budget.update",
];

/// A planner reply may take as long as the brain's provider transport.
pub const REQUEST_DEADLINE: Duration = Duration::from_secs(45);

#[derive(Debug, Clone)]
pub struct LiveConfig {
    pub url: String,
    pub token: String,
    pub platform: String,
    pub client_name: String,
    pub mode: ExecutionMode,
    /// The person agreed that Canopy may control this computer.
    pub control_consent: bool,
    /// The person agreed that Canopy may share the screen with the local brain.
    pub screen_consent: bool,
    pub wayland: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LiveKind {
    Written,
    Status,
    Refused,
    Stopped,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LiveNotice {
    pub kind: LiveKind,
    pub text: String,
    /// The text request is finished. Later messages are not required.
    pub finishes_request: bool,
    /// A final task state is often followed at once by `budget.update`.
    pub awaits_budget: bool,
}

pub struct LiveSession {
    socket: LoopbackWsClient,
    session_id: String,
    stopped: bool,
    actions_performed: u32,
    config: LiveConfig,
}

impl LiveSession {
    pub fn connect(config: LiveConfig) -> Result<Self, String> {
        Self::connect_with(config, || crate::live::stop_flag().load(std::sync::atomic::Ordering::SeqCst))
    }

    /// `cancel` is the same flag Ctrl-C and Stop set. Connect and the upgrade share one deadline.
    pub fn connect_with(config: LiveConfig, cancel: impl Fn() -> bool) -> Result<Self, String> {
        if config.token.len() < 32 {
            return Err("Canopy needs a local brain token before it can connect. Nothing was shared.".into());
        }
        if config.mode == ExecutionMode::Drive && !config.control_consent {
            return Err("Canopy will not control this computer without consent. Nothing was shared.".into());
        }
        if matches!(config.mode, ExecutionMode::Background | ExecutionMode::Drive) {
            return Err(format!("{ACTION_UNAVAILABLE} Nothing was shared."));
        }
        let deadline = std::time::Instant::now() + crate::ws_client::HANDSHAKE_DEADLINE;
        let mut socket = LoopbackWsClient::connect_until(&config.url, deadline, &cancel)
            .map_err(|err| connection_error(&err))?;
        let nonce = fresh_nonce();
        let proof = owner_proof(&config.token, &nonce);
        let create = envelope(
            "session.create",
            None,
            JsonValue::obj(vec![
                ("client", JsonValue::String(config.client_name.clone())),
                ("mode", JsonValue::String(config.mode.wire_name().into())),
                (
                    "modes",
                    JsonValue::Array(vec![
                        JsonValue::String("dry-run".into()),
                        JsonValue::String("guide".into()),
                        JsonValue::String("background".into()),
                        JsonValue::String("drive".into()),
                    ]),
                ),
                ("drive_consent", JsonValue::Bool(config.control_consent)),
                ("confirmations", JsonValue::Bool(true)),
                ("mic_authorized", JsonValue::Bool(false)),
                ("screen_authorized", JsonValue::Bool(false)),
                ("platform", JsonValue::String(config.platform.clone())),
                (
                    "capabilities",
                    JsonValue::Array(vec![
                        JsonValue::String("privacy.shield".into()),
                        JsonValue::String("budget.guard".into()),
                    ]),
                ),
                ("owner_nonce", JsonValue::String(nonce.clone())),
                ("owner_proof", JsonValue::String(proof)),
                ("revoked_tasks", JsonValue::Array(vec![])),
            ]),
        );
        socket
            .send_text(&create)
            .map_err(|err| connection_error(&err))?;
        let reply = next_text_until(&mut socket, deadline, &cancel)?;
        let value = JsonValue::parse(&reply).map_err(|_| "The brain sent a message Canopy cannot read. Nothing was shared.".to_string())?;
        let kind = value.get("type").and_then(|v| v.as_str()).unwrap_or("");
        if kind == "error" {
            let code = value
                .get("data")
                .and_then(|d| d.get("code"))
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let _ = socket.close();
            if code == "unauthorized" {
                return Err("The brain refused this connection. Check the token. Nothing was shared.".into());
            }
            return Err("The brain refused this connection. Nothing was shared.".into());
        }
        if kind != "session.created" {
            let _ = socket.close();
            return Err(UNKNOWN_MESSAGE.to_string());
        }
        let data = value.get("data").ok_or("Brain authentication failed")?;
        let session_id = data
            .get("session_id")
            .and_then(|v| v.as_str())
            .filter(|id| !id.is_empty() && *id != "unknown")
            .ok_or("Brain authentication failed")?
            .to_string();
        let server_proof = data
            .get("server_proof")
            .and_then(|v| v.as_str())
            .ok_or("Brain authentication failed")?;
        let expected = server_proof_hex(&config.token, &nonce, &session_id);
        if !constant_time_eq(expected.as_bytes(), server_proof.to_ascii_lowercase().as_bytes()) {
            let _ = socket.close();
            return Err("Brain authentication failed. Nothing was shared.".into());
        }
        Ok(Self {
            socket,
            session_id,
            stopped: false,
            actions_performed: 0,
            config,
        })
    }

    pub fn session_id(&self) -> &str {
        &self.session_id
    }

    pub fn is_stopped(&self) -> bool {
        self.stopped
    }

    pub fn actions_performed(&self) -> u32 {
        self.actions_performed
    }

    pub fn status_line(&self) -> String {
        let mut line = format!(
            "Connected. Replies are written. Stop ends the task. Mode is {}.",
            self.config.mode.wire_name()
        );
        if self.config.wayland {
            line.push(' ');
            line.push_str(WAYLAND_INPUT_GAP);
        }
        if !self.config.screen_consent {
            line.push_str(" The screen is not shared.");
        } else {
            line.push_str(" Screen sharing is not available until Canopy can check what would be sent.");
        }
        line
    }

    /// Send the person's words. A secret is refused locally and is not written to the socket.
    pub fn request_text(&mut self, text: &str) -> Result<Option<LiveNotice>, String> {
        if self.stopped {
            return Ok(Some(notice(LiveKind::Stopped, LATE_AFTER_STOP)));
        }
        let trimmed = text.trim();
        if trimmed.is_empty() {
            return Err("Type a request first. Nothing was sent.".into());
        }
        if crate::request_secrets::blocks(trimmed) {
            return Ok(Some(notice(LiveKind::Refused, SECRET_REFUSAL)));
        }
        let body = envelope(
            "input.text.append",
            Some(self.session_id.clone()),
            JsonValue::obj(vec![("text", JsonValue::String(trimmed.to_string()))]),
        );
        self.socket
            .send_text(&body)
            .map_err(|err| connection_error(&err))?;
        Ok(None)
    }

    /// Stop locally before telling the brain, so a reply already in flight cannot act.
    pub fn stop(&mut self) -> Result<LiveNotice, String> {
        self.stopped = true;
        let body = envelope(
            "live.stop",
            Some(self.session_id.clone()),
            JsonValue::obj(vec![]),
        );
        match self.socket.send_text(&body) {
            Ok(()) => Ok(notice(LiveKind::Stopped, "Stopped. Nothing further will be changed.")),
            Err(err) if dropped(&err) => Ok(notice(
                LiveKind::Stopped,
                "Stopped. The connection to the brain dropped and nothing further will be changed.",
            )),
            Err(err) => Err(connection_error(&err)),
        }
    }

    /// Read one brain message. `Ok(None)` means the read timed out with the socket still open.
    pub fn poll(&mut self) -> Result<Option<LiveNotice>, String> {
        let text = match self.socket.recv() {
            Ok(WsMessage::Text(text)) => text,
            Ok(WsMessage::Ping(payload)) => {
                self.socket
                    .send_pong(&payload)
                    .map_err(|err| connection_error(&err))?;
                return Ok(None);
            }
            Ok(WsMessage::Pong(_)) => return Ok(None),
            Ok(WsMessage::Binary(_)) => {
                return Ok(Some(notice(
                    LiveKind::Refused,
                    "Canopy will not accept a screen or audio packet. Nothing was changed.",
                )));
            }
            Ok(WsMessage::Close) => {
                self.stopped = true;
                return Err("The connection to the brain dropped.".into());
            }
            Err(err) if timed_out(&err) => return Ok(None),
            Err(err) => {
                self.stopped = true;
                return Err(connection_error(&err));
            }
        };
        let value = match JsonValue::parse(&text) {
            Ok(value) => value,
            Err(_) => return Ok(Some(notice(LiveKind::Refused, UNKNOWN_MESSAGE))),
        };
        let kind = value.get("type").and_then(|v| v.as_str()).unwrap_or("");
        if value.get("session").and_then(|v| v.as_str()).is_some_and(|id| id != self.session_id) {
            return Ok(Some(notice(LiveKind::Refused, "Canopy ignored a message for a different session. Nothing was changed.")));
        }
        self.handle_type(kind, &value)
    }

    pub fn set_read_timeout(&mut self, timeout: Duration) -> Result<(), String> {
        self.socket
            .set_read_timeout(Some(timeout))
            .map_err(|err| connection_error(&err))
    }

    pub fn disconnect(&mut self) {
        self.stopped = true;
        let _ = self.socket.close();
    }

    fn handle_type(&mut self, kind: &str, value: &JsonValue) -> Result<Option<LiveNotice>, String> {
        let data = value.get("data");
        if self.stopped && kind != "error" {
            return Ok(Some(notice(LiveKind::Stopped, LATE_AFTER_STOP)));
        }
        if looks_like_password_field(data) {
            return Ok(Some(notice(LiveKind::Refused, PASSWORD_FIELD)));
        }
        match kind {
            "assistant.text" => Ok(Some(LiveNotice {
                kind: LiveKind::Written,
                text: text_field(data).unwrap_or_else(|| "Canopy replied, with no words to show.".into()),
                // Words can arrive before the task is finished.
                finishes_request: false,
                awaits_budget: false,
            })),
            "status" | "task.status" => Ok(Some(notice(
                LiveKind::Status,
                text_field(data).unwrap_or_else(|| "Status updated.".into()),
            ))),
            "task.updated" => {
                let final_state = task_status_is_final(data);
                Ok(Some(LiveNotice {
                    kind: LiveKind::Status,
                    text: task_summary(data),
                    finishes_request: final_state,
                    awaits_budget: final_state,
                }))
            }
            // Spend can be reported before a paid call and again after the task.
            // It never ends the wait by itself.
            "budget.update" => Ok(Some(LiveNotice {
                kind: LiveKind::Status,
                text: budget_line(data),
                finishes_request: false,
                awaits_budget: false,
            })),
            "error" => {
                let message = data
                    .and_then(|d| d.get("message"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("The brain reported an error.");
                Ok(Some(notice(LiveKind::Refused, message.to_string())))
            }
            "confirm.request" => Ok(Some(LiveNotice {
                kind: LiveKind::Status,
                text: "The brain is waiting for an answer. This client cannot confirm it yet.".into(),
                // Same as waiting_confirm: the task is still open.
                finishes_request: false,
                awaits_budget: false,
            })),
            "action.execute" | "ax.query" | "overlay.draw" | "draw"
            | "overlay.clear" | "draw.clear" => {
                let text = if !self.config.control_consent && !self.config.screen_consent {
                    format!("{NO_CONSENT} {ACTION_UNAVAILABLE}")
                } else {
                    ACTION_UNAVAILABLE.to_string()
                };
                // The brain may still finish the task after an action this client will not run.
                Ok(Some(LiveNotice {
                    kind: LiveKind::Refused,
                    text,
                    finishes_request: false,
                    awaits_budget: false,
                }))
            }
            other if KNOWN_TYPES.contains(&other) => Ok(None),
            _ => Ok(Some(notice(LiveKind::Refused, UNKNOWN_MESSAGE))),
        }
    }
}

fn notice(kind: LiveKind, text: impl Into<String>) -> LiveNotice {
    let finishes_request = matches!(kind, LiveKind::Refused | LiveKind::Stopped);
    LiveNotice {
        kind,
        text: text.into(),
        finishes_request,
        awaits_budget: false,
    }
}

fn budget_line(data: Option<&JsonValue>) -> String {
    match data.and_then(|item| item.get("spent_usd")).and_then(|value| value.as_f64()) {
        Some(spent) => format!("Spent ${spent:.4}."),
        None => "Budget updated.".into(),
    }
}

/// Statuses that end a task in server.py. Paused and needs-answer states stay open.
fn task_status_is_final(data: Option<&JsonValue>) -> bool {
    let Some(status) = data
        .and_then(|item| item.get("task"))
        .and_then(|task| task.get("status"))
        .and_then(|value| value.as_str())
    else {
        return false;
    };
    !matches!(
        status,
        "running"
            | "waiting_confirm"
            | "waiting_user"
            | "paused"
            | "needs-answer"
            | "needs_answer"
            | "adaptive"
    )
}

fn text_field(data: Option<&JsonValue>) -> Option<String> {
    let data = data?;
    data.get("text")
        .and_then(|v| v.as_str())
        .or_else(|| data.get("message").and_then(|v| v.as_str()))
        .map(|s| s.to_string())
}

fn task_summary(data: Option<&JsonValue>) -> String {
    let Some(data) = data else {
        return "Status updated.".into();
    };
    if let Some(task) = data.get("task") {
        if let Some(summary) = task.get("summary").and_then(|v| v.as_str()) {
            if let Some(status) = task.get("status").and_then(|v| v.as_str()) {
                return format!("{status}: {summary}");
            }
            return summary.to_string();
        }
    }
    text_field(Some(data)).unwrap_or_else(|| "Status updated.".into())
}

fn looks_like_password_field(data: Option<&JsonValue>) -> bool {
    let Some(data) = data else {
        return false;
    };
    if data.get("secure").and_then(|v| v.as_bool()) == Some(true) {
        return true;
    }
    let role = data
        .get("role")
        .and_then(|v| v.as_str())
        .or_else(|| data.get("target").and_then(|t| t.get("role")).and_then(|v| v.as_str()))
        .unwrap_or("");
    let secure_target = data
        .get("target")
        .and_then(|t| t.get("secure"))
        .and_then(|v| v.as_bool())
        == Some(true);
    secure_target
        || matches!(
            role.to_ascii_lowercase().as_str(),
            "password" | "secure" | "securetextfield"
        )
}

/// Refuse a password, code or card number before it is written to the socket.
pub fn looks_like_secret(text: &str) -> bool {
    crate::request_secrets::blocks(text)
}

pub fn owner_proof(token: &str, nonce: &str) -> String {
    let mut message = b"canopy owner app\n".to_vec();
    message.extend_from_slice(nonce.as_bytes());
    hex_encode(&hmac_sha256(token.as_bytes(), &message))
}

pub fn server_proof_hex(token: &str, nonce: &str, session_id: &str) -> String {
    let message = format!("canopy brain\n{nonce}\n{session_id}");
    hex_encode(&hmac_sha256(token.as_bytes(), message.as_bytes()))
}

fn fresh_nonce() -> String {
    let millis = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0);
    let mixed = millis as u64 ^ (std::process::id() as u64).wrapping_mul(0x9E37_79B9);
    format!("{millis:032x}{mixed:032x}")
}

fn envelope(kind: &str, session: Option<String>, data: JsonValue) -> String {
    let session_json = match session {
        Some(id) => JsonValue::String(id),
        None => JsonValue::Null,
    };
    JsonValue::obj(vec![
        ("data", data),
        ("id", JsonValue::String(format!("c{:016x}", fresh_stamp()))),
        ("session", session_json),
        ("ts", JsonValue::Number(0.0)),
        ("type", JsonValue::String(kind.into())),
    ])
    .to_json_string()
}

fn fresh_stamp() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos() as u64)
        .unwrap_or(1)
}

fn next_text_until(
    socket: &mut LoopbackWsClient,
    deadline: std::time::Instant,
    cancel: &impl Fn() -> bool,
) -> Result<String, String> {
    loop {
        if cancel() {
            return Err("Stopped. Nothing was shared.".into());
        }
        let left = deadline.saturating_duration_since(std::time::Instant::now());
        if left.is_zero() {
            return Err("The brain did not answer. Nothing was shared.".into());
        }
        socket
            .set_read_timeout(Some(left.min(Duration::from_millis(200))))
            .map_err(|err| connection_error(&err))?;
        match socket.recv() {
            Ok(WsMessage::Text(text)) => return Ok(text),
            Ok(WsMessage::Ping(payload)) => {
                socket.send_pong(&payload).map_err(|err| connection_error(&err))?;
            }
            Ok(WsMessage::Close) | Ok(WsMessage::Binary(_)) | Ok(WsMessage::Pong(_)) => {
                return Err("The connection to the brain dropped. Nothing was shared.".into());
            }
            Err(err) if timed_out(&err) => continue,
            Err(err) => return Err(connection_error(&err)),
        }
    }
}

fn connection_error(err: &io::Error) -> String {
    if err.kind() == io::ErrorKind::Interrupted {
        return "Stopped. Nothing was shared.".into();
    }
    if dropped(err) {
        "The connection to the brain dropped. Nothing was shared.".into()
    } else if timed_out(err) {
        "The brain did not answer. Nothing was shared.".into()
    } else {
        format!("Canopy could not connect to the local brain. {}", plain_io(err))
    }
}

fn dropped(err: &io::Error) -> bool {
    matches!(
        err.kind(),
        io::ErrorKind::UnexpectedEof
            | io::ErrorKind::ConnectionReset
            | io::ErrorKind::ConnectionAborted
            | io::ErrorKind::BrokenPipe
            | io::ErrorKind::NotConnected
    )
}

fn timed_out(err: &io::Error) -> bool {
    matches!(err.kind(), io::ErrorKind::TimedOut | io::ErrorKind::WouldBlock)
}

#[derive(Debug, Clone)]
pub struct TextRun {
    pub url: String,
    pub token: String,
    pub platform: String,
    pub client_name: String,
    pub mode: ExecutionMode,
    pub control_consent: bool,
    pub screen_consent: bool,
    pub wayland: bool,
    pub text: Option<String>,
    pub stop: bool,
}

/// Connect, optionally send one request, print what came back, then close the socket.
pub fn run_text_session(run: TextRun) -> Result<Vec<String>, String> {
    install_stop_signals();
    run_text_session_with(run, REQUEST_DEADLINE, stdin_requests_stop)
}

/// Same as [`run_text_session`], with a deadline and a Stop check for the open socket.
pub fn run_text_session_with(
    run: TextRun,
    deadline: Duration,
    mut stop_input: impl FnMut() -> bool,
) -> Result<Vec<String>, String> {
    let mut session = LiveSession::connect(LiveConfig {
        url: run.url,
        token: run.token,
        platform: run.platform,
        client_name: run.client_name,
        mode: run.mode,
        control_consent: run.control_consent,
        screen_consent: run.screen_consent,
        wayland: run.wayland,
    })?;
    let mut lines = vec![session.status_line()];
    if let Some(text) = run.text {
        if let Some(notice) = session.request_text(&text)? {
            lines.push(notice.text);
        } else if run.stop || stop_input() {
            lines.push(session.stop()?.text);
            drain(&mut session, &mut lines, 4);
        } else {
            session.set_read_timeout(Duration::from_millis(200))?;
            let started = std::time::Instant::now();
            let mut trailing_budget = false;
            loop {
                if stop_input() {
                    lines.push(session.stop()?.text);
                    drain(&mut session, &mut lines, 4);
                    break;
                }
                if !trailing_budget && started.elapsed() >= deadline {
                    session.disconnect();
                    return Err("The brain did not answer in time. The request was stopped.".into());
                }
                match session.poll() {
                    Ok(Some(notice)) => {
                        // Stop can arrive while poll is blocked. Do not record that reply.
                        if stop_input() {
                            lines.push(session.stop()?.text);
                            lines.push(LATE_AFTER_STOP.into());
                            drain(&mut session, &mut lines, 4);
                            break;
                        }
                        let done = notice.finishes_request;
                        let await_budget = notice.awaits_budget;
                        lines.push(notice.text);
                        if await_budget {
                            // The server sends budget.update immediately after a final state.
                            trailing_budget = true;
                            continue;
                        }
                        if done || trailing_budget {
                            break;
                        }
                    }
                    Ok(None) => {
                        if trailing_budget {
                            break;
                        }
                    }
                    Err(err) => {
                        session.disconnect();
                        return Err(err);
                    }
                }
            }
        }
    } else if run.stop {
        lines.push(session.stop()?.text);
    }
    session.disconnect();
    lines.push("Disconnected.".into());
    Ok(lines)
}

fn drain(session: &mut LiveSession, lines: &mut Vec<String>, limit: usize) {
    for _ in 0..limit {
        match session.poll() {
            Ok(Some(notice)) => lines.push(notice.text),
            Ok(None) => break,
            Err(err) => {
                lines.push(err);
                break;
            }
        }
    }
}

fn stop_flag() -> &'static std::sync::atomic::AtomicBool {
    use std::sync::atomic::AtomicBool;
    static STOP: AtomicBool = AtomicBool::new(false);
    &STOP
}

fn stdin_requests_stop() -> bool {
    use std::io::BufRead;
    use std::sync::atomic::Ordering;
    use std::sync::Once;
    static STARTED: Once = Once::new();
    STARTED.call_once(|| {
        std::thread::spawn(|| {
            let stdin = io::stdin();
            for line in stdin.lock().lines() {
                let Ok(line) = line else { break };
                let typed = line.trim();
                // Enter, or the word stop, asks this session to stop. The wait loop
                // sends live.stop on the open socket and then closes it.
                if typed.is_empty() || typed.eq_ignore_ascii_case("stop") {
                    stop_flag().store(true, Ordering::SeqCst);
                }
            }
        });
    });
    stop_flag().load(Ordering::SeqCst)
}

fn install_stop_signals() {
    use std::sync::Once;
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        // Ctrl-C sets the same flag the wait loop already checks. It must not
        // kill the process before live.stop is written on the open socket.
        install_ctrl_c_handler();
    });
}

#[cfg(unix)]
fn install_ctrl_c_handler() {
    unsafe extern "C" fn on_sigint(_: i32) {
        stop_flag().store(true, std::sync::atomic::Ordering::SeqCst);
    }
    unsafe {
        signal(2, on_sigint as *const ());
    }
}

#[cfg(unix)]
unsafe extern "C" {
    fn signal(sig: i32, handler: *const ()) -> *const ();
}

#[cfg(windows)]
fn install_ctrl_c_handler() {
    unsafe extern "system" fn on_ctrl(kind: u32) -> i32 {
        // CTRL_C_EVENT is 0. CTRL_BREAK_EVENT is 1.
        if kind == 0 || kind == 1 {
            stop_flag().store(true, std::sync::atomic::Ordering::SeqCst);
            1
        } else {
            0
        }
    }
    unsafe {
        SetConsoleCtrlHandler(Some(on_ctrl), 1);
    }
}

#[cfg(windows)]
#[link(name = "kernel32")]
unsafe extern "system" {
    fn SetConsoleCtrlHandler(handler: Option<unsafe extern "system" fn(u32) -> i32>, add: i32) -> i32;
}

fn plain_io(err: &io::Error) -> String {
    match err.kind() {
        io::ErrorKind::ConnectionRefused => "Nothing is listening on that address.".into(),
        io::ErrorKind::InvalidInput => err.to_string(),
        _ => "The connection failed.".into(),
    }
}
