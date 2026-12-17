//! X11 keysym (`XK_*`) and Linux `evdev` (`KEY_*`) dual mapper + emergency held-input tracker.

use std::collections::BTreeSet;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct LinuxKeyMapping {
    pub x11_keysym: u32,
    pub evdev_code: u16,
}

pub fn map_linux_key(name: &str) -> Option<LinuxKeyMapping> {
    let norm = name.trim().to_ascii_lowercase();
    let (keysym, evdev) = match norm.as_str() {
        "ctrl" | "control" => (0xFFE3, 29),       // XK_Control_L, KEY_LEFTCTRL
        "shift" => (0xFFE1, 42),                  // XK_Shift_L, KEY_LEFTSHIFT
        "alt" | "option" => (0xFFE9, 56),         // XK_Alt_L, KEY_LEFTALT
        "super" | "meta" | "win" | "cmd" => (0xFFEB, 125), // XK_Super_L, KEY_LEFTMETA
        "enter" | "return" => (0xFF0D, 28),       // XK_Return, KEY_ENTER
        "esc" | "escape" => (0xFF1B, 1),          // XK_Escape, KEY_ESC
        "tab" => (0xFF09, 15),                    // XK_Tab, KEY_TAB
        "space" => (0x0020, 57),                  // XK_space, KEY_SPACE
        "backspace" | "back" => (0xFF08, 14),     // XK_BackSpace, KEY_BACKSPACE
        "delete" | "del" => (0xFFFF, 111),        // XK_Delete, KEY_DELETE
        "left" => (0xFF51, 105),
        "up" => (0xFF52, 103),
        "right" => (0xFF53, 106),
        "down" => (0xFF54, 108),
        "home" => (0xFF50, 102),
        "end" => (0xFF57, 107),
        "pageup" | "pgup" => (0xFF55, 104),
        "pagedown" | "pgdn" => (0xFF56, 109),
        "a" => (0x0061, 30),
        "b" => (0x0062, 48),
        "c" => (0x0063, 46),
        "d" => (0x0064, 32),
        "e" => (0x0065, 18),
        "f" => (0x0066, 33),
        "g" => (0x0067, 34),
        "h" => (0x0068, 35),
        "i" => (0x0069, 23),
        "j" => (0x006A, 36),
        "k" => (0x006B, 37),
        "l" => (0x006C, 38),
        "m" => (0x006D, 50),
        "n" => (0x006E, 49),
        "o" => (0x006F, 24),
        "p" => (0x0070, 25),
        "q" => (0x0071, 16),
        "r" => (0x0072, 19),
        "s" => (0x0073, 31),
        "t" => (0x0074, 20),
        "u" => (0x0075, 22),
        "v" => (0x0076, 47),
        "w" => (0x0077, 17),
        "x" => (0x0078, 45),
        "y" => (0x0079, 21),
        "z" => (0x007A, 44),
        _ => return None,
    };
    Some(LinuxKeyMapping {
        x11_keysym: keysym,
        evdev_code: evdev,
    })
}

pub fn build_linux_chord(keys: &[String]) -> Result<(Vec<LinuxKeyMapping>, Vec<LinuxKeyMapping>), String> {
    if keys.is_empty() {
        return Err("Empty Linux key chord".into());
    }
    let mut down = Vec::with_capacity(keys.len());
    for k in keys {
        let m = map_linux_key(k).ok_or_else(|| format!("Unmapped Linux key '{}'", k))?;
        down.push(m);
    }
    let mut up = down.clone();
    up.reverse();
    Ok((down, up))
}

#[derive(Debug, Default, Clone)]
pub struct HeldLinuxInputs {
    pub held_evdev: BTreeSet<u16>,
    pub held_buttons: BTreeSet<u8>,
}

impl HeldLinuxInputs {
    pub fn key_down(&mut self, evdev: u16) {
        self.held_evdev.insert(evdev);
    }

    pub fn key_up(&mut self, evdev: u16) {
        self.held_evdev.remove(&evdev);
    }

    pub fn release_all(&mut self) -> (Vec<u16>, Vec<u8>) {
        let keys: Vec<u16> = self.held_evdev.iter().copied().collect();
        let btns: Vec<u8> = self.held_buttons.iter().copied().collect();
        self.held_evdev.clear();
        self.held_buttons.clear();
        (keys, btns)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn linux_chord_maps_ctrl_c_to_x11_and_evdev() {
        let (down, up) = build_linux_chord(&["Ctrl".into(), "c".into()]).unwrap();
        assert_eq!(down[0].evdev_code, 29);
        assert_eq!(down[1].x11_keysym, 0x0063);
        assert_eq!(up[0].evdev_code, 46);
    }
}
