//! Cross-platform on-screen visual annotation engine for Canopy Windows & Linux clients.
//!
//! Features:
//! - Normalized `[0.0, 1.0]` coordinate model projected onto multi-monitor physical pixels
//! - Circle, Arrow, BoundingBox, Highlight, Spotlight, and Label primitives
//! - TTL auto-fade (`fade_alpha`) + bounded kept-item cap
//! - Hard Secure-Field Suppression: refuses to render annotations overlapping password/OTP nodes
//! - Companion buddy 8-state machine with Reduce Motion awareness

pub mod raster;

use canopy_protocol::{AxNode, NormRect};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RgbaColor {
    pub r: u8,
    pub g: u8,
    pub b: u8,
    pub a: u8,
}

impl RgbaColor {
    pub const CANOPY_GREEN: Self = Self { r: 34, g: 197, b: 94, a: 235 };
    pub const AMBER_WARN: Self = Self { r: 245, g: 158, b: 11, a: 235 };
    pub const DANGER_RED: Self = Self { r: 239, g: 68, b: 68, a: 240 };
    pub const HIGHLIGHT_YELLOW: Self = Self { r: 250, g: 204, b: 21, a: 95 };
    pub const SKY_BLUE: Self = Self { r: 56, g: 189, b: 248, a: 235 };

