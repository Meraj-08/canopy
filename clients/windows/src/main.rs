//! `canopy-windows` CLI entry point supporting `--brain`, `--mode`, `--speed`, and `--self-test`.

use canopy_client_core::backend::{CursorSpeedPreset, DesktopAction, PlatformBackend};
use canopy_client_core::live::{run_text_session, TextRun};
use canopy_client_core::recipients::recipient_command;
use canopy_client_core::runner::SessionRunner;
use canopy_client_core::ws_client::parse_loopback_ws_url;
use canopy_overlay::raster::PixelFormat;
use canopy_overlay::{AnnotationItem, AnnotationShape, RgbaColor};
use canopy_protocol::crypto::sign_permit;
use canopy_protocol::{DispatchPermit, ExecutionMode, DEFAULT_BRAIN_HOST, DEFAULT_BRAIN_PORT};
use canopy_windows::backend::WindowsBackend;

fn main() {
    let args: Vec<String> = std::env::args().collect();
    if let Some(result) = recipient_command(&args[1..]) {
        match result {
            Ok(output) => print!("{}", output),
            Err(error) => {
                eprintln!("{}", error);
                std::process::exit(2);
            }
        }
        return;
    }

    let mut brain_url = format!("ws://{}:{}/ws", DEFAULT_BRAIN_HOST, DEFAULT_BRAIN_PORT);
    let mut mode = ExecutionMode::DryRun;
    let mut speed = CursorSpeedPreset::Normal;
    let mut self_test = false;
    let mut text: Option<String> = None;
    let mut stop = false;
    let mut control_consent = false;

    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--brain" if i + 1 < args.len() => {
                brain_url = args[i + 1].clone();
                i += 2;
            }
            "--mode" if i + 1 < args.len() => {
                mode = ExecutionMode::parse(&args[i + 1]).unwrap_or(ExecutionMode::DryRun);
                i += 2;
            }
            "--speed" if i + 1 < args.len() => {
                speed = CursorSpeedPreset::parse(&args[i + 1]).unwrap_or(CursorSpeedPreset::Normal);
                i += 2;
            }
            "--text" if i + 1 < args.len() => {
                text = Some(args[i + 1].clone());
                i += 2;
            }
            "--stop" => {
                stop = true;
                i += 1;
            }
            "--consent" => {
                control_consent = true;
                i += 1;
            }
            "--self-test" => {
                self_test = true;
                i += 1;
            }
            _ => i += 1,
        }
    }

    if let Err(err) = parse_loopback_ws_url(&brain_url) {
        eprintln!("canopy-windows error: {}", err);
        std::process::exit(2);
    }

    let backend = WindowsBackend::default();
    let caps = backend.capabilities();
    let mut runner = SessionRunner::new(backend, mode, b"canopy-win-selftest".to_vec(), 2.0);
    runner.speed = speed;

    if self_test {
        // The self-test only plans. It has no window to act on.
        runner.mode = ExecutionMode::DryRun;
        let mut permit = DispatchPermit {
            permit_id: "win-selftest-1".into(),
            action_id: "act-1".into(),
            nonce: "nonce-win-1".into(),
            issued_at_ms: 0,
            expires_at_ms: 10_000,
            signature_hex: String::new(),
        };
        permit.signature_hex = sign_permit(b"canopy-win-selftest", &permit);

        runner
            .draw_annotation(
                AnnotationItem {
                    id: "win-ann-1".into(),
                    shape: AnnotationShape::Circle {
                        cx: 0.5,
                        cy: 0.5,
                        radius: 0.08,
                    },
                    color: RgbaColor::CANOPY_GREEN,
                    stroke_px: 3.0,
                    label: Some("Windows Draw Verified".into()),
                    created_at_ms: 100,
                    ttl_ms: 5000,
                },
                200,
                PixelFormat::Bgra8888Premul,
            )
            .expect("win32 draw");

        let res = runner
            .dispatch_action(
                &DesktopAction::KeyChord {
                    keys: vec!["Ctrl".into(), "S".into()],
                },
                &permit,
                300,
            )
            .expect("dispatch");
        println!(
            "canopy-windows self-test OK | no connection or frame sent | mode={} | caps={:?} | overlay_frames={} | {}",
            runner.mode.as_str(),
            caps,
            runner.backend.overlay.frames_presented,
            res.message
        );
        return;
    }

    match std::env::var("CANOPY_OWNER_TOKEN") {
        Ok(token) if !token.is_empty() => {
            match run_text_session(TextRun {
                url: brain_url,
                token,
                platform: "windows".into(),
                client_name: "canopy-windows/2.0".into(),
                mode,
                control_consent,
                screen_consent: false,
                wayland: false,
                text,
                stop,
            }) {
                Ok(lines) => {
                    for line in lines {
                        println!("{line}");
                    }
                }
                Err(err) => {
                    eprintln!("{err}");
                    std::process::exit(1);
                }
            }
        }
        _ => {
            println!(
                "canopy-windows ready | no connection or frame sent | set CANOPY_OWNER_TOKEN to connect | --frame-recipients list | brain={} | mode={} | speed={:?} | caps={:?}",
                brain_url,
                mode.as_str(),
                speed,
                caps
            );
        }
    }
}
