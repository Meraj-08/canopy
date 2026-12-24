//! Local mock brain. No system packages and no Python process.

use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::thread;
use std::time::{Duration, Instant};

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
fn standalone_jwt_is_not_sent() {
    let url = serve(|mut stream| {
        accept_session(&mut stream, TOKEN);
        let next = read_frame(&mut stream).unwrap();
        match next {
            WsMessage::Text(text) => panic!("bearer token crossed the socket: {text}"),
            WsMessage::Close => {}
            other => panic!("expected close, got {other:?}"),
        }
    });
    let mut session = LiveSession::connect(config(url)).unwrap();
    let token = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIiwibmFtZSI6IkpvaG4ifQ.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c";
    let refused = session.request_text(token).unwrap().unwrap();
    assert_eq!(refused.text, SECRET_REFUSAL);
    session.disconnect();
}

#[test]
fn arabic_indic_card_is_not_sent() {
    let url = serve(|mut stream| {
        accept_session(&mut stream, TOKEN);
        let next = read_frame(&mut stream).unwrap();
        match next {
            WsMessage::Text(text) => panic!("card number crossed the socket: {text}"),
            WsMessage::Close => {}
            other => panic!("expected close, got {other:?}"),
        }
    });
    let mut session = LiveSession::connect(config(url)).unwrap();
    // Visa 4111 1111 1111 1111 written with Arabic-Indic digits.
    let card = "\u{0664}\u{0661}\u{0661}\u{0661} \u{0661}\u{0661}\u{0661}\u{0661} \u{0661}\u{0661}\u{0661}\u{0661} \u{0661}\u{0661}\u{0661}\u{0661}";
    let refused = session.request_text(&format!("pay with {card}")).unwrap().unwrap();
    assert_eq!(refused.text, SECRET_REFUSAL);
    session.disconnect();
}

#[test]
fn arabic_indic_verification_code_is_not_sent() {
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
        .request_text("use verification code \u{0660}\u{0661}\u{0662}\u{0663}\u{0664}\u{0665}")
        .unwrap()
        .unwrap();
    assert_eq!(refused.text, SECRET_REFUSAL);
    session.disconnect();
}

fn unmasked_text(text: &str) -> Vec<u8> {
    let frame = encode_client_frame(0x1, text.as_bytes(), [0, 0, 0, 0]);
    let mut raw = frame;
    raw[1] &= 0x7F;
    let header_len = if text.len() <= 125 { 2 } else { 4 };
    raw.truncate(header_len);
    raw.extend_from_slice(text.as_bytes());
    raw
}

#[test]
fn partial_frame_survives_a_poll_timeout() {
    let url = serve(|mut stream| {
        accept_session(&mut stream, TOKEN);
        let payload = br#"{"type":"assistant.text","id":"a","session":"sess-local-1","ts":2,"data":{"text":"Still here."}}"#;
        assert!(payload.len() <= 125);
        let mut raw = vec![0x81, payload.len() as u8];
        raw.extend_from_slice(payload);
        stream.write_all(&raw[..1]).unwrap();
        thread::sleep(Duration::from_millis(500));
        stream.write_all(&raw[1..]).unwrap();
        let close = read_frame(&mut stream).unwrap();
        assert!(matches!(close, WsMessage::Close), "{close:?}");
    });
    let mut session = LiveSession::connect(config(url)).unwrap();
    session.set_read_timeout(Duration::from_millis(200)).unwrap();
    let mut reply = None;
    let mut saw_idle = false;
    for _ in 0..8 {
        match session.poll().unwrap() {
            None => saw_idle = true,
            Some(notice) => {
                reply = Some(notice);
                break;
            }
        }
    }
    assert!(saw_idle, "the split frame did not pause across a poll");
    assert_eq!(reply.unwrap().text, "Still here.");
    session.disconnect();
}

