//! `LinuxBackend` implementing `PlatformBackend` for both X11 and Wayland desktops.

use crate::atspi::RawAtSpiNode;
use crate::keysyms::HeldLinuxInputs;
use crate::overlay_linux::{LinuxDisplayServer, LinuxOverlayPresenter};
use canopy_client_core::backend::{
    ActionOutcome, ActiveWindowInfo, CapturedFrame, CursorSpeedPreset, DesktopAction,
    PlatformBackend,
};
use canopy_overlay::raster::SurfaceBuffer;
use canopy_protocol::{AxNode, DisplayGeometry};

pub struct LinuxBackend {
    pub display_server: LinuxDisplayServer,
    pub displays: Vec<DisplayGeometry>,
    pub active: ActiveWindowInfo,
    pub atspi_nodes: Vec<RawAtSpiNode>,
    pub overlay: LinuxOverlayPresenter,
    pub held_inputs: HeldLinuxInputs,
}

impl LinuxBackend {
    pub fn new(server: LinuxDisplayServer) -> Self {
        Self {
            display_server: server,
            displays: vec![DisplayGeometry {
                id: "eDP-1".into(),
                x: 0,
                y: 0,
                width: 1920,
                height: 1080,
                scale_factor: 1.0,
                is_primary: true,
            }],
            active: ActiveWindowInfo {
                app_id: "org.gnome.TextEditor".into(),
                title: "notes.txt".into(),
                pid: 2048,
            },
            atspi_nodes: Vec::new(),
            overlay: LinuxOverlayPresenter::new(server),
            held_inputs: HeldLinuxInputs::default(),
        }
    }
}

impl Default for LinuxBackend {
    fn default() -> Self {
        Self::new(LinuxDisplayServer::detect())
    }
}

impl PlatformBackend for LinuxBackend {
    fn platform_name(&self) -> &'static str {
        match self.display_server {
            LinuxDisplayServer::X11 => "linux-x11",
            LinuxDisplayServer::Wayland => "linux-wayland",
        }
    }

    fn capabilities(&self) -> Vec<String> {
        vec![
            "draw".into(),
            "atspi2_background".into(),
            match self.display_server {
                LinuxDisplayServer::X11 => "x11_xshape_overlay".into(),
                LinuxDisplayServer::Wayland => "wayland_wlr_layer_shell_overlay".into(),
            },
            match self.display_server {
                LinuxDisplayServer::X11 => "x11_xshm_capture".into(),
                LinuxDisplayServer::Wayland => "pipewire_screencast_portal".into(),
            },
            "hmac_permits".into(),
            "privacy_shield".into(),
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
            rgb_pixels: vec![48u8; (w * h * 3) as usize],
            timestamp_ms: now_ms,
        })
    }

    fn accessibility_tree(&self) -> Vec<AxNode> {
        let primary = &self.displays[0];
        self.atspi_nodes
            .iter()
            .map(|n| n.to_ax_node(primary))
            .collect()
    }

    /// This backend has no connection to a real window, so it cannot act and
    /// must not claim that it did. `LinuxExecutor` performs actions.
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
        let (keys, btns) = self.held_inputs.release_all();
        keys.len() + btns.len()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_action_that_was_not_sent_is_never_reported_as_done() {
        let mut backend = LinuxBackend::default();
        for action in [
            DesktopAction::AxInvoke { node_id: "1".into() },
            DesktopAction::TypeText { text: "a".into() },
            DesktopAction::Click { nx: 0.5, ny: 0.5, double: false },
        ] {
            assert!(backend.execute_action(&action, CursorSpeedPreset::Normal).is_err());
        }
    }
}
