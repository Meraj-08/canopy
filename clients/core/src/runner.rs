//! Cross-platform `SessionRunner` coordinating Mode enforcement, FrameGate, PrivacyFilter,
//! HMAC PermitReplayGuard, BudgetEnforcer, OverlayCanvas rasterization, and UndoStack.

use crate::backend::{ActionOutcome, CursorSpeedPreset, DesktopAction, PlatformBackend};
use crate::frame_gate::{compute_luma_grid, FrameDecision, FrameGate};
use crate::recipients::{FrameAccess, FrameRoute, RecipientStore};
use crate::safety::{BudgetEnforcer, DoubleEscKillSwitch, PermitReplayGuard, PrivacyFilter, UndoStack};
use canopy_overlay::raster::{rasterize_canvas, PixelFormat};
use canopy_overlay::{AddAnnotationOutcome, AnnotationItem, CompanionState, OverlayCanvas};
use canopy_protocol::{DispatchPermit, ExecutionMode, UndoRecord};

pub struct SessionRunner<B: PlatformBackend> {
    pub backend: B,
    pub mode: ExecutionMode,
    pub speed: CursorSpeedPreset,
    pub frame_gate: FrameGate,
    frame_access: Option<FrameAccess>,
    pub kill_switch: DoubleEscKillSwitch,
    pub permit_guard: PermitReplayGuard,
    pub privacy: PrivacyFilter,
    pub budget: BudgetEnforcer,
    pub overlay: OverlayCanvas,
    pub undo_stack: UndoStack,
}

impl<B: PlatformBackend> SessionRunner<B> {
    pub fn new(
        backend: B,
        mode: ExecutionMode,
        permit_secret: Vec<u8>,
        max_spend_usd: f64,
    ) -> Self {
        Self {
            backend,
            mode,
            speed: CursorSpeedPreset::Normal,
            frame_gate: FrameGate::new(6, 5000),
            frame_access: None,
            kill_switch: DoubleEscKillSwitch::new(1000),
            permit_guard: PermitReplayGuard::new(permit_secret),
            privacy: PrivacyFilter::default(),
            budget: BudgetEnforcer::new(max_spend_usd),
            overlay: OverlayCanvas::new(12),
            undo_stack: UndoStack::new(32),
        }
    }

    /// Bind a verified route and a fresh lookup for each poll. The caller must
    /// return None on disconnect or whenever the current route is uncertain.
    /// Binding a route never grants recipient consent.
    pub fn bind_frame_route(
        &mut self,
        expected: FrameRoute,
        store: RecipientStore,
        current: impl Fn() -> Option<FrameRoute> + Send + Sync + 'static,
    ) {
        self.frame_gate.reset_baseline();
        self.frame_access = Some(FrameAccess { expected, current: Box::new(current), store });
    }

    /// Check the route and all acknowledgments before any desktop read.
    /// A failed check disarms polling until a fresh binding is supplied.
    pub fn poll_frame(&mut self, now_ms: u64) -> Result<Option<FrameDecision>, String> {
        if self.kill_switch.tripped {
            return Err("Emergency stop active (Esc x2)".into());
        }
        let access = self.frame_access.as_ref().ok_or("No verified frame route")?;
        if let Err(error) = access.check() {
            self.frame_access = None;
            return Err(error);
        }
        let win = self.backend.active_window();
        self.privacy.is_app_allowed(&win.app_id, &win.title)?;
        let nodes = self.backend.accessibility_tree();
        self.overlay.sync_secure_nodes(&nodes);

        let frame = self.backend.capture_frame(now_ms)?;
        let grid = compute_luma_grid(&frame.rgb_pixels, frame.width, frame.height, 3);
        let decision = self.frame_gate.evaluate(grid, now_ms);
        if decision.should_send() {
            Ok(Some(decision))
        } else {
            Ok(None)
        }
    }

    /// Adds a visual annotation and presents the rasterized click-through overlay buffer.
    pub fn draw_annotation(
        &mut self,
        item: AnnotationItem,
        now_ms: u64,
        format: PixelFormat,
    ) -> Result<AddAnnotationOutcome, String> {
        let nodes = self.backend.accessibility_tree();
        self.overlay.sync_secure_nodes(&nodes);
        let outcome = self.overlay.add_annotation(item);
        if outcome == AddAnnotationOutcome::Added {
            self.overlay.companion_state = CompanionState::Guiding;
            let displays = self.backend.list_displays();
            let (w, h) = displays
                .first()
                .map(|d| (d.width.min(1920), d.height.min(1080)))
                .unwrap_or((1280, 720));
            let surface = rasterize_canvas(&self.overlay, w, h, now_ms, format);
            self.backend.present_overlay(&surface)?;
        }
        Ok(outcome)
    }