#[test]
fn header_and_payload_arrive_byte_by_byte() {
    let url = serve(|mut stream| {
        accept_session(&mut stream, TOKEN);
        let raw = unmasked_text(r#"{"type":"assistant.text","id":"a","session":"sess-local-1","ts":2,"data":{"text":"Hi"}}"#);
        for (index, byte) in raw.iter().enumerate() {
            stream.write_all(&[*byte]).unwrap();
            if index + 1 != raw.len() {
                thread::sleep(Duration::from_millis(40));
            }
        }
        let close = read_frame(&mut stream).unwrap();
        assert!(matches!(close, WsMessage::Close), "{close:?}");
    });
    let mut session = LiveSession::connect(config(url)).unwrap();
    session.set_read_timeout(Duration::from_millis(15)).unwrap();
    let mut reply = None;
    let mut pauses = 0;
    for _ in 0..400 {
        match session.poll().unwrap() {
            None => pauses += 1,
            Some(notice) => {
                reply = Some(notice);
                break;
            }
        }
    }
    assert!(pauses > 2, "expected a pause on more than one byte, saw {pauses}");
    assert_eq!(reply.unwrap().text, "Hi");
    session.disconnect();
}

#[test]
fn two_frames_in_one_read_both_arrive() {
    let url = serve(|mut stream| {
        accept_session(&mut stream, TOKEN);
        let mut raw = unmasked_text(
            r#"{"type":"assistant.text","id":"a","session":"sess-local-1","ts":2,"data":{"text":"One"}}"#,
        );
        raw.extend(unmasked_text(
            r#"{"type":"assistant.text","id":"b","session":"sess-local-1","ts":3,"data":{"text":"Two"}}"#,
        ));
        stream.write_all(&raw).unwrap();
        let close = read_frame(&mut stream).unwrap();
        assert!(matches!(close, WsMessage::Close), "{close:?}");
    });
    let mut session = LiveSession::connect(config(url)).unwrap();
    session.set_read_timeout(Duration::from_millis(500)).unwrap();
    let first = session.poll().unwrap().unwrap();
    let second = session.poll().unwrap().unwrap();
    assert_eq!(first.text, "One");
    assert_eq!(second.text, "Two");
    session.disconnect();
}

#[test]
fn stalled_upgrade_returns_before_the_handshake_deadline() {
    let url = serve(|_stream| {
        thread::sleep(Duration::from_secs(8));
    });
    let started = Instant::now();
    let err = match LiveSession::connect(config(url)) {
        Err(err) => err,
        Ok(_) => panic!("stalled upgrade was accepted"),
    };
    assert!(
        started.elapsed() < Duration::from_secs(6),
        "upgrade waited {:?}",
        started.elapsed()
    );
    assert!(err.contains("did not answer"), "{err}");
}

#[test]
fn half_upgrade_header_hits_the_same_deadline() {
    let url = serve(|mut stream| {
        let _ = stream.write_all(b"HTTP/1.1 101 Switching");
        thread::sleep(Duration::from_secs(8));
    });
    let started = Instant::now();
    let err = match LiveSession::connect(config(url)) {
        Err(err) => err,
        Ok(_) => panic!("half header was accepted"),
    };
    assert!(started.elapsed() < Duration::from_secs(6), "waited {:?}", started.elapsed());
    assert!(err.contains("did not answer"), "{err}");
}

#[test]
fn a_continuous_burst_returns_at_the_poll_deadline() {
    let url = serve(|mut stream| {
        accept_session(&mut stream, TOKEN);
        // One legal binary frame, written without pause. The poll must return
        // while bytes are still arriving.
        let mut header = vec![0x82, 127];
        header.extend_from_slice(&4_000_000u64.to_be_bytes());
        let _ = stream.write_all(&header);
        let chunk = vec![0u8; 64 * 1024];
        let until = Instant::now() + Duration::from_millis(900);
        while Instant::now() < until {
            if stream.write_all(&chunk).is_err() {
                break;
            }
        }
    });
    let mut session = LiveSession::connect(config(url)).unwrap();
    session.set_read_timeout(Duration::from_millis(100)).unwrap();
    let started = Instant::now();
    let notice = session.poll();
    let elapsed = started.elapsed();
    // The frame may finish, or the poll may time out. Either way the read has
    // to come back while the peer is still writing. A drain that waits for a
    // quiet socket stays inside this call until the writer stops.
    assert!(
        elapsed < Duration::from_millis(400),
        "poll stayed inside the read for {elapsed:?}: {notice:?}"
    );
    session.disconnect();
}

#[test]
fn bytes_shorter_than_the_poll_still_yield() {
    let url = serve(|mut stream| {
        accept_session(&mut stream, TOKEN);
        let raw = unmasked_text(
            r#"{"type":"assistant.text","id":"a","session":"sess-local-1","ts":2,"data":{"text":"Hi"}}"#,
        );
        for byte in &raw {
            stream.write_all(&[*byte]).unwrap();
            thread::sleep(Duration::from_millis(25));
        }
        let close = read_frame(&mut stream).unwrap();
        assert!(matches!(close, WsMessage::Close), "{close:?}");
    });
    let mut session = LiveSession::connect(config(url)).unwrap();
    session.set_read_timeout(Duration::from_millis(80)).unwrap();
    let mut pauses = 0;
    let mut reply = None;
    for _ in 0..80 {
        match session.poll().unwrap() {
            None => pauses += 1,
            Some(notice) => {
                reply = Some(notice);
                break;
            }
        }
    }
    assert!(pauses >= 1, "a trickle of bytes held the poll");
    assert_eq!(reply.unwrap().text, "Hi");
    session.disconnect();
}

#[test]
fn stop_after_a_blocked_poll_ignores_the_reply() {
    let url = serve(|mut stream| {
        accept_session(&mut stream, TOKEN);
        let _ = recv_text(&mut stream);
        thread::sleep(Duration::from_millis(250));
        send_text(
            &mut stream,
            r#"{"type":"task.updated","id":"t","session":"sess-local-1","ts":2,"data":{"task":{"status":"completed","summary":"Changed the note."}}}"#,
        );
        let stop = recv_text(&mut stream);
        assert!(stop.contains("live.stop"), "{stop}");
    });
    let mut calls = 0;
    let lines = run_text_session_with(text_run(url, "rename the note"), Duration::from_secs(2), || {
        calls += 1;
        calls >= 3
    })
    .unwrap();
    let joined = lines.join("\n");
    assert!(joined.contains("Stopped."), "{joined}");
    assert!(joined.contains(LATE_AFTER_STOP), "{joined}");
    assert!(!joined.contains("Changed the note."), "{joined}");
}

#[test]
fn stop_after_a_blocked_poll_ignores_a_terminal_error() {
    let url = serve(|mut stream| {
        accept_session(&mut stream, TOKEN);
        let _ = recv_text(&mut stream);
        thread::sleep(Duration::from_millis(80));
        send_text(
            &mut stream,
            r#"{"type":"error","id":"e","session":"sess-local-1","ts":2,"data":{"code":"failed","message":"The planner failed."}}"#,
        );
        let stop = recv_text(&mut stream);
        assert!(stop.contains("live.stop"), "{stop}");
    });
    let mut calls = 0;
    let lines = run_text_session_with(text_run(url, "rename the note"), Duration::from_secs(2), || {
        calls += 1;
        calls >= 3
    })
    .unwrap();
    let joined = lines.join("\n");
    assert!(joined.contains("Stopped."), "{joined}");
    assert!(joined.contains(LATE_AFTER_STOP), "{joined}");
    assert!(!joined.contains("planner failed"), "{joined}");
}

#[test]
fn localhost_reaches_an_ipv4_only_brain() {
    let url = serve(|mut stream| {
        accept_session(&mut stream, TOKEN);
        let _ = read_frame(&mut stream);
    });
    let url = url.replacen("127.0.0.1", "localhost", 1);
    let mut session = LiveSession::connect(config(url)).unwrap();
    session.disconnect();
}

#[test]
fn localhost_reaches_an_ipv6_only_brain() {
    let listener = TcpListener::bind("[::1]:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    thread::spawn(move || {
        let (stream, _) = listener.accept().unwrap();
        let mut stream = stream;
        accept_session(&mut stream, TOKEN);
        let _ = read_frame(&mut stream);
    });
    let mut session = LiveSession::connect(config(format!("ws://localhost:{port}/ws"))).unwrap();
    session.disconnect();
}

