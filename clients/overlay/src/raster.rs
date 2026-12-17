//! Pure-Rust premultiplied RGBA8888 / BGRA8888 software rasterizer for click-through overlays.
//!
//! Outputs pixel buffers directly consumable by:
//! - Windows: `UpdateLayeredWindow` (`ULW_ALPHA`, `AC_SRC_ALPHA`, premultiplied BGRA)
//! - Linux X11/Wayland: `wl_shm` `WL_SHM_FORMAT_ARGB8888` / Cairo `CAIRO_FORMAT_ARGB32`

use crate::{AnnotationShape, OverlayCanvas, RgbaColor};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PixelFormat {
    Rgba8888,
    Bgra8888Premul,
}

#[derive(Debug, Clone)]
pub struct SurfaceBuffer {
    pub width: u32,
    pub height: u32,
    pub format: PixelFormat,
    pub pixels: Vec<u8>,
}

impl SurfaceBuffer {
    pub fn new(width: u32, height: u32, format: PixelFormat) -> Self {
        let len = (width as usize) * (height as usize) * 4;
        Self {
            width,
            height,
            format,
            pixels: vec![0u8; len],
        }
    }

    pub fn non_transparent_pixels(&self) -> usize {
        self.pixels.chunks_exact(4).filter(|px| px[3] > 0).count()
    }

    fn blend_pixel(&mut self, x: i32, y: i32, color: RgbaColor) {
        if x < 0 || y < 0 || x >= self.width as i32 || y >= self.height as i32 || color.a == 0 {
            return;
        }
        let idx = ((y as usize) * (self.width as usize) + (x as usize)) * 4;
        let sa = (color.a as f32) / 255.0;
        let da = (self.pixels[idx + 3] as f32) / 255.0;
        let out_a = sa + da * (1.0 - sa);
        if out_a <= 0.0 {
            return;
        }

        match self.format {
            PixelFormat::Rgba8888 => {
                let blend = |src: u8, dst: u8| -> u8 {
                    let s = (src as f32) / 255.0;
                    let d = (dst as f32) / 255.0;
                    (((s * sa + d * da * (1.0 - sa)) / out_a).clamp(0.0, 1.0) * 255.0).round() as u8
                };
                self.pixels[idx] = blend(color.r, self.pixels[idx]);
                self.pixels[idx + 1] = blend(color.g, self.pixels[idx + 1]);
                self.pixels[idx + 2] = blend(color.b, self.pixels[idx + 2]);
                self.pixels[idx + 3] = (out_a.clamp(0.0, 1.0) * 255.0).round() as u8;
            }
            PixelFormat::Bgra8888Premul => {
                // Premultiplied Porter-Duff source-over in BGRA byte order (Win32 / Wayland ARGB32 LE).
                let premul = |src: u8, dst_pm: u8| -> u8 {
                    let s_pm = (src as f32) * sa;
                    let d_pm = dst_pm as f32;
                    (s_pm + d_pm * (1.0 - sa)).clamp(0.0, 255.0).round() as u8
                };
                self.pixels[idx] = premul(color.b, self.pixels[idx]);
                self.pixels[idx + 1] = premul(color.g, self.pixels[idx + 1]);
                self.pixels[idx + 2] = premul(color.r, self.pixels[idx + 2]);
                self.pixels[idx + 3] = (out_a.clamp(0.0, 1.0) * 255.0).round() as u8;
            }
        }
    }

    fn draw_thick_point(&mut self, x: i32, y: i32, radius: i32, color: RgbaColor) {
        let r = radius.max(0);
        let r2 = r * r;
        for dy in -r..=r {
            for dx in -r..=r {
                if dx * dx + dy * dy <= r2 {
                    self.blend_pixel(x + dx, y + dy, color);
                }
            }
        }
    }

    pub fn draw_line(&mut self, x0: i32, y0: i32, x1: i32, y1: i32, stroke_px: f32, color: RgbaColor) {
        let radius = ((stroke_px / 2.0).floor() as i32).max(0);
        let mut x = x0;
        let mut y = y0;
        let dx = (x1 - x0).abs();
        let sx = if x0 < x1 { 1 } else { -1 };
        let dy = -(y1 - y0).abs();
        let sy = if y0 < y1 { 1 } else { -1 };
        let mut err = dx + dy;

        loop {
            self.draw_thick_point(x, y, radius, color);
            if x == x1 && y == y1 {
                break;
            }
            let e2 = 2 * err;
            if e2 >= dy {
                err += dy;
                x += sx;
            }
            if e2 <= dx {
                err += dx;
                y += sy;
            }
        }
    }

    pub fn draw_circle(&mut self, cx: i32, cy: i32, r: i32, stroke_px: f32, color: RgbaColor) {
        if r <= 0 {
            return;
        }
        let half = (stroke_px / 2.0).max(1.0);
        let outer = (r as f32) + half;
        let inner = ((r as f32) - half).max(0.0);
        let outer2 = outer * outer;
        let inner2 = inner * inner;
        let bound = outer.ceil() as i32;

        for dy in -bound..=bound {
            for dx in -bound..=bound {
                let d2 = (dx * dx + dy * dy) as f32;
                if d2 <= outer2 && d2 >= inner2 {
                    self.blend_pixel(cx + dx, cy + dy, color);
                }
            }
        }
    }

