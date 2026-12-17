//! AT-SPI2 D-Bus accessibility element normalizer with `ROLE_PASSWORD_TEXT` secure-field guard.

use canopy_protocol::{AxNode, DisplayGeometry, NormRect};

pub const ATSPI_ROLE_PASSWORD_TEXT: &str = "password text";

#[derive(Debug, Clone)]
pub struct RawAtSpiNode {
    pub dbus_path: String,
    pub role_name: String,
    pub name: String,
    pub text_value: Option<String>,
    pub x: i32,
    pub y: i32,
    pub width: i32,
    pub height: i32,
    pub sensitive: bool,
    pub app_name: String,
    pub actions: Vec<String>,
}

impl RawAtSpiNode {
    pub fn to_ax_node(&self, display: &DisplayGeometry) -> AxNode {
        let dw = (display.width.max(1)) as f64;
        let dh = (display.height.max(1)) as f64;
        let is_secure = self.role_name.eq_ignore_ascii_case(ATSPI_ROLE_PASSWORD_TEXT)
            || self.name.to_ascii_lowercase().contains("password");

        AxNode {
            id: self.dbus_path.clone(),
            role: self.role_name.clone(),
            name: self.name.clone(),
            value: if is_secure { None } else { self.text_value.clone() },
            bounds: NormRect::new(
                ((self.x - display.x) as f64) / dw,
                ((self.y - display.y) as f64) / dh,
                (self.width.max(0) as f64) / dw,
                (self.height.max(0) as f64) / dh,
            ),
            is_secure,
            is_enabled: self.sensitive,
            app_id: self.app_name.clone(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn atspi_password_text_scrubs_value() {
        let display = DisplayGeometry {
            id: "HDMI-1".into(),
            x: 0,
            y: 0,
            width: 1920,
            height: 1080,
            scale_factor: 1.0,
            is_primary: true,
        };
        let node = RawAtSpiNode {
            dbus_path: "/org/a11y/atspi/accessible/42".into(),
            role_name: ATSPI_ROLE_PASSWORD_TEXT.into(),
            name: "Unlock Keyring".into(),
            text_value: Some("my-secret".into()),
            x: 192,
            y: 108,
            width: 384,
            height: 54,
            sensitive: true,
            app_name: "gnome-shell".into(),
            actions: vec!["activate".into()],
        }
        .to_ax_node(&display);

        assert!(node.is_secure);
        assert_eq!(node.value, None);
        assert!((node.bounds.x - 0.1).abs() < 1e-6);
    }
}