#[test]
fn stop_during_upgrade_returns_before_the_deadline() {
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::Arc;
    let url = serve(|_stream| {
        thread::sleep(Duration::from_secs(8));
    });
    let flag = Arc::new(AtomicBool::new(false));
    let raised = Arc::clone(&flag);
    thread::spawn(move || {
        thread::sleep(Duration::from_millis(150));
        raised.store(true, Ordering::SeqCst);
    });
    let started = Instant::now();
    let err = match LiveSession::connect_with(config(url), || flag.load(Ordering::SeqCst)) {
        Err(err) => err,
        Ok(_) => panic!("stop during upgrade was ignored"),
    };
    assert!(started.elapsed() < Duration::from_secs(1), "stop waited {:?}", started.elapsed());
    assert!(err.contains("Stopped"), "{err}");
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
    assert!(joined.contains("Spent $0.0000."), "{joined}");
    assert!(!joined.contains(UNKNOWN_MESSAGE), "{joined}");
}

#[test]
fn early_budget_updates_do_not_hide_the_reply() {
    let url = serve(|mut stream| {
        accept_session(&mut stream, TOKEN);
        let _ = recv_text(&mut stream);
        send_text(
            &mut stream,
            r#"{"type":"budget.update","id":"b1","session":"sess-local-1","ts":2,"data":{"spent_usd":0.01}}"#,
        );
        send_text(
            &mut stream,
            r#"{"type":"assistant.text","id":"a","session":"sess-local-1","ts":3,"data":{"text":"Here is the whole note."}}"#,
        );
        send_text(
            &mut stream,
            r#"{"type":"task.updated","id":"t","session":"sess-local-1","ts":4,"data":{"task":{"status":"completed","summary":"Renamed the note."}}}"#,
        );
        send_text(
            &mut stream,
            r#"{"type":"budget.update","id":"b2","session":"sess-local-1","ts":5,"data":{"spent_usd":0.02}}"#,
        );
        let close = read_frame(&mut stream).unwrap();
        assert!(matches!(close, WsMessage::Close), "{close:?}");
    });
    let lines = run_text_session_with(text_run(url, "rename the note"), Duration::from_secs(2), || false).unwrap();
    let joined = lines.join("\n");
    assert!(joined.contains("Spent $0.0100."), "{joined}");
    assert!(joined.contains("Here is the whole note."), "{joined}");
    assert!(joined.contains("Renamed the note."), "{joined}");
    assert!(joined.contains("Spent $0.0200."), "{joined}");
    let reply_at = joined.find("Here is the whole note.").unwrap();
    let done_at = joined.find("Renamed the note.").unwrap();
    assert!(reply_at < done_at, "{joined}");
}

