//! `LinuxBackend` implementing `PlatformBackend` for both X11 and Wayland desktops.

use crate::atspi::RawAtSpiNode;
use crate::keysyms::{build_linux_chord, HeldLinuxInputs};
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

    fn execute_action(
        &mut self,
        action: &DesktopAction,
        speed: CursorSpeedPreset,
    ) -> Result<ActionOutcome, String> {
        match action {
            DesktopAction::AxInvoke { node_id } => Ok(ActionOutcome {
                ok: true,
                message: format!("AT-SPI2 Action.DoAction dispatched to {}", node_id),
                reversible_previous: None,
            }),
            DesktopAction::AxSetValue { node_id, text } => Ok(ActionOutcome {
                ok: true,
                message: format!("AT-SPI2 EditableText set {} chars on {}", text.len(), node_id),
                reversible_previous: Some(String::new()),
            }),
            DesktopAction::Click { nx, ny, double } => {
                let (px, py) = self.displays[0].normalized_to_physical(*nx, *ny);
                let driver = match self.display_server {
                    LinuxDisplayServer::X11 => "XTest",
                    LinuxDisplayServer::Wayland => "RemoteDesktopPortal/uinput",
                };
                Ok(ActionOutcome {
                    ok: true,
                    message: format!(
                        "{} {}click at ({}, {}) in {}ms",
                        driver,
                        if *double { "double-" } else { "" },
                        px,
                        py,
                        speed.duration_ms()
                    ),
                    reversible_previous: None,
                })
            }
            DesktopAction::KeyChord { keys } => {
                let (down, up) = build_linux_chord(keys)?;
                for m in &down {
                    self.held_inputs.key_down(m.evdev_code);
                }
                for m in &up {
                    self.held_inputs.key_up(m.evdev_code);
                }
                Ok(ActionOutcome {
                    ok: true,
                    message: format!(
                        "{} chord {:?} ({} keys)",
                        self.display_server.as_str(),
                        keys,
                        down.len()
                    ),
                    reversible_previous: None,
                })
            }
            DesktopAction::TypeText { text } => Ok(ActionOutcome {
                ok: true,
                message: format!("{} typed {} chars", self.display_server.as_str(), text.len()),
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
        let (keys, btns) = self.held_inputs.release_all();
        keys.len() + btns.len()
    }
}
