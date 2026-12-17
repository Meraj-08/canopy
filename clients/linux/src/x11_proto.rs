//! X11 / XRandR multi-monitor geometry parser and human takeover detector.

use canopy_protocol::DisplayGeometry;

/// Parses `xrandr --query` connected output lines (e.g. `eDP-1 connected primary 1920x1080+0+0`)
/// into normalized `DisplayGeometry` entries.
pub fn parse_xrandr_outputs(output: &str) -> Vec<DisplayGeometry> {
    let mut displays = Vec::new();
    for line in output.lines() {
        let tokens: Vec<&str> = line.split_whitespace().collect();
        if tokens.len() < 3 || tokens[1] != "connected" {
            continue;
        }
        let id = tokens[0].to_string();
        let is_primary = tokens.iter().any(|&t| t == "primary");
        // Find geometry token `WxH+X+Y`
        for &tok in &tokens[2..] {
            if let Some((w, h, x, y)) = parse_geom_token(tok) {
                displays.push(DisplayGeometry {
                    id,
                    x,
                    y,
                    width: w,
                    height: h,
                    scale_factor: 1.0,
                    is_primary,
                });
                break;
            }
        }
    }
    displays
}

fn parse_geom_token(tok: &str) -> Option<(u32, u32, i32, i32)> {
    let x_pos = tok.find('x')?;
    let w: u32 = tok[..x_pos].parse().ok()?;
    let rest = &tok[x_pos + 1..];
    let plus1 = rest.find('+')?;
    let h: u32 = rest[..plus1].parse().ok()?;
    let rest2 = &rest[plus1 + 1..];
    let plus2 = rest2.find('+')?;
    let x: i32 = rest2[..plus2].parse().ok()?;
    let y: i32 = rest2[plus2 + 1..].parse().ok()?;
    Some((w, h, x, y))
}

#[derive(Debug, Clone)]
pub struct LinuxTakeoverMonitor {
    last_pointer: Option<(i32, i32)>,
    threshold_px: i32,
    pub agent_driving: bool,
}

impl Default for LinuxTakeoverMonitor {
    fn default() -> Self {
        Self {
            last_pointer: None,
            threshold_px: 28,
            agent_driving: false,
        }
    }
}

impl LinuxTakeoverMonitor {
    pub fn record_agent_move(&mut self, x: i32, y: i32) {
        self.last_pointer = Some((x, y));
    }

    pub fn on_raw_pointer_event(&mut self, x: i32, y: i32) -> bool {
        if let Some((px, py)) = self.last_pointer {
            let d2 = (x - px) * (x - px) + (y - py) * (y - py);
            self.last_pointer = Some((x, y));
            if self.agent_driving && d2 >= self.threshold_px * self.threshold_px {
                self.agent_driving = false;
                return true;
            }
        } else {
            self.last_pointer = Some((x, y));
        }
        false
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_dual_monitor_xrandr_output() {
        let sample = "\
Screen 0: minimum 320 x 200, current 4480 x 1440
eDP-1 connected primary 1920x1080+0+360 (normal left inverted right) 344mm x 193mm
HDMI-1 connected 2560x1440+1920+0 (normal left inverted right) 597mm x 336mm
DP-1 disconnected (normal left inverted right)
";
        let displays = parse_xrandr_outputs(sample);
        assert_eq!(displays.len(), 2);
        assert!(displays[0].is_primary);
        assert_eq!((displays[0].width, displays[0].height, displays[0].y), (1920, 1080, 360));
        assert_eq!((displays[1].x, displays[1].width, displays[1].height), (1920, 2560, 1440));
    }
}