#[test]
fn two_early_budget_updates_keep_the_session_open() {
    let url = serve(|mut stream| {
        accept_session(&mut stream, TOKEN);
        let _ = recv_text(&mut stream);
        send_text(
            &mut stream,
            r#"{"type":"budget.update","id":"b1","session":"sess-local-1","ts":2,"data":{"spent_usd":0.1}}"#,
        );
        send_text(
            &mut stream,
            r#"{"type":"budget.update","id":"b2","session":"sess-local-1","ts":3,"data":{"spent_usd":0.2}}"#,
        );
        send_text(
            &mut stream,
            r#"{"type":"task.updated","id":"t","session":"sess-local-1","ts":4,"data":{"task":{"status":"completed","summary":"Both charges were early."}}}"#,
        );
        send_text(
            &mut stream,
            r#"{"type":"budget.update","id":"b3","session":"sess-local-1","ts":5,"data":{"spent_usd":0.3}}"#,
        );
        let close = read_frame(&mut stream).unwrap();
        assert!(matches!(close, WsMessage::Close), "{close:?}");
    });
    let lines = run_text_session_with(text_run(url, "rename the note"), Duration::from_secs(2), || false).unwrap();
    let joined = lines.join("\n");
    assert!(joined.contains("Spent $0.1000."), "{joined}");
    assert!(joined.contains("Spent $0.2000."), "{joined}");
    assert!(joined.contains("Both charges were early."), "{joined}");
    assert!(joined.contains("Spent $0.3000."), "{joined}");
}

