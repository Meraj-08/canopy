//! PipeWire / XShm pixel converter with hard privacy-region blackout over password-manager windows
//! and AT-SPI2 `ROLE_PASSWORD_TEXT` bounding boxes.

use canopy_protocol::NormRect;

/// Converts PipeWire/XShm BGRx/BGRA pixels into tightly-packed RGB24, zeroing out all
/// normalized `secure_regions` directly in the pixel buffer before egress.
pub fn bgrx_to_rgb_scrubbed(
    bgrx: &[u8],
    width: u32,
    height: u32,
    secure_regions: &[NormRect],
) -> Result<(Vec<u8>, usize), String> {
    let expected = (width as usize) * (height as usize) * 4;
    if bgrx.len() < expected {
        return Err(format!("BGRx buffer too short: {} < {}", bgrx.len(), expected));
    }
    let mut rgb = vec![0u8; (width as usize) * (height as usize) * 3];
    for i in 0..(width as usize * height as usize) {
        let s = i * 4;
        let d = i * 3;
        rgb[d] = bgrx[s + 2];
        rgb[d + 1] = bgrx[s + 1];
        rgb[d + 2] = bgrx[s];
    }

    let mut scrubbed_px = 0usize;
    for r in secure_regions {
        let x0 = ((r.x * width as f64).floor() as usize).min(width as usize);
        let y0 = ((r.y * height as f64).floor() as usize).min(height as usize);
        let x1 = (((r.x + r.width) * width as f64).ceil() as usize).min(width as usize);
        let y1 = (((r.y + r.height) * height as f64).ceil() as usize).min(height as usize);
        for py in y0..y1 {
            let start = (py * width as usize + x0) * 3;
            let end = (py * width as usize + x1) * 3;
            for b in &mut rgb[start..end] {
                *b = 0;
            }
            scrubbed_px += x1.saturating_sub(x0);
        }
    }
    Ok((rgb, scrubbed_px))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn linux_pixel_pipeline_blacks_out_atspi_password_box() {
        let bgrx = vec![200u8; 20 * 20 * 4];
        let secure = NormRect::new(0.25, 0.25, 0.5, 0.25);
        let (rgb, count) = bgrx_to_rgb_scrubbed(&bgrx, 20, 20, &[secure]).unwrap();
        assert_eq!(count, 10 * 5);
        let inside = (6 * 20 + 6) * 3;
        assert_eq!(&rgb[inside..inside + 3], &[0, 0, 0]);
        assert_eq!(&rgb[0..3], &[200, 200, 200]);
    }
}
