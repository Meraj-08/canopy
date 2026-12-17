//! `org.freedesktop.portal.ScreenCast` & `org.freedesktop.portal.RemoteDesktop` D-Bus session
//! state machine for Wayland (GNOME Mutter, KDE KWin, Sway/Hyprland/wlroots).

pub const PORTAL_BUS_NAME: &str = "org.freedesktop.portal.Desktop";
pub const PORTAL_OBJECT_PATH: &str = "/org/freedesktop/portal/desktop";
pub const IFACE_SCREENCAST: &str = "org.freedesktop.portal.ScreenCast";
pub const IFACE_REMOTEDESKTOP: &str = "org.freedesktop.portal.RemoteDesktop";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PortalState {
    Disconnected,
    SessionCreated,
    SourcesSelected,
    Started,
    Closed,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PipeWireStreamInfo {
    pub node_id: u32,
    pub width: u32,
    pub height: u32,
    pub source_type: u32, // 1 = MONITOR, 2 = WINDOW
}

#[derive(Debug, Clone)]
pub struct WaylandPortalSession {
    pub state: PortalState,
    pub session_handle: Option<String>,
    pub restore_token: Option<String>,
    pub persist_mode: u32, // 2 = persist until explicitly revoked
    pub streams: Vec<PipeWireStreamInfo>,
    pub remote_input_authorized: bool,
}

impl Default for WaylandPortalSession {
    fn default() -> Self {
        Self {
            state: PortalState::Disconnected,
            session_handle: None,
            restore_token: None,
            persist_mode: 2,
            streams: Vec::new(),
            remote_input_authorized: false,
        }
    }
}

impl WaylandPortalSession {
    pub fn on_session_created(&mut self, handle: String) -> Result<(), String> {
        if self.state != PortalState::Disconnected {
            return Err(format!("Invalid transition from {:?} to SessionCreated", self.state));
        }
        self.session_handle = Some(handle);
        self.state = PortalState::SessionCreated;
        Ok(())
    }

    pub fn on_sources_selected(&mut self, with_remote_input: bool) -> Result<(), String> {
        if self.state != PortalState::SessionCreated {
            return Err(format!("Invalid transition from {:?} to SourcesSelected", self.state));
        }
        self.remote_input_authorized = with_remote_input;
        self.state = PortalState::SourcesSelected;
        Ok(())
    }

    pub fn on_started(
        &mut self,
        streams: Vec<PipeWireStreamInfo>,
        new_restore_token: Option<String>,
    ) -> Result<(), String> {
        if self.state != PortalState::SourcesSelected {
            return Err(format!("Invalid transition from {:?} to Started", self.state));
        }
        if streams.is_empty() {
            return Err("Portal started with zero PipeWire streams".into());
        }
        self.streams = streams;
        if let Some(tok) = new_restore_token {
            if !tok.is_empty() {
                self.restore_token = Some(tok);
            }
        }
        self.state = PortalState::Started;
        Ok(())
    }

    pub fn close(&mut self) {
        self.streams.clear();
        self.remote_input_authorized = false;
        self.state = PortalState::Closed;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn portal_lifecycle_enforces_ordered_transitions_and_saves_restore_token() {
        let mut sess = WaylandPortalSession::default();
        assert!(sess.on_sources_selected(true).is_err());

        sess.on_session_created("/org/freedesktop/portal/desktop/session/1_42/canopy".into())
            .unwrap();
        sess.on_sources_selected(true).unwrap();
        sess.on_started(
            vec![PipeWireStreamInfo {
                node_id: 77,
                width: 2560,
                height: 1440,
                source_type: 1,
            }],
            Some("restore-tok-xyz".into()),
        )
        .unwrap();

        assert_eq!(sess.state, PortalState::Started);
        assert_eq!(sess.restore_token.as_deref(), Some("restore-tok-xyz"));
        assert!(sess.remote_input_authorized);
        sess.close();
        assert_eq!(sess.state, PortalState::Closed);
    }
}
