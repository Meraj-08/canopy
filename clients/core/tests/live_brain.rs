//! Local mock brain. No system packages and no Python process.

use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::thread;
use std::time::Duration;

use canopy_client_core::live::{
    owner_proof, run_text_session_with, server_proof_hex, LiveConfig, LiveKind, LiveSession,
    TextRun, ACTION_UNAVAILABLE, LATE_AFTER_STOP, SECRET_REFUSAL, UNKNOWN_MESSAGE, WAYLAND_INPUT_GAP,
};
use canopy_client_core::ws_client::{encode_client_frame, expected_accept_key, read_frame, WsMessage};
use canopy_protocol::ExecutionMode;

const TOKEN: &str = "0123456789abcdef0123456789abcdef";

fn serve<F>(handler: F) -> String
where
    F: FnOnce(TcpStream) + Send + 'static,
{
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    thread::spawn(move || {
        let (stream, _) = listener.accept().unwrap();
        handler(stream);
    });
    format!("ws://127.0.0.1:{port}/ws")
}

fn handshake(stream: &mut TcpStream) {
    let mut buf = Vec::new();
    let mut byte = [0u8; 1];
    while !buf.ends_with(b"\r\n\r\n") && buf.len() < 4096 {
        stream.read_exact(&mut byte).unwrap();
        buf.push(byte[0]);
    }
    let header = String::from_utf8_lossy(&buf);
    let key = header
        .lines()
        .find_map(|line| line.strip_prefix("Sec-WebSocket-Key: "))
        .unwrap()
        .trim();
    let accept = expected_accept_key(key);
    let response = format!(
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {accept}\r\n\r\n"
    );
    stream.write_all(response.as_bytes()).unwrap();
}

fn send_text(stream: &mut TcpStream, text: &str) {
    let frame = encode_client_frame(0x1, text.as_bytes(), [0, 0, 0, 0]);
    // encode_client_frame always sets the mask bit. Servers send unmasked frames.
    let mut raw = frame;
    raw[1] &= 0x7F;
    let len = text.len();
    let header_len = if len <= 125 { 2 } else { 4 };
    raw.truncate(header_len);
    raw.extend_from_slice(text.as_bytes());
    stream.write_all(&raw).unwrap();
}

fn recv_text(stream: &mut TcpStream) -> String {
    stream.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
    match read_frame(stream).unwrap() {
        WsMessage::Text(text) => text,
        other => panic!("expected text, got {other:?}"),
    }
}

fn config(url: String) -> LiveConfig {
    LiveConfig {
        url,
        token: TOKEN.into(),
        platform: "linux".into(),
        client_name: "canopy-linux/2.0".into(),
        mode: ExecutionMode::DryRun,
        control_consent: false,
        screen_consent: false,
        wayland: true,
    }
}

fn accept_session(stream: &mut TcpStream, token: &str) -> String {
    handshake(stream);
    let hello = recv_text(stream);
    assert!(hello.contains("session.create"));
    assert!(!hello.contains(token), "the token must stay off the wire");
    let nonce = hello
        .split("\"owner_nonce\":\"")
        .nth(1)
        .unwrap()
        .split('"')
        .next()
        .unwrap();
    let proof = hello
        .split("\"owner_proof\":\"")
        .nth(1)
        .unwrap()
        .split('"')
        .next()
        .unwrap();
    assert_eq!(proof, owner_proof(token, nonce));
    let session_id = "sess-local-1";
    let server_proof = server_proof_hex(token, nonce, session_id);
    send_text(
        stream,
        &format!(
            r#"{{"type":"session.created","id":"s1","session":"{session_id}","ts":1,"data":{{"session_id":"{session_id}","mode":"dry-run","server_proof":"{server_proof}","capabilities":["privacy.shield"]}}}}"#
        ),
    );
    nonce.to_string()
}

