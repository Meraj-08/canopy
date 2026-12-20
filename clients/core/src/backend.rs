//! Cross-platform `PlatformBackend` trait, cursor speed presets, and deterministic `FakeBackend`.

use canopy_overlay::raster::SurfaceBuffer;
use canopy_protocol::{AxNode, DisplayGeometry};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CursorSpeedPreset {
    Gentle,
    Normal,
    Brisk,
    Instant,
}

impl CursorSpeedPreset {
    pub fn duration_ms(&self) -> u64 {
        match self {
            CursorSpeedPreset::Gentle => 450,
            CursorSpeedPreset::Normal => 220,
            CursorSpeedPreset::Brisk => 90,
            CursorSpeedPreset::Instant => 0,
        }
    }

    pub fn parse(s: &str) -> Option<Self> {
        match s.trim().to_ascii_lowercase().as_str() {
            "gentle" => Some(CursorSpeedPreset::Gentle),
            "normal" => Some(CursorSpeedPreset::Normal),
            "brisk" => Some(CursorSpeedPreset::Brisk),
            "instant" => Some(CursorSpeedPreset::Instant),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct ActiveWindowInfo {
    pub app_id: String,
    pub title: String,
    pub pid: u32,
}

#[derive(Debug, Clone, PartialEq)]
pub struct CapturedFrame {
    pub width: u32,
    pub height: u32,
    pub rgb_pixels: Vec<u8>,
    pub timestamp_ms: u64,
}

#[derive(Debug, Clone, PartialEq)]
pub enum DesktopAction {
    /// Background AX action (invokes element without moving cursor).
    AxInvoke { node_id: String },
    /// Background AX set value (for text fields; never logs secure values).
    AxSetValue { node_id: String, text: String },
    /// Drive-mode pointer click at normalized `[0.0, 1.0]` screen coordinates.
    Click { nx: f64, ny: f64, double: bool },
    /// Drive-mode keyboard chord (e.g. `["Ctrl", "S"]`).
    KeyChord { keys: Vec<String> },
    /// Drive-mode text typing.
    TypeText { text: String },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ActionOutcome {
    pub ok: bool,
    pub message: String,
    pub reversible_previous: Option<String>,
}

/// Platform abstraction implemented by `WindowsBackend`, `LinuxBackend`, and `FakeBackend`.
pub trait PlatformBackend {
    fn platform_name(&self) -> &'static str;
    fn capabilities(&self) -> Vec<String>;
    fn list_displays(&self) -> Vec<DisplayGeometry>;
    fn active_window(&self) -> ActiveWindowInfo;
    fn capture_frame(&mut self, now_ms: u64) -> Result<CapturedFrame, String>;
    fn accessibility_tree(&self) -> Vec<AxNode>;
    fn execute_action(
        &mut self,
        action: &DesktopAction,
        speed: CursorSpeedPreset,
    ) -> Result<ActionOutcome, String>;
    fn present_overlay(&mut self, surface: &SurfaceBuffer) -> Result<(), String>;
    fn clear_overlay(&mut self) -> Result<(), String>;
    fn release_held_inputs(&mut self) -> usize;
}

/// Deterministic in-memory backend for unit & E2E testing across platforms.
#[derive(Debug, Clone)]
pub struct FakeBackend {
    pub displays: Vec<DisplayGeometry>,
    pub window: ActiveWindowInfo,
    pub nodes: Vec<AxNode>,
    pub executed_actions: Vec<DesktopAction>,
    pub overlay_presents: usize,
    pub overlay_clears: usize,
    pub held_inputs_released: usize,
    pub frame_fill_luma: u8,
    pub frames_captured: usize,
}

impl Default for FakeBackend {
    fn default() -> Self {
        Self {
            displays: vec![DisplayGeometry {
                id: "display-0".into(),
                x: 0,
                y: 0,
                width: 1920,
                height: 1080,
                scale_factor: 1.0,
                is_primary: true,
            }],
            window: ActiveWindowInfo {
                app_id: "org.canopy.editor".into(),
                title: "Notes.md".into(),
                pid: 4242,
            },
            nodes: Vec::new(),
            executed_actions: Vec::new(),
            overlay_presents: 0,
            overlay_clears: 0,
            held_inputs_released: 0,
            frame_fill_luma: 40,
            frames_captured: 0,
        }
    }
}

impl PlatformBackend for FakeBackend {
    fn platform_name(&self) -> &'static str {
        "fake-test"
    }

    fn capabilities(&self) -> Vec<String> {
        vec![
            "draw".into(),
            "background_ax".into(),
            "hmac_permits".into(),
            "privacy_shield".into(),
            "undo".into(),
        ]
    }

    fn list_displays(&self) -> Vec<DisplayGeometry> {
        self.displays.clone()
    }

    fn active_window(&self) -> ActiveWindowInfo {
        self.window.clone()
    }

    fn capture_frame(&mut self, now_ms: u64) -> Result<CapturedFrame, String> {
        self.frames_captured += 1;
        let w = 64u32;
        let h = 64u32;
        Ok(CapturedFrame {
            width: w,
            height: h,
            rgb_pixels: vec![self.frame_fill_luma; (w * h * 3) as usize],
            timestamp_ms: now_ms,
        })
    }

    fn accessibility_tree(&self) -> Vec<AxNode> {
        self.nodes.iter().map(|n| n.sanitized()).collect()
    }

    fn execute_action(
        &mut self,
        action: &DesktopAction,
        _speed: CursorSpeedPreset,
    ) -> Result<ActionOutcome, String> {
        self.executed_actions.push(action.clone());
        Ok(ActionOutcome {
            ok: true,
            message: format!("executed {:?}", action),
            reversible_previous: Some("prev-state".into()),
        })
    }

    fn present_overlay(&mut self, surface: &SurfaceBuffer) -> Result<(), String> {
        if surface.pixels.is_empty() {
            return Err("empty overlay buffer".into());
        }
        self.overlay_presents += 1;
        Ok(())
    }

    fn clear_overlay(&mut self) -> Result<(), String> {
        self.overlay_clears += 1;
        Ok(())
    }

    fn release_held_inputs(&mut self) -> usize {
        self.held_inputs_released += 1;
        1
    }
}
