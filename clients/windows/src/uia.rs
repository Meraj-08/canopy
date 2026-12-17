//! Windows UI Automation (UIA) element normalizer and Background-mode control pattern router.

use canopy_protocol::{AxNode, DisplayGeometry, NormRect};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum UiaPattern {
    Invoke,
    Value,
    Toggle,
    Scroll,
    SelectionItem,
}

#[derive(Debug, Clone)]
pub struct RawUiaElement {
    pub runtime_id: String,
    pub control_type: String,
    pub name: String,
    pub value: Option<String>,
    pub left: i32,
    pub top: i32,
    pub right: i32,
    pub bottom: i32,
    pub is_password: bool,
    pub is_enabled: bool,
    pub process_name: String,
    pub supported_patterns: Vec<UiaPattern>,
}

impl RawUiaElement {
    /// Converts a raw Win32 UIA element into a normalized, privacy-scrubbed `AxNode`.
    pub fn to_ax_node(&self, display: &DisplayGeometry) -> AxNode {
        let w = (display.width.max(1)) as f64;
        let h = (display.height.max(1)) as f64;
        let nx = ((self.left - display.x) as f64) / w;
        let ny = ((self.top - display.y) as f64) / h;
        let nw = ((self.right - self.left).max(0) as f64) / w;
        let nh = ((self.bottom - self.top).max(0) as f64) / h;
        let is_secure = self.is_password
            || self.name.to_ascii_lowercase().contains("password")
            || self.control_type.eq_ignore_ascii_case("PasswordBox");

        AxNode {
            id: self.runtime_id.clone(),
            role: self.control_type.clone(),
            name: self.name.clone(),
            value: if is_secure { None } else { self.value.clone() },
            bounds: NormRect::new(nx, ny, nw, nh),
            is_secure,
            is_enabled: self.is_enabled,
            app_id: self.process_name.clone(),
        }
    }

    pub fn supports(&self, pattern: UiaPattern) -> bool {
        self.supported_patterns.contains(&pattern)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn uia_password_element_never_exposes_value() {
        let display = DisplayGeometry {
            id: "DISPLAY1".into(),
            x: 0,
            y: 0,
            width: 1920,
            height: 1080,
            scale_factor: 1.5,
            is_primary: true,
        };
        let raw = RawUiaElement {
            runtime_id: "42.199".into(),
            control_type: "Edit".into(),
            name: "Account Password".into(),
            value: Some("super-secret-123".into()),
            left: 960,
            top: 540,
            right: 1152,
            bottom: 594,
            is_password: true,
            is_enabled: true,
            process_name: "msedge.exe".into(),
            supported_patterns: vec![UiaPattern::Value],
        };
        let node = raw.to_ax_node(&display);
        assert!(node.is_secure);
        assert_eq!(node.value, None);
        assert!((node.bounds.x - 0.5).abs() < 1e-6);
    }
}
