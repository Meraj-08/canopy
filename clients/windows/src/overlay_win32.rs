//! Win32 click-through layered overlay presenter (`draw` support on Windows).
//!
//! Uses `WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_TOPMOST | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW`
//! and `WDA_EXCLUDEFROMCAPTURE` (0x11) so Canopy's own visual annotations never pollute its screen captures.

use canopy_overlay::raster::{PixelFormat, SurfaceBuffer};

pub const WS_EX_TOPMOST: u32 = 0x0000_0008;
pub const WS_EX_TRANSPARENT: u32 = 0x0000_0020;
pub const WS_EX_TOOLWINDOW: u32 = 0x0000_0080;
pub const WS_EX_LAYERED: u32 = 0x0008_0000;
pub const WS_EX_NOACTIVATE: u32 = 0x0800_0000;
pub const WDA_EXCLUDEFROMCAPTURE: u32 = 0x0000_0011;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Win32OverlaySpec {
    pub ex_style: u32,
    pub display_affinity: u32,
    pub click_through: bool,
    pub steals_focus: bool,
}

impl Default for Win32OverlaySpec {
    fn default() -> Self {
        Self {
            ex_style: WS_EX_TOPMOST
                | WS_EX_TRANSPARENT
                | WS_EX_TOOLWINDOW
                | WS_EX_LAYERED
                | WS_EX_NOACTIVATE,
            display_affinity: WDA_EXCLUDEFROMCAPTURE,
            click_through: true,
            steals_focus: false,
        }
    }
}

#[derive(Debug, Default)]
pub struct Win32OverlayPresenter {
    pub spec: Win32OverlaySpec,
    pub last_width: u32,
    pub last_height: u32,
    pub last_non_transparent_px: usize,
    pub frames_presented: u64,
}

impl Win32OverlayPresenter {
    /// Validates premultiplied BGRA format required by `UpdateLayeredWindow` (`AC_SRC_ALPHA`) and commits the frame.
    pub fn present(&mut self, surface: &SurfaceBuffer) -> Result<(), String> {
        if surface.format != PixelFormat::Bgra8888Premul {
            return Err(
                "Win32 UpdateLayeredWindow requires PixelFormat::Bgra8888Premul".into(),
            );
        }
        let expected_bytes = (surface.width as usize) * (surface.height as usize) * 4;
        if surface.pixels.len() != expected_bytes {
            return Err("Overlay surface buffer byte length mismatch".into());
        }
        self.last_width = surface.width;
        self.last_height = surface.height;
        self.last_non_transparent_px = surface.non_transparent_pixels();
        self.frames_presented += 1;
        Ok(())
    }

    pub fn clear(&mut self) {
        self.last_non_transparent_px = 0;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use canopy_overlay::raster::rasterize_canvas;
    use canopy_overlay::{AnnotationItem, AnnotationShape, OverlayCanvas, RgbaColor};

    #[test]
    fn win32_overlay_presenter_accepts_premultiplied_bgra_and_sets_clickthrough_flags() {
        let mut presenter = Win32OverlayPresenter::default();
        assert!(presenter.spec.click_through);
        assert!(!presenter.spec.steals_focus);
        assert_ne!(presenter.spec.ex_style & WS_EX_TRANSPARENT, 0);
        assert_eq!(presenter.spec.display_affinity, WDA_EXCLUDEFROMCAPTURE);

        let mut canvas = OverlayCanvas::new(4);
        canvas.add_annotation(AnnotationItem {
            id: "w1".into(),
            shape: AnnotationShape::Arrow {
                x1: 0.2,
                y1: 0.2,
                x2: 0.6,
                y2: 0.5,
            },
            color: RgbaColor::CANOPY_GREEN,
            stroke_px: 3.0,
            label: None,
            created_at_ms: 0,
            ttl_ms: 3000,
        });
        let surface = rasterize_canvas(&canvas, 320, 180, 100, PixelFormat::Bgra8888Premul);
        presenter.present(&surface).expect("present");
        assert_eq!(presenter.frames_presented, 1);
        assert!(presenter.last_non_transparent_px > 50);
    }
}
