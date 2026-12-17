//! Win32 Virtual-Key (`VK_*`) chord mapper and emergency held-key tracker.

use std::collections::BTreeSet;

pub const VK_BACK: u16 = 0x08;
pub const VK_TAB: u16 = 0x09;
pub const VK_RETURN: u16 = 0x0D;
pub const VK_SHIFT: u16 = 0x10;
pub const VK_CONTROL: u16 = 0x11;
pub const VK_MENU: u16 = 0x12; // Alt
pub const VK_ESCAPE: u16 = 0x1B;
pub const VK_SPACE: u16 = 0x20;
pub const VK_PRIOR: u16 = 0x21; // PageUp
pub const VK_NEXT: u16 = 0x22;  // PageDown
pub const VK_END: u16 = 0x23;
pub const VK_HOME: u16 = 0x24;
pub const VK_LEFT: u16 = 0x25;
pub const VK_UP: u16 = 0x26;
pub const VK_RIGHT: u16 = 0x27;
pub const VK_DOWN: u16 = 0x28;
pub const VK_DELETE: u16 = 0x2E;
pub const VK_LWIN: u16 = 0x5B;
pub const VK_F1: u16 = 0x70;

pub fn map_key_name_to_vk(name: &str) -> Option<u16> {
    let norm = name.trim().to_ascii_lowercase();
    if norm.len() == 1 {
        let b = norm.as_bytes()[0];
        if b.is_ascii_alphanumeric() {
            return Some(b.to_ascii_uppercase() as u16);
        }
    }
    match norm.as_str() {
        "ctrl" | "control" => Some(VK_CONTROL),
        "alt" | "option" | "menu" => Some(VK_MENU),
        "shift" => Some(VK_SHIFT),
        "win" | "super" | "meta" | "cmd" | "command" => Some(VK_LWIN),
        "enter" | "return" => Some(VK_RETURN),
        "esc" | "escape" => Some(VK_ESCAPE),
        "tab" => Some(VK_TAB),
        "space" => Some(VK_SPACE),
        "backspace" | "back" => Some(VK_BACK),
        "delete" | "del" => Some(VK_DELETE),
        "left" => Some(VK_LEFT),
        "right" => Some(VK_RIGHT),
        "up" => Some(VK_UP),
        "down" => Some(VK_DOWN),
        "home" => Some(VK_HOME),
        "end" => Some(VK_END),
        "pageup" | "pgup" => Some(VK_PRIOR),
        "pagedown" | "pgdn" => Some(VK_NEXT),
        f if f.starts_with('f') => {
            let num: u16 = f[1..].parse().ok()?;
            if (1..=12).contains(&num) {
                Some(VK_F1 + (num - 1))
            } else {
                None
            }
        }
        _ => None,
    }
}

/// Parses a chord (e.g. `["Ctrl", "Shift", "P"]`) into ordered Win32 VK down/up sequences.
pub fn build_chord_sequence(keys: &[String]) -> Result<(Vec<u16>, Vec<u16>), String> {
    if keys.is_empty() {
        return Err("Empty key chord".into());
    }
    let mut down = Vec::with_capacity(keys.len());
    for k in keys {
        let vk = map_key_name_to_vk(k)
            .ok_or_else(|| format!("Unmapped Win32 virtual key '{}'", k))?;
        down.push(vk);
    }
    let mut up = down.clone();
    up.reverse();
    Ok((down, up))
}

/// Tracks every currently pressed Win32 VK and mouse button so `Esc x2` never leaves stuck modifiers.
#[derive(Debug, Default, Clone)]
pub struct HeldWinInputs {
    pub held_vks: BTreeSet<u16>,
    pub held_mouse_buttons: BTreeSet<u8>,
}

impl HeldWinInputs {
    pub fn key_down(&mut self, vk: u16) {
        self.held_vks.insert(vk);
    }

    pub fn key_up(&mut self, vk: u16) {
        self.held_vks.remove(&vk);
    }

    pub fn mouse_down(&mut self, button: u8) {
        self.held_mouse_buttons.insert(button);
    }

    pub fn release_all(&mut self) -> (Vec<u16>, Vec<u8>) {
        let vks: Vec<u16> = self.held_vks.iter().copied().collect();
        let btns: Vec<u8> = self.held_mouse_buttons.iter().copied().collect();
        self.held_vks.clear();
        self.held_mouse_buttons.clear();
        (vks, btns)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn win_chord_maps_ctrl_shift_s_and_releases_in_reverse() {
        let (down, up) = build_chord_sequence(&["Ctrl".into(), "Shift".into(), "s".into()]).unwrap();
        assert_eq!(down, vec![VK_CONTROL, VK_SHIFT, b'S' as u16]);
        assert_eq!(up, vec![b'S' as u16, VK_SHIFT, VK_CONTROL]);
    }

    #[test]
    fn held_win_inputs_releases_all_on_emergency_stop() {
        let mut tracker = HeldWinInputs::default();
        tracker.key_down(VK_CONTROL);
        tracker.key_down(VK_SHIFT);
        tracker.mouse_down(1);
        let (vks, btns) = tracker.release_all();
        assert_eq!(vks.len(), 2);
        assert_eq!(btns, vec![1]);
        assert!(tracker.held_vks.is_empty());
    }
}