#[test]
fn text_request_returns_written_reply_status_and_disconnects() {
    let url = serve(|mut stream| {
        accept_session(&mut stream, TOKEN);
        let request = recv_text(&mut stream);
        assert!(request.contains("input.text.append"));
        assert!(request.contains("say hello"));
        send_text(
            &mut stream,
            r#"{"type":"status","id":"st","session":"sess-local-1","ts":2,"data":{"message":"Working on the request."}}"#,
        );
        send_text(
            &mut stream,
            r#"{"type":"assistant.text","id":"a1","session":"sess-local-1","ts":3,"data":{"text":"Hello. I can reply in writing."}}"#,
        );
        let close = read_frame(&mut stream).unwrap();
        assert!(matches!(close, WsMessage::Close), "{close:?}");
    });
    let mut session = LiveSession::connect(config(url)).unwrap();
    assert!(session.status_line().contains(WAYLAND_INPUT_GAP));
    assert!(session.request_text("say hello").unwrap().is_none());
    let status = session.poll().unwrap().unwrap();
    assert_eq!(status.kind, LiveKind::Status);
    assert!(status.text.contains("Working"));
    let reply = session.poll().unwrap().unwrap();
    assert_eq!(reply.kind, LiveKind::Written);
    assert_eq!(reply.text, "Hello. I can reply in writing.");
    session.disconnect();
}

#[test]
fn wrong_token_is_refused_before_any_request() {
    let url = serve(|mut stream| {
        handshake(&mut stream);
        let hello = recv_text(&mut stream);
        let nonce = hello
            .split("\"owner_nonce\":\"")
            .nth(1)
            .unwrap()
            .split('"')
            .next()
            .unwrap();
        let proof = hello
            .split("\"owner_proof\":\"")
            .nth(1)
            .unwrap()
            .split('"')
            .next()
            .unwrap();
        assert_ne!(proof, owner_proof(TOKEN, nonce));
        send_text(
            &mut stream,
            r#"{"type":"error","id":"e","session":null,"ts":1,"data":{"code":"unauthorized","message":"Invalid or reused owner proof"}}"#,
        );
    });
    let mut cfg = config(url);
    cfg.token = "abcdef0123456789abcdef0123456789".into();
    let err = match LiveSession::connect(cfg) {
        Err(err) => err,
        Ok(_) => panic!("wrong token was accepted"),
    };
    assert!(err.contains("refused"), "{err}");
    assert!(err.contains("Nothing was shared"), "{err}");
}

#[test]
fn dropped_connection_is_reported() {
    let url = serve(|mut stream| {
        handshake(&mut stream);
        let _ = recv_text(&mut stream);
        drop(stream);
    });
    let err = match LiveSession::connect(config(url)) {
        Err(err) => err,
        Ok(_) => panic!("dropped connection was accepted"),
    };
    assert!(err.contains("dropped"), "{err}");
}

#[test]
fn late_reply_after_stop_does_not_act() {
    let url = serve(|mut stream| {
        accept_session(&mut stream, TOKEN);
        let request = recv_text(&mut stream);
        assert!(request.contains("input.text.append"));
        let stop = recv_text(&mut stream);
        assert!(stop.contains("live.stop"));
        send_text(
            &mut stream,
            r#"{"type":"action.execute","id":"late","session":"sess-local-1","ts":4,"data":{"action":"click","target":"Save"}}"#,
        );
        send_text(
            &mut stream,
            r#"{"type":"assistant.text","id":"late2","session":"sess-local-1","ts":5,"data":{"text":"I changed the document."}}"#,
        );
    });
    let mut session = LiveSession::connect(config(url)).unwrap();
    assert!(session.request_text("rename the note").unwrap().is_none());
    let stopped = session.stop().unwrap();
    assert_eq!(stopped.kind, LiveKind::Stopped);
    let late_action = session.poll().unwrap().unwrap();
    assert_eq!(late_action.text, LATE_AFTER_STOP);
    let late_text = session.poll().unwrap().unwrap();
    assert_eq!(late_text.text, LATE_AFTER_STOP);
    assert_eq!(session.actions_performed(), 0);
    session.disconnect();
}

#[test]
fn unknown_message_is_refused() {
    let url = serve(|mut stream| {
        accept_session(&mut stream, TOKEN);
        send_text(
            &mut stream,
            r#"{"type":"widget.spin","id":"u","session":"sess-local-1","ts":2,"data":{"spin":true}}"#,
        );
    });
    let mut session = LiveSession::connect(config(url)).unwrap();
    let notice = session.poll().unwrap().unwrap();
    assert_eq!(notice.kind, LiveKind::Refused);
    assert_eq!(notice.text, UNKNOWN_MESSAGE);
    assert_eq!(session.actions_performed(), 0);
    session.disconnect();
}

