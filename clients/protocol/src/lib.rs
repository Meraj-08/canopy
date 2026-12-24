//! Canopy Protocol v2 wire types, binary media framing, HMAC-SHA256 permits, and JSON envelopes.

pub mod binary;
pub mod crypto;
pub mod envelope;
pub mod json;

pub const PROTOCOL_VERSION: u32 = 2;
pub const DEFAULT_BRAIN_HOST: &str = "127.0.0.1";
pub const DEFAULT_BRAIN_PORT: u16 = 8765;

/// Execution mode enforced end-to-end by both brain and desktop client.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ExecutionMode {
    /// Plan and narrate actions without mutating the desktop.
    DryRun,
    /// Show on-screen visual annotations/arrows without injecting input.
    Guide,
    /// Act through native Accessibility (UIA / AT-SPI2 / AX) without moving the user's mouse.
    Background,
    /// Full cursor & keyboard control gated by HMAC permits and Esc x2 kill-switch.
    Drive,
}

impl ExecutionMode {
    pub fn as_str(&self) -> &'static str {
        match self {
            ExecutionMode::DryRun => "dry_run",
            ExecutionMode::Guide => "guide",
            ExecutionMode::Background => "background",
            ExecutionMode::Drive => "drive",
        }
    }

    /// Value the Python brain accepts on `session.create`.
    pub fn wire_name(&self) -> &'static str {
        match self {
            ExecutionMode::DryRun => "dry-run",
            ExecutionMode::Guide => "guide",
            ExecutionMode::Background => "background",
            ExecutionMode::Drive => "drive",
        }
    }

    pub fn parse(s: &str) -> Option<Self> {
        match s.trim().to_ascii_lowercase().as_str() {
            "dry_run" | "dry-run" | "dryrun" => Some(ExecutionMode::DryRun),
            "guide" => Some(ExecutionMode::Guide),
            "background" | "bg" => Some(ExecutionMode::Background),
            "drive" => Some(ExecutionMode::Drive),
            _ => None,
        }
    }

    pub fn allows_input_injection(&self) -> bool {
        matches!(self, ExecutionMode::Drive)
    }

    pub fn allows_ax_mutation(&self) -> bool {
        matches!(self, ExecutionMode::Background | ExecutionMode::Drive)
    }
}

/// Physical and logical monitor geometry.
#[derive(Debug, Clone, PartialEq)]
pub struct DisplayGeometry {
    pub id: String,
    pub x: i32,
    pub y: i32,
    pub width: u32,
    pub height: u32,
    pub scale_factor: f64,
    pub is_primary: bool,
}

impl DisplayGeometry {
    /// Convert normalized `[0.0, 1.0]` screen coordinates into physical desktop pixel coordinates.
    pub fn normalized_to_physical(&self, nx: f64, ny: f64) -> (i32, i32) {
        let cx = nx.clamp(0.0, 1.0);
        let cy = ny.clamp(0.0, 1.0);
        let px = self.x + (cx * (self.width as f64)).round() as i32;
        let py = self.y + (cy * (self.height as f64)).round() as i32;
        (px, py)
    }
}

/// Normalized bounding rectangle in `[0.0, 1.0]` display coordinates.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct NormRect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl NormRect {
    pub fn new(x: f64, y: f64, width: f64, height: f64) -> Self {
        Self {
            x: x.clamp(0.0, 1.0),
            y: y.clamp(0.0, 1.0),
            width: width.clamp(0.0, 1.0),
            height: height.clamp(0.0, 1.0),
        }
    }

    pub fn intersects(&self, other: &NormRect) -> bool {
        self.x < other.x + other.width
            && self.x + self.width > other.x
            && self.y < other.y + other.height
            && self.y + self.height > other.y
    }

    pub fn contains_point(&self, px: f64, py: f64) -> bool {
        px >= self.x && px <= self.x + self.width && py >= self.y && py <= self.y + self.height
    }
}

/// Cross-platform accessibility element (UIA on Windows, AT-SPI2 on Linux, AX on macOS).
#[derive(Debug, Clone, PartialEq)]
pub struct AxNode {
    pub id: String,
    pub role: String,
    pub name: String,
    pub value: Option<String>,
    pub bounds: NormRect,
    pub is_secure: bool,
    pub is_enabled: bool,
    pub app_id: String,
}

impl AxNode {
    /// Returns a privacy-safe copy that guarantees secure/password values are never retained.
    pub fn sanitized(&self) -> Self {
        let mut copy = self.clone();
        if copy.is_secure {
            copy.value = None;
        }
        copy
    }
}

/// Single-use cryptographically signed dispatch permit issued by the Canopy Brain.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DispatchPermit {
    pub permit_id: String,
    pub action_id: String,
    pub nonce: String,
    pub issued_at_ms: u64,
    pub expires_at_ms: u64,
    pub signature_hex: String,
}

/// Reversible action record for instant client-side undo.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UndoRecord {
    pub action_id: String,
    pub kind: String,
    pub target_app: String,
    pub previous_value: Option<String>,
    pub timestamp_ms: u64,
}

/// BudgetGuard session spend status.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct BudgetStatus {
    pub spent_usd: f64,
    pub limit_usd: f64,
}

impl BudgetStatus {
    pub fn is_exceeded(&self) -> bool {
        self.limit_usd > 0.0 && self.spent_usd >= self.limit_usd
    }

    pub fn remaining_usd(&self) -> f64 {
        (self.limit_usd - self.spent_usd).max(0.0)
    }
}
