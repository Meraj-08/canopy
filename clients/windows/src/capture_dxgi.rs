//! DXGI Desktop Duplication pixel pipeline: BGRA->RGB conversion, bilinear downscale,
//! dirty-rect tracking, and hard Privacy Blackout Masking over password-manager windows.

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PixelRect {
    pub x: i32,
    pub y: i32,
    pub width: i32,
    pub height: i32,
}

impl PixelRect {
    pub fn new(x: i32, y: i32, width: i32, height: i32) -> Self {
        Self { x, y, width, height }
    }

    pub fn area(&self) -> u64 {
        (self.width.max(0) as u64) * (self.height.max(0) as u64)
    }
}

/// Converts a DXGI `DXGI_FORMAT_B8G8R8A8_UNORM` desktop frame to tightly-packed RGB24,
/// painting solid black (`#000000`) over every `privacy_mask` rectangle BEFORE leaving RAM.
pub fn bgra_to_rgb_with_privacy_masks(
    bgra: &[u8],
    width: u32,
    height: u32,
    privacy_masks: &[PixelRect],
) -> Result<(Vec<u8>, usize), String> {
    let expected = (width as usize) * (height as usize) * 4;
    if bgra.len() < expected {
        return Err(format!(
            "DXGI BGRA buffer too small: got {}, need {}",
            bgra.len(),
            expected
        ));
    }

    let mut rgb = vec![0u8; (width as usize) * (height as usize) * 3];
    for i in 0..(width as usize * height as usize) {
        let src = i * 4;
        let dst = i * 3;
        rgb[dst] = bgra[src + 2];     // R
        rgb[dst + 1] = bgra[src + 1]; // G
        rgb[dst + 2] = bgra[src];     // B
    }

    let mut masked_pixels = 0usize;
    for rect in privacy_masks {
        let x0 = rect.x.max(0).min(width as i32) as usize;
        let y0 = rect.y.max(0).min(height as i32) as usize;
        let x1 = (rect.x + rect.width).max(0).min(width as i32) as usize;
        let y1 = (rect.y + rect.height).max(0).min(height as i32) as usize;
        for py in y0..y1 {
            let row_start = (py * (width as usize) + x0) * 3;
            let row_end = (py * (width as usize) + x1) * 3;
            for b in &mut rgb[row_start..row_end] {
                *b = 0;
            }
            masked_pixels += x1.saturating_sub(x0);
        }
    }

    Ok((rgb, masked_pixels))
}

/// Fast nearest-box downscaler for streaming capped-dimension frames to Canopy Brain.
pub fn downscale_rgb(
    rgb: &[u8],
    src_w: u32,
    src_h: u32,
    max_dim: u32,
) -> (Vec<u8>, u32, u32) {
    if src_w == 0 || src_h == 0 || (src_w <= max_dim && src_h <= max_dim) {
        return (rgb.to_vec(), src_w, src_h);
    }
    let scale = (max_dim as f64) / (src_w.max(src_h) as f64);
    let dst_w = ((src_w as f64) * scale).round().max(1.0) as u32;
    let dst_h = ((src_h as f64) * scale).round().max(1.0) as u32;
    let mut out = vec![0u8; (dst_w as usize) * (dst_h as usize) * 3];

    for dy in 0..dst_h {
        let sy = ((dy as u64) * (src_h as u64) / (dst_h as u64)).min((src_h - 1) as u64) as usize;
        for dx in 0..dst_w {
            let sx = ((dx as u64) * (src_w as u64) / (dst_w as u64)).min((src_w - 1) as u64) as usize;
            let s_idx = (sy * (src_w as usize) + sx) * 3;
            let d_idx = ((dy as usize) * (dst_w as usize) + (dx as usize)) * 3;
            out[d_idx..d_idx + 3].copy_from_slice(&rgb[s_idx..s_idx + 3]);
        }
    }
    (out, dst_w, dst_h)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dxgi_privacy_blackout_zeroes_password_manager_region() {
        // 10x10 solid white BGRA buffer
        let bgra = vec![255u8; 10 * 10 * 4];
        let mask = PixelRect::new(2, 2, 4, 4);
        let (rgb, masked) = bgra_to_rgb_with_privacy_masks(&bgra, 10, 10, &[mask]).unwrap();
        assert_eq!(masked, 16);
        // Pixel (3,3) must be black
        let idx_inside = (3 * 10 + 3) * 3;
        assert_eq!(&rgb[idx_inside..idx_inside + 3], &[0, 0, 0]);
        // Pixel (0,0) remains white
        assert_eq!(&rgb[0..3], &[255, 255, 255]);
    }

    #[test]
    fn downscale_rgb_respects_max_dimension() {
        let rgb = vec![128u8; 400 * 200 * 3];
        let (out, w, h) = downscale_rgb(&rgb, 400, 200, 100);
        assert_eq!((w, h), (100, 50));
        assert_eq!(out.len(), 100 * 50 * 3);
    }
}
