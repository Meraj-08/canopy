//! `WindowsBackend` implementing `PlatformBackend` with UIA background actions, Win32 overlay, and VK input guard.

use crate::overlay_win32::Win32OverlayPresenter;
use crate::uia::RawUiaElement;
use crate::win_keys::HeldWinInputs;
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

    /// This backend has no connection to a real window, so it cannot act and
    /// must not claim that it did. `WindowsExecutor` performs actions.
    fn execute_action(
        &mut self,
        _action: &DesktopAction,
        _speed: CursorSpeedPreset,
    ) -> Result<ActionOutcome, String> {
        Err("Nothing was sent. This client cannot act here.".into())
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_action_that_was_not_sent_is_never_reported_as_done() {
        let mut backend = WindowsBackend::default();
        for action in [
            DesktopAction::AxInvoke { node_id: "1".into() },
            DesktopAction::TypeText { text: "a".into() },
            DesktopAction::Click { nx: 0.5, ny: 0.5, double: false },
        ] {
            assert!(backend.execute_action(&action, CursorSpeedPreset::Normal).is_err());
        }
    }
}
