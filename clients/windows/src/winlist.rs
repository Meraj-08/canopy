//! Top-level Windows z-order enumerator & privacy-mask extractor for DXGI blackout.

use crate::capture_dxgi::PixelRect;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Win32WindowInfo {
    pub hwnd: u64,
    pub pid: u32,
    pub process_name: String,
    pub title: String,
    pub rect: PixelRect,
    pub z_order: usize, // 0 = topmost
    pub is_visible: bool,
    pub is_minimized: bool,
}

const SENSITIVE_PROCESSES: &[&str] = &[
    "1password.exe",
    "bitwarden.exe",
    "keepass.exe",
    "keepassxc.exe",
    "dashlane.exe",
    "enpass.exe",
    "protonpass.exe",
    "credentialuibroker.exe",
];

/// Extracts screen rectangles of all visible, non-minimized password-manager windows
/// so DXGI capture blacks them out before leaving local RAM.
pub fn extract_privacy_blackout_rects(windows: &[Win32WindowInfo]) -> Vec<PixelRect> {
    windows
        .iter()
        .filter(|w| w.is_visible && !w.is_minimized)
        .filter(|w| {
            let p = w.process_name.to_ascii_lowercase();
            let t = w.title.to_ascii_lowercase();
            SENSITIVE_PROCESSES.iter().any(|s| p.contains(s))
                || t.contains("1password")
                || t.contains("bitwarden")
                || t.contains("keepass")
        })
        .map(|w| w.rect)
        .collect()
}

/// Returns the highest (lowest z_order) visible non-minimized window.
pub fn topmost_visible_window(windows: &[Win32WindowInfo]) -> Option<&Win32WindowInfo> {
    windows
        .iter()
        .filter(|w| w.is_visible && !w.is_minimized)
        .min_by_key(|w| w.z_order)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn extracts_visible_password_manager_rects_for_dxgi_blackout() {
        let wins = vec![
            Win32WindowInfo {
                hwnd: 1,
                pid: 100,
                process_name: "code.exe".into(),
                title: "canopy".into(),
                rect: PixelRect::new(0, 0, 1920, 1080),
                z_order: 1,
                is_visible: true,
                is_minimized: false,
            },
            Win32WindowInfo {
                hwnd: 2,
                pid: 200,
                process_name: "1Password.exe".into(),
                title: "Personal Vault".into(),
                rect: PixelRect::new(400, 200, 500, 400),
                z_order: 0,
                is_visible: true,
                is_minimized: false,
            },
        ];
        let masks = extract_privacy_blackout_rects(&wins);
        assert_eq!(masks.len(), 1);
        assert_eq!(masks[0], PixelRect::new(400, 200, 500, 400));
        assert_eq!(topmost_visible_window(&wins).unwrap().hwnd, 2);
    }
}