    pub fn with_alpha_scale(&self, scale: f32) -> Self {
        let clamped = scale.clamp(0.0, 1.0);
        Self {
            r: self.r,
            g: self.g,
            b: self.b,
            a: ((self.a as f32) * clamped).round() as u8,
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum AnnotationShape {
    Circle {
        cx: f64,
        cy: f64,
        radius: f64,
    },
    Arrow {
        x1: f64,
        y1: f64,
        x2: f64,
        y2: f64,
    },
    BoundingBox {
        rect: NormRect,
    },
    Highlight {
        rect: NormRect,
    },
    Label {
        x: f64,
        y: f64,
        text: String,
    },
}

impl AnnotationShape {
    /// Bounding box in normalized `[0.0, 1.0]` coordinates for secure-field overlap checks.
    pub fn bounding_rect(&self) -> NormRect {
        match self {
            AnnotationShape::Circle { cx, cy, radius } => NormRect::new(
                (cx - radius).max(0.0),
                (cy - radius).max(0.0),
                (radius * 2.0).min(1.0),
                (radius * 2.0).min(1.0),
            ),
            AnnotationShape::Arrow { x1, y1, x2, y2 } => {
                let min_x = x1.min(*x2);
                let min_y = y1.min(*y2);
                let max_x = x1.max(*x2);
                let max_y = y1.max(*y2);
                NormRect::new(min_x, min_y, (max_x - min_x).max(0.01), (max_y - min_y).max(0.01))
            }
            AnnotationShape::BoundingBox { rect } | AnnotationShape::Highlight { rect } => *rect,
            AnnotationShape::Label { x, y, .. } => NormRect::new(*x, *y, 0.12, 0.04),
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct AnnotationItem {
    pub id: String,
    pub shape: AnnotationShape,
    pub color: RgbaColor,
    pub stroke_px: f32,
    pub label: Option<String>,
    pub created_at_ms: u64,
    pub ttl_ms: u64,
}

impl AnnotationItem {
    /// Returns `[0.0, 1.0]` opacity with smooth fade-out during the final 25% of TTL.
    pub fn fade_alpha(&self, now_ms: u64) -> f32 {
        if self.ttl_ms == 0 {
            return 1.0;
        }
        let elapsed = now_ms.saturating_sub(self.created_at_ms);
        if elapsed >= self.ttl_ms {
            return 0.0;
        }
        let fade_window = (self.ttl_ms / 4).max(1);
        let remaining = self.ttl_ms - elapsed;
        if remaining >= fade_window {
            1.0
        } else {
            (remaining as f32) / (fade_window as f32)
        }
    }

    pub fn is_expired(&self, now_ms: u64) -> bool {
        self.ttl_ms > 0 && now_ms.saturating_sub(self.created_at_ms) >= self.ttl_ms
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CompanionState {
    Idle,
    Listening,
    Thinking,
    Guiding,
    Acting,
    Confirming,
    Paused,
    Error,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AddAnnotationOutcome {
    Added,
    BlockedBySecureField { field_id: String },
}

/// Stateful cross-platform overlay model shared by Windows (Win32 layered window) and Linux (X11/Wayland).
#[derive(Debug, Clone)]
pub struct OverlayCanvas {
    pub items: Vec<AnnotationItem>,
    pub max_items: usize,
    pub companion_state: CompanionState,
    pub audio_level: f32,
    pub reduce_motion: bool,
    pub secure_regions: Vec<(String, NormRect)>,
}

impl OverlayCanvas {
    pub fn new(max_items: usize) -> Self {
        Self {
            items: Vec::new(),
            max_items: max_items.max(1),
            companion_state: CompanionState::Idle,
            audio_level: 0.0,
            reduce_motion: false,
            secure_regions: Vec::new(),
        }
    }

    /// Updates secure-field exclusion zones from the latest accessibility tree.
    pub fn sync_secure_nodes(&mut self, nodes: &[AxNode]) {
        self.secure_regions = nodes
            .iter()
            .filter(|n| n.is_secure)
            .map(|n| (n.id.clone(), n.bounds))
            .collect();
    }

    pub fn set_audio_level(&mut self, level: f32) {
        self.audio_level = level.clamp(0.0, 1.0);
    }

    pub fn add_annotation(&mut self, item: AnnotationItem) -> AddAnnotationOutcome {
        let candidate_rect = item.shape.bounding_rect();
        for (field_id, secure_rect) in &self.secure_regions {
            if candidate_rect.intersects(secure_rect) {
                return AddAnnotationOutcome::BlockedBySecureField {
                    field_id: field_id.clone(),
                };
            }
        }
        self.items.push(item);
        while self.items.len() > self.max_items {
            self.items.remove(0);
        }
        AddAnnotationOutcome::Added
    }

    pub fn prune_expired(&mut self, now_ms: u64) -> usize {
        let before = self.items.len();
        self.items.retain(|it| !it.is_expired(now_ms));
        before - self.items.len()
    }

    pub fn clear(&mut self) {
        self.items.clear();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn secure_field_blocks_overlapping_overlay_annotation() {
        let mut canvas = OverlayCanvas::new(8);
        canvas.sync_secure_nodes(&[AxNode {
            id: "pwd-1".into(),
            role: "PasswordField".into(),
            name: "Password".into(),
            value: None,
            bounds: NormRect::new(0.4, 0.4, 0.2, 0.06),
            is_secure: true,
            is_enabled: true,
            app_id: "com.example.login".into(),
        }]);

        let blocked = canvas.add_annotation(AnnotationItem {
            id: "ann-1".into(),
            shape: AnnotationShape::Circle {
                cx: 0.45,
                cy: 0.42,
                radius: 0.03,
            },
            color: RgbaColor::CANOPY_GREEN,
            stroke_px: 3.0,
            label: Some("Type here".into()),
            created_at_ms: 1000,
            ttl_ms: 4000,
        });
        assert_eq!(
            blocked,
            AddAnnotationOutcome::BlockedBySecureField {
                field_id: "pwd-1".into()
            }
        );
        assert!(canvas.items.is_empty());
    }

    #[test]
    fn kept_limit_and_fade_expiry_work() {
        let mut canvas = OverlayCanvas::new(2);
        for i in 0..3 {
            let outcome = canvas.add_annotation(AnnotationItem {
                id: format!("a-{}", i),
                shape: AnnotationShape::BoundingBox {
                    rect: NormRect::new(0.1, 0.1, 0.1, 0.1),
                },
                color: RgbaColor::CANOPY_GREEN,
                stroke_px: 2.0,
                label: None,
                created_at_ms: 1000 + i * 500,
                ttl_ms: 2000,
            });
            assert_eq!(outcome, AddAnnotationOutcome::Added);
        }
        assert_eq!(canvas.items.len(), 2);
        assert_eq!(canvas.items[0].id, "a-1");
        assert!(canvas.items[0].fade_alpha(3300) < 1.0);
        let removed = canvas.prune_expired(3600);
        assert_eq!(removed, 1);
        assert_eq!(canvas.items.len(), 1);
    }
}
