//! 16x16 luma grid perceptual diff gate matching Swift `FrameGate.swift` and Python `FrameRing`.
//! Drops static frames to save bandwidth & vision tokens, while guaranteeing periodic heartbeats.

pub const GRID_SIDE: usize = 16;
pub const GRID_CELLS: usize = GRID_SIDE * GRID_SIDE;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FrameDecision {
    SendInitial,
    SendChanged { mean_abs_diff: u32 },
    SendHeartbeat,
    DropStatic { mean_abs_diff: u32 },
}

impl FrameDecision {
    pub fn should_send(&self) -> bool {
        !matches!(self, FrameDecision::DropStatic { .. })
    }
}

/// Computes a 16x16 grayscale signature from an RGB or RGBA buffer.
pub fn compute_luma_grid(pixels: &[u8], width: u32, height: u32, stride_bpp: usize) -> [u8; GRID_CELLS] {
    let mut grid = [0u8; GRID_CELLS];
    if width == 0 || height == 0 || stride_bpp < 3 || pixels.len() < (width as usize * height as usize * stride_bpp) {
        return grid;
    }
    for gy in 0..GRID_SIDE {
        let py = ((gy * height as usize) + (height as usize / (GRID_SIDE * 2))).min(height as usize - 1);
        for gx in 0..GRID_SIDE {
            let px = ((gx * width as usize) + (width as usize / (GRID_SIDE * 2))).min(width as usize - 1);
            let idx = (py * width as usize + px) * stride_bpp;
            let r = pixels[idx] as u32;
            let g = pixels[idx + 1] as u32;
            let b = pixels[idx + 2] as u32;
            // BT.601 integer luma approximation
            grid[gy * GRID_SIDE + gx] = ((77 * r + 150 * g + 29 * b) >> 8) as u8;
        }
    }
    grid
}

#[derive(Debug, Clone)]
pub struct FrameGate {
    last_grid: Option<[u8; GRID_CELLS]>,
    last_sent_ms: u64,
    pub diff_threshold: u32,
    pub heartbeat_interval_ms: u64,
}

impl FrameGate {
    pub fn new(diff_threshold: u32, heartbeat_interval_ms: u64) -> Self {
        Self {
            last_grid: None,
            last_sent_ms: 0,
            diff_threshold,
            heartbeat_interval_ms,
        }
    }

    pub(crate) fn reset_baseline(&mut self) {
        self.last_grid = None;
        self.last_sent_ms = 0;
    }

    pub fn evaluate(&mut self, grid: [u8; GRID_CELLS], now_ms: u64) -> FrameDecision {
        let prev = match self.last_grid {
            None => {
                self.last_grid = Some(grid);
                self.last_sent_ms = now_ms;
                return FrameDecision::SendInitial;
            }
            Some(g) => g,
        };

        let mut total_diff: u32 = 0;
        for i in 0..GRID_CELLS {
            total_diff += (grid[i] as i32 - prev[i] as i32).unsigned_abs();
        }
        let mean_diff = total_diff / (GRID_CELLS as u32);

        if mean_diff >= self.diff_threshold {
            self.last_grid = Some(grid);
            self.last_sent_ms = now_ms;
            FrameDecision::SendChanged {
                mean_abs_diff: mean_diff,
            }
        } else if now_ms.saturating_sub(self.last_sent_ms) >= self.heartbeat_interval_ms {
            self.last_grid = Some(grid);
            self.last_sent_ms = now_ms;
            FrameDecision::SendHeartbeat
        } else {
            FrameDecision::DropStatic {
                mean_abs_diff: mean_diff,
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn frame_gate_drops_static_and_emits_change_and_heartbeat() {
        let mut gate = FrameGate::new(6, 5000);
        let dark = [10u8; GRID_CELLS];
        assert_eq!(gate.evaluate(dark, 1000), FrameDecision::SendInitial);
        assert!(!gate.evaluate(dark, 2000).should_send());
        assert_eq!(gate.evaluate(dark, 6500), FrameDecision::SendHeartbeat);
        let bright = [200u8; GRID_CELLS];
        assert!(matches!(
            gate.evaluate(bright, 7000),
            FrameDecision::SendChanged { mean_abs_diff: 190 }
        ));
    }
}