    pub fn fill_rect(&mut self, x: i32, y: i32, w: i32, h: i32, color: RgbaColor) {
        let x0 = x.max(0);
        let y0 = y.max(0);
        let x1 = (x + w).min(self.width as i32);
        let y1 = (y + h).min(self.height as i32);
        for py in y0..y1 {
            for px in x0..x1 {
                self.blend_pixel(px, py, color);
            }
        }
    }

    pub fn stroke_rect(&mut self, x: i32, y: i32, w: i32, h: i32, stroke_px: f32, color: RgbaColor) {
        self.draw_line(x, y, x + w, y, stroke_px, color);
        self.draw_line(x + w, y, x + w, y + h, stroke_px, color);
        self.draw_line(x + w, y + h, x, y + h, stroke_px, color);
        self.draw_line(x, y + h, x, y, stroke_px, color);
    }

    pub fn draw_arrow(&mut self, x1: i32, y1: i32, x2: i32, y2: i32, stroke_px: f32, color: RgbaColor) {
        self.draw_line(x1, y1, x2, y2, stroke_px, color);
        let angle = ((y2 - y1) as f64).atan2((x2 - x1) as f64);
        let head_len = (stroke_px as f64 * 4.5).max(10.0);
        let spread = 0.52_f64; // ~30 deg
        let lx = x2 - (head_len * (angle - spread).cos()).round() as i32;
        let ly = y2 - (head_len * (angle - spread).sin()).round() as i32;
        let rx = x2 - (head_len * (angle + spread).cos()).round() as i32;
        let ry = y2 - (head_len * (angle + spread).sin()).round() as i32;
        self.draw_line(x2, y2, lx, ly, stroke_px, color);
        self.draw_line(x2, y2, rx, ry, stroke_px, color);
    }
}

/// Rasterizes all active annotations in an `OverlayCanvas` into a transparent pixel buffer.
pub fn rasterize_canvas(
    canvas: &OverlayCanvas,
    width: u32,
    height: u32,
    now_ms: u64,
    format: PixelFormat,
) -> SurfaceBuffer {
    let mut surface = SurfaceBuffer::new(width, height, format);
    let wf = width as f64;
    let hf = height as f64;

    for item in &canvas.items {
        let alpha = item.fade_alpha(now_ms);
        if alpha <= 0.0 {
            continue;
        }
        let color = item.color.with_alpha_scale(alpha);
        match &item.shape {
            AnnotationShape::Circle { cx, cy, radius } => {
                let px = (cx * wf).round() as i32;
                let py = (cy * hf).round() as i32;
                let pr = (radius * wf.min(hf)).round() as i32;
                surface.draw_circle(px, py, pr, item.stroke_px, color);
            }
            AnnotationShape::Arrow { x1, y1, x2, y2 } => {
                surface.draw_arrow(
                    (x1 * wf).round() as i32,
                    (y1 * hf).round() as i32,
                    (x2 * wf).round() as i32,
                    (y2 * hf).round() as i32,
                    item.stroke_px,
                    color,
                );
            }
            AnnotationShape::BoundingBox { rect } => {
                surface.stroke_rect(
                    (rect.x * wf).round() as i32,
                    (rect.y * hf).round() as i32,
                    (rect.width * wf).round() as i32,
                    (rect.height * hf).round() as i32,
                    item.stroke_px,
                    color,
                );
            }
            AnnotationShape::Highlight { rect } => {
                surface.fill_rect(
                    (rect.x * wf).round() as i32,
                    (rect.y * hf).round() as i32,
                    (rect.width * wf).round() as i32,
                    (rect.height * hf).round() as i32,
                    color,
                );
            }
            AnnotationShape::Label { x, y, .. } => {
                // Draw a pill badge background at label anchor (text glyph pass handled by OS or bitmap font).
                surface.fill_rect(
                    (x * wf).round() as i32,
                    (y * hf).round() as i32,
                    96,
                    24,
                    color.with_alpha_scale(0.85),
                );
            }
        }
    }
    surface
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::AnnotationItem;
    use canopy_protocol::NormRect;

    #[test]
    fn rasterizer_draws_circle_arrow_and_highlight_in_premultiplied_bgra() {
        let mut canvas = OverlayCanvas::new(8);
        canvas.add_annotation(AnnotationItem {
            id: "c1".into(),
            shape: AnnotationShape::Circle {
                cx: 0.5,
                cy: 0.5,
                radius: 0.15,
            },
            color: RgbaColor::CANOPY_GREEN,
            stroke_px: 3.0,
            label: None,
            created_at_ms: 100,
            ttl_ms: 5000,
        });
        canvas.add_annotation(AnnotationItem {
            id: "a1".into(),
            shape: AnnotationShape::Arrow {
                x1: 0.1,
                y1: 0.1,
                x2: 0.4,
                y2: 0.4,
            },
            color: RgbaColor::SKY_BLUE,
            stroke_px: 2.0,
            label: None,
            created_at_ms: 100,
            ttl_ms: 5000,
        });
        canvas.add_annotation(AnnotationItem {
            id: "h1".into(),
            shape: AnnotationShape::Highlight {
                rect: NormRect::new(0.7, 0.7, 0.2, 0.15),
            },
            color: RgbaColor::HIGHLIGHT_YELLOW,
            stroke_px: 1.0,
            label: None,
            created_at_ms: 100,
            ttl_ms: 5000,
        });

        let buf = rasterize_canvas(&canvas, 200, 120, 500, PixelFormat::Bgra8888Premul);
        assert_eq!(buf.pixels.len(), 200 * 120 * 4);
        assert!(buf.non_transparent_pixels() > 400);
    }
}