#[test]
fn secret_text_and_unverifiable_action_stay_local() {
    let url = serve(|mut stream| {
        accept_session(&mut stream, TOKEN);
        send_text(
            &mut stream,
            r#"{"type":"action.execute","id":"p","session":"sess-local-1","ts":2,"data":{"role":"password","action":"type"}}"#,
        );
        let next = read_frame(&mut stream).unwrap();
        assert!(matches!(next, WsMessage::Close), "{next:?}");
    });
    let mut session = LiveSession::connect(config(url)).unwrap();
    let refused = session.request_text("my password is hunter2").unwrap().unwrap();
    assert_eq!(refused.text, SECRET_REFUSAL);
    let field = session.poll().unwrap().unwrap();
    assert!(field.text.contains("password field"), "{}", field.text);
    assert!(!field.text.contains(ACTION_UNAVAILABLE) || field.text.contains("password"));
    assert_eq!(session.actions_performed(), 0);
    session.disconnect();
}

fn text_run(url: String, text: &str) -> TextRun {
    TextRun {
        url,
        token: TOKEN.into(),
        platform: "linux".into(),
        client_name: "canopy-linux/2.0".into(),
        mode: ExecutionMode::DryRun,
        control_consent: false,
        screen_consent: false,
        wayland: false,
        text: Some(text.into()),
        stop: false,
    }
}

#[test]
fn verification_code_is_not_sent() {
    let url = serve(|mut stream| {
        accept_session(&mut stream, TOKEN);
        let next = read_frame(&mut stream).unwrap();
        match next {
            WsMessage::Text(text) => panic!("verification code crossed the socket: {text}"),
            WsMessage::Close => {}
            other => panic!("expected close, got {other:?}"),
        }
    });
    let mut session = LiveSession::connect(config(url)).unwrap();
    let refused = session
        .request_text("use verification code 482193")
        .unwrap()
        .unwrap();
    assert_eq!(refused.text, SECRET_REFUSAL);
    session.disconnect();
}

#[test]
fn budget_update_finishes_a_normal_reply() {
    let url = serve(|mut stream| {
        accept_session(&mut stream, TOKEN);
        let request = recv_text(&mut stream);
        assert!(request.contains("rename the note"));
        send_text(
            &mut stream,
            r#"{"type":"task.updated","id":"t","session":"sess-local-1","ts":2,"data":{"task":{"status":"completed","summary":"Nothing needed changing."}}}"#,
        );
        send_text(
            &mut stream,
            r#"{"type":"budget.update","id":"b","session":"sess-local-1","ts":3,"data":{"spent_usd":0,"calls":1}}"#,
        );
        let close = read_frame(&mut stream).unwrap();
        assert!(matches!(close, WsMessage::Close), "{close:?}");
    });
    let lines =
        run_text_session_with(text_run(url, "rename the note"), Duration::from_secs(2), || false).unwrap();
    let joined = lines.join("\n");
    assert!(joined.contains("Nothing needed changing."), "{joined}");
    assert!(joined.contains("The request is finished."), "{joined}");
    assert!(!joined.contains(UNKNOWN_MESSAGE), "{joined}");
}

#[test]
fn stop_typed_while_waiting_uses_the_open_socket() {
    let url = serve(|mut stream| {
        accept_session(&mut stream, TOKEN);
        let request = recv_text(&mut stream);
        assert!(request.contains("rename the note"));
        let stop = recv_text(&mut stream);
        assert!(stop.contains("live.stop"), "{stop}");
        send_text(
            &mut stream,
            r#"{"type":"action.execute","id":"late","session":"sess-local-1","ts":4,"data":{"action":"click","target":"Save"}}"#,
        );
    });
    let mut asked = false;
    let lines = run_text_session_with(text_run(url, "rename the note"), Duration::from_secs(2), || {
        let ready = asked;
        asked = true;
        ready
    })
    .unwrap();
    let joined = lines.join("\n");
    assert!(joined.contains("Stopped."), "{joined}");
    assert!(joined.contains(LATE_AFTER_STOP), "{joined}");
}

#[test]
fn a_slow_planner_is_a_failure_not_a_quiet_disconnect() {
    let url = serve(|mut stream| {
        accept_session(&mut stream, TOKEN);
        let _ = recv_text(&mut stream);
        thread::sleep(Duration::from_millis(400));
        let _ = read_frame(&mut stream);
    });
    let err = match run_text_session_with(
        text_run(url, "rename the note"),
        Duration::from_millis(150),
        || false,
    ) {
        Err(err) => err,
        Ok(lines) => panic!("slow planner looked successful: {lines:?}"),
    };
    assert!(err.contains("did not answer in time"), "{err}");
}
