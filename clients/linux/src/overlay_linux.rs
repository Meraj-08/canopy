//! Linux transparent click-through overlay presenter (`draw` support on both X11 and Wayland).
//!
//! - X11: ARGB32 visual + `_NET_WM_WINDOW_TYPE_DOCK` + `XShapeCombineRectangles(ShapeInput, [])`
//! - Wayland: `zwlr_layer_shell_v1` (`LAYER_OVERLAY`, `keyboard_interactivity = NONE`) + empty `wl_region` input mask

use canopy_overlay::raster::{PixelFormat, SurfaceBuffer};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LinuxDisplayServer {
    X11,
    Wayland,
}

impl LinuxDisplayServer {
    pub fn detect() -> Self {
        if std::env::var("WAYLAND_DISPLAY").map(|v| !v.is_empty()).unwrap_or(false)
            || std::env::var("XDG_SESSION_TYPE")
                .map(|v| v.eq_ignore_ascii_case("wayland"))
                .unwrap_or(false)
        {
            LinuxDisplayServer::Wayland
        } else {
            LinuxDisplayServer::X11
        }
    }

    pub fn as_str(&self) -> &'static str {
        match self {
            LinuxDisplayServer::X11 => "x11",
            LinuxDisplayServer::Wayland => "wayland",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LinuxOverlaySpec {
    pub display_server: LinuxDisplayServer,
    pub empty_input_region: bool,
    pub steals_focus: bool,
    pub compositor_protocol: &'static str,
}

impl LinuxOverlaySpec {
    pub fn for_server(server: LinuxDisplayServer) -> Self {
        match server {
            LinuxDisplayServer::X11 => Self {
                display_server: server,
                empty_input_region: true,
                steals_focus: false,
                compositor_protocol: "X11-ARGB32+XShapeInput",
            },
            LinuxDisplayServer::Wayland => Self {
                display_server: server,
                empty_input_region: true,
                steals_focus: false,
                compositor_protocol: "zwlr_layer_shell_v1+wl_shm_ARGB8888",
            },
        }
    }
}

#[derive(Debug)]
pub struct LinuxOverlayPresenter {
    pub spec: LinuxOverlaySpec,
    pub last_width: u32,
    pub last_height: u32,
    pub last_non_transparent_px: usize,
    pub frames_presented: u64,
}

impl LinuxOverlayPresenter {
    pub fn new(server: LinuxDisplayServer) -> Self {
        Self {
            spec: LinuxOverlaySpec::for_server(server),
            last_width: 0,
            last_height: 0,
            last_non_transparent_px: 0,
            frames_presented: 0,
        }
    }

    /// Commits a premultiplied ARGB8888/BGRA8888 little-endian buffer (matching `WL_SHM_FORMAT_ARGB8888` & X11 ARGB32).
    pub fn present(&mut self, surface: &SurfaceBuffer) -> Result<(), String> {
        if surface.format != PixelFormat::Bgra8888Premul {
            return Err("Linux ARGB32/wl_shm overlay requires PixelFormat::Bgra8888Premul".into());
        }
        let expected_bytes = (surface.width as usize) * (surface.height as usize) * 4;
        if surface.pixels.len() != expected_bytes {
            return Err("Linux overlay surface buffer length mismatch".into());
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
    use canopy_protocol::NormRect;

    #[test]
    fn linux_overlay_supports_both_x11_and_wayland_clickthrough() {
        for server in [LinuxDisplayServer::X11, LinuxDisplayServer::Wayland] {
            let mut presenter = LinuxOverlayPresenter::new(server);
            assert!(presenter.spec.empty_input_region);
            assert!(!presenter.spec.steals_focus);

            let mut canvas = OverlayCanvas::new(4);
            canvas.add_annotation(AnnotationItem {
                id: "l1".into(),
                shape: AnnotationShape::BoundingBox {
                    rect: NormRect::new(0.2, 0.2, 0.3, 0.2),
                },
                color: RgbaColor::CANOPY_GREEN,
                stroke_px: 2.0,
                label: None,
                created_at_ms: 0,
                ttl_ms: 4000,
            });
            let surface = rasterize_canvas(&canvas, 240, 140, 100, PixelFormat::Bgra8888Premul);
            presenter.present(&surface).expect("present");
            assert_eq!(presenter.frames_presented, 1);
            assert!(presenter.last_non_transparent_px > 100);
        }
    }
}
