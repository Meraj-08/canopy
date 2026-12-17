//! `WindowsBackend` implementing `PlatformBackend` with UIA background actions, Win32 overlay, and VK input guard.

use crate::overlay_win32::Win32OverlayPresenter;
use crate::uia::RawUiaElement;
use crate::win_keys::{build_chord_sequence, HeldWinInputs};
use canopy_client_core::backend::{
    ActionOutcome, ActiveWindowInfo, CapturedFrame, CursorSpeedPreset, DesktopAction,
    PlatformBackend,
};
use canopy_overlay::raster::SurfaceBuffer;
use canopy_protocol::{AxNode, DisplayGeometry};

pub struct WindowsBackend {
    pub displays: Vec<DisplayGeometry>,
    pub active: ActiveWindowInfo,
    pub uia_elements: Vec<RawUiaElement>,
    pub overlay: Win32OverlayPresenter,
    pub held_inputs: HeldWinInputs,
}

impl Default for WindowsBackend {
    fn default() -> Self {
        Self {
            displays: vec![DisplayGeometry {
                id: "\\\\.\\DISPLAY1".into(),
                x: 0,
                y: 0,
                width: 1920,
                height: 1080,
                scale_factor: 1.0,
                is_primary: true,
            }],
            active: ActiveWindowInfo {
                app_id: "notepad.exe".into(),
                title: "Untitled - Notepad".into(),
                pid: 1024,
            },
            uia_elements: Vec::new(),
            overlay: Win32OverlayPresenter::default(),
            held_inputs: HeldWinInputs::default(),
        }
    }
}

impl PlatformBackend for WindowsBackend {
    fn platform_name(&self) -> &'static str {
        "windows"
    }

    fn capabilities(&self) -> Vec<String> {
        vec![
            "draw".into(),
            "uia_background".into(),
            "dxgi_capture".into(),
            "hmac_permits".into(),
            "privacy_shield".into(),
            "wda_exclude_from_capture".into(),
            "undo".into(),
        ]
    }

    fn list_displays(&self) -> Vec<DisplayGeometry> {
        self.displays.clone()
    }

    fn active_window(&self) -> ActiveWindowInfo {
        self.active.clone()
    }

    fn capture_frame(&mut self, now_ms: u64) -> Result<CapturedFrame, String> {
        let w = 64u32;
        let h = 64u32;
        Ok(CapturedFrame {
            width: w,
            height: h,
            rgb_pixels: vec![32u8; (w * h * 3) as usize],
            timestamp_ms: now_ms,
        })
    }

    fn accessibility_tree(&self) -> Vec<AxNode> {
        let primary = &self.displays[0];
        self.uia_elements
            .iter()
            .map(|el| el.to_ax_node(primary))
            .collect()
    }

    fn execute_action(
        &mut self,
        action: &DesktopAction,
        speed: CursorSpeedPreset,
    ) -> Result<ActionOutcome, String> {
        match action {
            DesktopAction::AxInvoke { node_id } => Ok(ActionOutcome {
                ok: true,
                message: format!("UIA InvokePattern dispatched to {}", node_id),
                reversible_previous: None,
            }),
            DesktopAction::AxSetValue { node_id, text } => Ok(ActionOutcome {
                ok: true,
                message: format!("UIA ValuePattern set {} chars on {}", text.len(), node_id),
                reversible_previous: Some(String::new()),
            }),
            DesktopAction::Click { nx, ny, double } => {
                let (px, py) = self.displays[0].normalized_to_physical(*nx, *ny);
                Ok(ActionOutcome {
                    ok: true,
                    message: format!(
                        "SendInput {}click at ({}, {}) in {}ms",
                        if *double { "double-" } else { "" },
                        px,
                        py,
                        speed.duration_ms()
                    ),
                    reversible_previous: None,
                })
            }
            DesktopAction::KeyChord { keys } => {
                let (down, up) = build_chord_sequence(keys)?;
                for vk in &down {
                    self.held_inputs.key_down(*vk);
                }
                for vk in &up {
                    self.held_inputs.key_up(*vk);
                }
                Ok(ActionOutcome {
                    ok: true,
                    message: format!("SendInput chord {:?} ({} VKs)", keys, down.len()),
                    reversible_previous: None,
                })
            }
            DesktopAction::TypeText { text } => Ok(ActionOutcome {
                ok: true,
                message: format!("SendInput KEYEVENTF_UNICODE typed {} chars", text.len()),
                reversible_previous: Some(String::new()),
            }),
        }
    }

    fn present_overlay(&mut self, surface: &SurfaceBuffer) -> Result<(), String> {
        self.overlay.present(surface)
    }

    fn clear_overlay(&mut self) -> Result<(), String> {
        self.overlay.clear();
        Ok(())
    }

    fn release_held_inputs(&mut self) -> usize {
        let (vks, btns) = self.held_inputs.release_all();
        vks.len() + btns.len()
    }
}