    /// Executes a desktop action only if KillSwitch, BudgetGuard, PrivacyFilter, Mode, and HMAC Permit all pass.
    pub fn dispatch_action(
        &mut self,
        action: &DesktopAction,
        permit: &DispatchPermit,
        now_ms: u64,
    ) -> Result<ActionOutcome, String> {
        if self.kill_switch.tripped {
            return Err("Emergency stop active (Esc x2)".into());
        }
        self.budget.check_allowed()?;

        let win = self.backend.active_window();
        self.privacy.is_app_allowed(&win.app_id, &win.title)?;

        // Mode enforcement
        match (self.mode, action) {
            (ExecutionMode::DryRun, _) => {
                return Ok(ActionOutcome {
                    ok: true,
                    message: format!("[dry_run] planned {:?}", action),
                    reversible_previous: None,
                });
            }
            (ExecutionMode::Guide, _) => {
                return Err("Guide mode prohibits desktop mutation; draw an annotation instead".into());
            }
            (ExecutionMode::Background, DesktopAction::Click { .. } | DesktopAction::KeyChord { .. } | DesktopAction::TypeText { .. }) => {
                return Err("Background mode only permits AX actions (no cursor/keyboard hijack)".into());
            }
            _ => {}
        }

        // Cryptographic single-use permit check
        self.permit_guard
            .consume(permit, now_ms)
            .map_err(|e| format!("Dispatch permit rejected: {:?}", e))?;

        self.overlay.companion_state = CompanionState::Acting;
        let outcome = self.backend.execute_action(action, self.speed)?;
        if outcome.ok {
            self.undo_stack.push(UndoRecord {
                action_id: permit.action_id.clone(),
                kind: format!("{:?}", action),
                target_app: win.app_id,
                previous_value: outcome.reversible_previous.clone(),
                timestamp_ms: now_ms,
            });
        }
        Ok(outcome)
    }

    /// Handles Escape keypresses; if tripped, immediately clears overlay and releases all held keys/buttons.
    pub fn on_escape_key(&mut self, now_ms: u64) -> bool {
        if self.kill_switch.record_escape(now_ms) {
            self.overlay.clear();
            self.overlay.companion_state = CompanionState::Paused;
            let _ = self.backend.clear_overlay();
            self.backend.release_held_inputs();
            return true;
        }
        false
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::backend::FakeBackend;
    use canopy_overlay::{AnnotationShape, RgbaColor};
    use canopy_protocol::crypto::sign_permit;

    fn make_permit(secret: &[u8], action_id: &str, nonce: &str) -> DispatchPermit {
        let mut p = DispatchPermit {
            permit_id: format!("perm-{}", nonce),
            action_id: action_id.into(),
            nonce: nonce.into(),
            issued_at_ms: 100,
            expires_at_ms: 9000,
            signature_hex: String::new(),
        };
        p.signature_hex = sign_permit(secret, &p);
        p
    }

    #[test]
    fn runner_enforces_mode_permits_overlay_and_emergency_stop() {
        let secret = b"runner-secret".to_vec();
        let mut runner = SessionRunner::new(
            FakeBackend::default(),
            ExecutionMode::Background,
            secret.clone(),
            2.0,
        );

        // Background mode blocks cursor Click
        let p1 = make_permit(&secret, "a1", "n1");
        assert!(runner
            .dispatch_action(
                &DesktopAction::Click {
                    nx: 0.5,
                    ny: 0.5,
                    double: false
                },
                &p1,
                1000
            )
            .is_err());

        // Background mode allows AxInvoke with valid HMAC permit
        let res = runner
            .dispatch_action(&DesktopAction::AxInvoke { node_id: "btn-save".into() }, &p1, 1000)
            .expect("ax invoke");
        assert!(res.ok);
        assert_eq!(runner.undo_stack.len(), 1);

        // Drawing an overlay annotation rasterizes and presents cleanly
        let draw_res = runner
            .draw_annotation(
                AnnotationItem {
                    id: "ann-1".into(),
                    shape: AnnotationShape::Circle {
                        cx: 0.5,
                        cy: 0.5,
                        radius: 0.08,
                    },
                    color: RgbaColor::CANOPY_GREEN,
                    stroke_px: 3.0,
                    label: Some("Save".into()),
                    created_at_ms: 1000,
                    ttl_ms: 4000,
                },
                1100,
                PixelFormat::Bgra8888Premul,
            )
            .expect("draw");
        assert_eq!(draw_res, AddAnnotationOutcome::Added);
        assert_eq!(runner.backend.overlay_presents, 1);

        // Double-Esc triggers kill-switch, clears overlay, and releases held inputs
        assert!(!runner.on_escape_key(2000));
        assert!(runner.on_escape_key(2400));
        assert_eq!(runner.backend.overlay_clears, 1);
        assert_eq!(runner.backend.held_inputs_released, 1);

        // Subsequent action is rejected while kill-switch is tripped
        let p2 = make_permit(&secret, "a2", "n2");
        assert!(runner
            .dispatch_action(&DesktopAction::AxInvoke { node_id: "btn-save".into() }, &p2, 2500)
            .is_err());
    }
}