#[test]
fn early_budget_then_silence_hits_the_deadline() {
    let url = serve(|mut stream| {
        accept_session(&mut stream, TOKEN);
        let _ = recv_text(&mut stream);
        send_text(
            &mut stream,
            r#"{"type":"budget.update","id":"b","session":"sess-local-1","ts":2,"data":{"spent_usd":0.05}}"#,
        );
        thread::sleep(Duration::from_millis(400));
        let _ = read_frame(&mut stream);
    });
    let err = match run_text_session_with(text_run(url, "rename the note"), Duration::from_millis(150), || false) {
        Err(err) => err,
        Ok(lines) => panic!("silence after budget.update looked finished: {lines:?}"),
    };
    assert!(err.contains("did not answer in time"), "{err}");
}

#[test]
fn paused_and_needs_answer_stay_open_until_a_final_state() {
    let url = serve(|mut stream| {
        accept_session(&mut stream, TOKEN);
        let _ = recv_text(&mut stream);
        send_text(
            &mut stream,
            r#"{"type":"task.updated","id":"p","session":"sess-local-1","ts":2,"data":{"task":{"status":"paused","summary":"Lesson paused."}}}"#,
        );
        send_text(
            &mut stream,
            r#"{"type":"task.updated","id":"n","session":"sess-local-1","ts":3,"data":{"task":{"status":"needs-answer","summary":"Which note should be renamed?"}}}"#,
        );
        send_text(
            &mut stream,
            r#"{"type":"task.updated","id":"w","session":"sess-local-1","ts":4,"data":{"task":{"status":"waiting_confirm","summary":"Waiting for confirmation."}}}"#,
        );
        send_text(
            &mut stream,
            r#"{"type":"task.updated","id":"t","session":"sess-local-1","ts":5,"data":{"task":{"status":"completed","summary":"Renamed after the answer."}}}"#,
        );
        send_text(
            &mut stream,
            r#"{"type":"budget.update","id":"b","session":"sess-local-1","ts":6,"data":{"spent_usd":0}}"#,
        );
        let close = read_frame(&mut stream).unwrap();
        assert!(matches!(close, WsMessage::Close), "{close:?}");
    });
    let lines = run_text_session_with(text_run(url, "rename the note"), Duration::from_secs(2), || false).unwrap();
    let joined = lines.join("\n");
    assert!(joined.contains("Lesson paused."), "{joined}");
    assert!(joined.contains("Which note should be renamed?"), "{joined}");
    assert!(joined.contains("Waiting for confirmation."), "{joined}");
    assert!(joined.contains("Renamed after the answer."), "{joined}");
    assert!(joined.contains("Spent $0.0000."), "{joined}");
    let paused_at = joined.find("Lesson paused.").unwrap();
    let answer_at = joined.find("Which note should be renamed?").unwrap();
    let done_at = joined.find("Renamed after the answer.").unwrap();
    assert!(paused_at < answer_at && answer_at < done_at, "{joined}");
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

#[test]
fn shared_request_secrets_match_protocol_cases() {
    use canopy_client_core::live::looks_like_secret;
    use canopy_protocol::json::JsonValue;
    let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../protocol/secret-text-v1.json");
    let raw = std::fs::read_to_string(&path).unwrap_or_else(|err| panic!("read {}: {err}", path.display()));
    let rows = JsonValue::parse(&raw).expect("secret-text-v1.json");
    let JsonValue::Array(rows) = rows else {
        panic!("secret cases are an array");
    };
    let mut requests = 0;
    let mut hindi = 0;
    for row in rows {
        if row.get("kind").and_then(|v| v.as_str()) != Some("request") {
            continue;
        }
        requests += 1;
        let text = row.get("text").and_then(|v| v.as_str()).expect("request text");
        let expected = row.get("expected").and_then(|v| v.as_str()).expect("expected");
        if text.chars().any(|ch| ('\u{0900}'..='\u{097F}').contains(&ch)) {
            hindi += 1;
        }
        let blocked = looks_like_secret(text);
        assert_eq!(blocked, expected == "withheld", "{expected} but blocked={blocked}: {text}");
    }
    assert_eq!(requests, 174, "request rows");
    assert!(hindi > 0, "Hindi and Hinglish request rows");
    compare_request_rows_with_python(&path);
}

fn compare_request_rows_with_python(path: &std::path::Path) {
    let brain_src = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../brain/src");
    let python = std::env::var("CANOPY_TEST_BRAIN_PYTHON").unwrap_or_else(|_| "python3".into());
    let probe = std::process::Command::new(&python)
        .env("PYTHONPATH", &brain_src)
        .args(["-c", "import canopy_brain"])
        .output();
    if !probe.as_ref().map(|out| out.status.success()).unwrap_or(false) {
        eprintln!("skipped Python secret comparison: canopy_brain does not import");
        return;
    }
    let script = r#"
import json, sys, unicodedata
from pathlib import Path
from canopy_brain.safety import PrivacyShield
shield = PrivacyShield()
rows = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
samples = []
for row in rows:
    if row.get("kind") != "request":
        continue
    text = row["text"]
    samples.append(text)
    samples.append("before " + text + " then save")
token = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIiwibmFtZSI6IkpvaG4ifQ.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c"
samples.extend((token, "see " + token + " please", "note ends " + token))
ranges = []
start = None
prev = None
for cp in range(0x110000):
    decimal = unicodedata.category(chr(cp)) == "Nd"
    if decimal and start is None:
        start = prev = cp
    elif decimal and cp == prev + 1:
        prev = cp
    elif start is not None and not decimal:
        ranges.append((start, prev))
        start = None
if start is not None:
    ranges.append((start, prev))
for start, _end in ranges:
    digits = "".join(chr(start + i) for i in range(6))
    samples.append("verification code " + digits)
out = [{"text": text, "blocked": bool(shield.scrub_request(text)[1])} for text in samples]
json.dump(out, sys.stdout, ensure_ascii=False)
"#;
    let output = std::process::Command::new(&python)
        .env("PYTHONPATH", &brain_src)
        .args(["-c", script, path.to_str().unwrap()])
        .output()
        .expect("python secret comparison");
    assert!(
        output.status.success(),
        "python secret comparison failed: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    let rows = canopy_protocol::json::JsonValue::parse(&String::from_utf8(output.stdout).unwrap()).unwrap();
    let canopy_protocol::json::JsonValue::Array(rows) = rows else {
        panic!("python comparison was not a list");
    };
    assert!(rows.len() > 174, "python returned too few rows");
    for row in rows {
        let text = row.get("text").and_then(|v| v.as_str()).unwrap();
        let blocked = row.get("blocked").and_then(|v| v.as_bool()).unwrap();
        assert_eq!(
            canopy_client_core::live::looks_like_secret(text),
            blocked,
            "python blocked={blocked}: {text}"
        );
    }
}

#[test]
fn hindi_code_is_not_sent() {
    let url = serve(|mut stream| {
        accept_session(&mut stream, TOKEN);
        let next = read_frame(&mut stream).unwrap();
        match next {
            WsMessage::Text(text) => panic!("Hindi code crossed the socket: {text}"),
            WsMessage::Close => {}
            other => panic!("expected close, got {other:?}"),
        }
    });
    let mut session = LiveSession::connect(config(url)).unwrap();
    let refused = session.request_text("आपका OTP 123456 है").unwrap().unwrap();
    assert_eq!(refused.text, SECRET_REFUSAL);
    session.disconnect();
}

/// The Rust CI job does not install the brain package. This still runs when
/// `brain/src` imports on the machine that is already running the test.
#[test]
fn real_python_brain_budget_stop_and_wrong_token() {
    let brain_src = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../../brain/src");
    let python = std::env::var("CANOPY_TEST_BRAIN_PYTHON").unwrap_or_else(|_| "python3".into());
    let probe = std::process::Command::new(&python)
        .env("PYTHONPATH", &brain_src)
        .args(["-c", "import canopy_brain, websockets"])
        .output();
    let ready = probe.as_ref().map(|out| out.status.success()).unwrap_or(false);
    if !ready {
        eprintln!(
            "skipped real Python brain: the Rust CI job has no canopy_brain/websockets import. Run this test on a machine with the repo brain."
        );
        return;
    }
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    drop(listener);
    let mut child = std::process::Command::new(&python)
        .env("PYTHONPATH", &brain_src)
        .env("CANOPY_OWNER_TOKEN", TOKEN)
        .args([
            "-m",
            "canopy_brain.cli",
            "serve",
            "--host",
            "127.0.0.1",
            "--port",
            &port.to_string(),
            "--provider",
            "fake:demo",
            "--local-only",
        ])
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .expect("start local brain");
    let url = format!("ws://127.0.0.1:{port}/ws");
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let mut connected = false;
        for _ in 0..50 {
            if TcpStream::connect_timeout(
                &format!("127.0.0.1:{port}").parse().unwrap(),
                Duration::from_millis(100),
            )
            .is_ok()
            {
                connected = true;
                break;
            }
            thread::sleep(Duration::from_millis(100));
        }
        assert!(connected, "local brain did not listen");
        let mut session = LiveSession::connect(config(url.clone())).expect("owner proof");
        assert!(session.request_text("rename the note").unwrap().is_none());
        session.set_read_timeout(Duration::from_millis(200)).unwrap();
        let started = std::time::Instant::now();
        let mut saw_budget = false;
        let mut saw_reply = false;
        let mut seen = Vec::new();
        while started.elapsed() < Duration::from_secs(8) {
            match session.poll() {
                Ok(Some(notice)) => {
                    seen.push(notice.text.clone());
                    if notice.text.starts_with("Spent $") || notice.text == "Budget updated." {
                        saw_budget = true;
                    }
                    if notice.text.contains("preview")
                        || notice.text.contains("completed")
                        || notice.text.contains("failed")
                        || notice.text.contains("blocked")
                        || notice.text.contains("Planning")
                    {
                        saw_reply = true;
                    }
                    if saw_budget && saw_reply {
                        break;
                    }
                }
                Ok(None) => {}
                Err(err) => panic!("{err}; saw {seen:?}"),
            }
        }
        session.disconnect();
        assert!(saw_reply, "no local reply; saw {seen:?}");
        assert!(saw_budget, "budget.update was not consumed; saw {seen:?}");

        let mut stopping = LiveSession::connect(config(url.clone())).unwrap();
        assert!(stopping.request_text("rename the note again").unwrap().is_none());
        let stopped = stopping.stop().unwrap();
        assert_eq!(stopped.kind, LiveKind::Stopped);
        stopping.set_read_timeout(Duration::from_millis(200)).unwrap();
        for _ in 0..15 {
            match stopping.poll() {
                Ok(Some(_)) => {}
                Ok(None) | Err(_) => break,
            }
        }
        assert_eq!(stopping.actions_performed(), 0);
        stopping.disconnect();

        let wrong = config(url);
        let mut denied = wrong;
        denied.token = "0123456789abcdef0123456789abcdef-wrong".into();
        let err = match LiveSession::connect(denied) {
            Err(err) => err,
            Ok(_) => panic!("wrong token was accepted"),
        };
        assert!(err.contains("refused") || err.contains("token"), "{err}");
    }));
    let _ = child.kill();
    let _ = child.wait();
    if let Err(panic) = result {
        std::panic::resume_unwind(panic);
    }
}
