//! Low-level Windows input hook state machine (`WH_KEYBOARD_LL` + `WH_MOUSE_LL`).
//! Detects:
//! 1. Double-Escape emergency kill-switch (`VK_ESCAPE` x2 within 1000ms)
//! 2. Human physical mouse/keyboard takeover (ignores Canopy's own `LLMHF_INJECTED` events
//!    and immediately yields control back to the human when real hardware input arrives).

use crate::win_keys::VK_ESCAPE;

pub const LLMHF_INJECTED: u32 = 0x0000_0001;
pub const LLKHF_INJECTED: u32 = 0x0000_0010;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HookSignal {
    None,
    HumanTakeover { reason: &'static str },
    EmergencyStopDoubleEsc,
}

#[derive(Debug, Clone)]
pub struct Win32HookMonitor {
    esc_window_ms: u64,
    last_esc_ms: Option<u64>,
    last_mouse_pos: Option<(i32, i32)>,
    takeover_distance_px: i32,
    pub agent_driving: bool,
}

impl Default for Win32HookMonitor {
    fn default() -> Self {
        Self {
            esc_window_ms: 1000,
            last_esc_ms: None,
            last_mouse_pos: None,
            takeover_distance_px: 28,
            agent_driving: false,
        }
    }
}

impl Win32HookMonitor {
    pub fn on_key_down(&mut self, vk: u16, flags: u32, now_ms: u64) -> HookSignal {
        let is_injected = (flags & LLKHF_INJECTED) != 0;
        if is_injected {
            return HookSignal::None;
        }
        if vk == VK_ESCAPE {
            if let Some(prev) = self.last_esc_ms {
                if now_ms.saturating_sub(prev) <= self.esc_window_ms {
                    self.last_esc_ms = None;
                    self.agent_driving = false;
                    return HookSignal::EmergencyStopDoubleEsc;
                }
            }
            self.last_esc_ms = Some(now_ms);
            return HookSignal::None;
        }
        if self.agent_driving {
            self.agent_driving = false;
            return HookSignal::HumanTakeover {
                reason: "physical keyboard pressed during Drive mode",
            };
        }
        HookSignal::None
    }

    pub fn on_mouse_move(&mut self, x: i32, y: i32, flags: u32) -> HookSignal {
        let is_injected = (flags & LLMHF_INJECTED) != 0;
        if is_injected {
            self.last_mouse_pos = Some((x, y));
            return HookSignal::None;
        }
        if let Some((px, py)) = self.last_mouse_pos {
            let dist_sq = (x - px).saturating_mul(x - px) + (y - py).saturating_mul(y - py);
            let thresh_sq = self.takeover_distance_px * self.takeover_distance_px;
            self.last_mouse_pos = Some((x, y));
            if self.agent_driving && dist_sq >= thresh_sq {
                self.agent_driving = false;
                return HookSignal::HumanTakeover {
                    reason: "human moved physical mouse during Drive mode",
                };
            }
        } else {
            self.last_mouse_pos = Some((x, y));
        }
        HookSignal::None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hook_monitor_ignores_injected_events_and_yields_to_human_mouse() {
        let mut mon = Win32HookMonitor::default();
        mon.agent_driving = true;
        // Agent's own injected move should NOT trigger takeover
        assert_eq!(mon.on_mouse_move(100, 100, LLMHF_INJECTED), HookSignal::None);
        assert_eq!(mon.on_mouse_move(300, 300, LLMHF_INJECTED), HookSignal::None);
        // Physical human move > 28px yields immediately
        let sig = mon.on_mouse_move(360, 310, 0);
        assert!(matches!(sig, HookSignal::HumanTakeover { .. }));
        assert!(!mon.agent_driving);
    }

    #[test]
    fn hook_monitor_triggers_double_esc_even_when_not_driving() {
        let mut mon = Win32HookMonitor::default();
        assert_eq!(mon.on_key_down(VK_ESCAPE, 0, 1000), HookSignal::None);
        assert_eq!(
            mon.on_key_down(VK_ESCAPE, 0, 1450),
            HookSignal::EmergencyStopDoubleEsc
        );
    }
}
