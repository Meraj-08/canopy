//! Client-side safety kernel: Double-Esc kill-switch, HMAC PermitReplayGuard,
//! PrivacyFilter (password manager blocking + target-app scoping), BudgetEnforcer, and UndoStack.

use canopy_protocol::crypto::verify_permit;
use canopy_protocol::{BudgetStatus, DispatchPermit, UndoRecord};
use std::collections::HashSet;

/// Triggers an immediate emergency stop when Escape is pressed twice within `window_ms` (default 1000ms).
#[derive(Debug, Clone)]
pub struct DoubleEscKillSwitch {
    window_ms: u64,
    last_esc_ms: Option<u64>,
    pub tripped: bool,
}

impl DoubleEscKillSwitch {
    pub fn new(window_ms: u64) -> Self {
        Self {
            window_ms,
            last_esc_ms: None,
            tripped: false,
        }
    }

    pub fn record_escape(&mut self, now_ms: u64) -> bool {
        if let Some(prev) = self.last_esc_ms {
            if now_ms.saturating_sub(prev) <= self.window_ms {
                self.tripped = true;
                self.last_esc_ms = None;
                return true;
            }
        }
        self.last_esc_ms = Some(now_ms);
        false
    }

    pub fn reset(&mut self) {
        self.last_esc_ms = None;
        self.tripped = false;
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PermitError {
    Expired,
    InvalidSignature,
    ReplayedNonce,
}

/// Verifies every single-use HMAC-SHA256 `DispatchPermit` and blocks nonce replays.
#[derive(Debug, Clone)]
pub struct PermitReplayGuard {
    secret: Vec<u8>,
    consumed_nonces: HashSet<String>,
}

impl PermitReplayGuard {
    pub fn new(secret: Vec<u8>) -> Self {
        Self {
            secret,
            consumed_nonces: HashSet::new(),
        }
    }

    pub fn consume(&mut self, permit: &DispatchPermit, now_ms: u64) -> Result<(), PermitError> {
        if now_ms > permit.expires_at_ms {
            return Err(PermitError::Expired);
        }
        if self.consumed_nonces.contains(&permit.nonce) {
            return Err(PermitError::ReplayedNonce);
        }
        if !verify_permit(&self.secret, permit, now_ms) {
            return Err(PermitError::InvalidSignature);
        }
        self.consumed_nonces.insert(permit.nonce.clone());
        Ok(())
    }
}

/// Blocks screen capture and automation on password managers & enforces optional single-app scoping.
#[derive(Debug, Clone)]
pub struct PrivacyFilter {
    blocked_app_substrings: Vec<String>,
    pub scoped_app_id: Option<String>,
}

impl Default for PrivacyFilter {
    fn default() -> Self {
        Self {
            blocked_app_substrings: vec![
                "1password".into(),
                "bitwarden".into(),
                "keepass".into(),
                "dashlane".into(),
                "lastpass".into(),
                "enpass".into(),
                "protonpass".into(),
                "proton-pass".into(),
                "keychain".into(),
                "seahorse".into(),
                "kwallet".into(),
                "credentialuibroker".into(),
            ],
            scoped_app_id: None,
        }
    }
}

impl PrivacyFilter {
    pub fn is_app_allowed(&self, app_id: &str, window_title: &str) -> Result<(), String> {
        let lower_app = app_id.to_ascii_lowercase();
        let lower_title = window_title.to_ascii_lowercase();
        for blocked in &self.blocked_app_substrings {
            if lower_app.contains(blocked) || lower_title.contains(blocked) {
                return Err(format!("Privacy Shield blocked sensitive app '{}'", app_id));
            }
        }
        if let Some(ref scoped) = self.scoped_app_id {
            if !lower_app.eq_ignore_ascii_case(scoped) {
                return Err(format!(
                    "App '{}' outside scoped target '{}'",
                    app_id, scoped
                ));
            }
        }
        Ok(())
    }
}

/// Client-side BudgetGuard enforcer that refuses new actions once session spend reaches cap.
#[derive(Debug, Clone)]
pub struct BudgetEnforcer {
    pub status: BudgetStatus,
}

impl BudgetEnforcer {
    pub fn new(limit_usd: f64) -> Self {
        Self {
            status: BudgetStatus {
                spent_usd: 0.0,
                limit_usd,
            },
        }
    }

    pub fn update_spend(&mut self, spent_usd: f64) {
        self.status.spent_usd = spent_usd.max(0.0);
    }

    pub fn check_allowed(&self) -> Result<(), String> {
        if self.status.is_exceeded() {
            Err(format!(
                "BudgetGuard cap reached (${:.4} / ${:.2})",
                self.status.spent_usd, self.status.limit_usd
            ))
        } else {
            Ok(())
        }
    }
}

/// Bounded undo stack tracking reversible actions per session.
#[derive(Debug, Clone)]
pub struct UndoStack {
    entries: Vec<UndoRecord>,
    max_entries: usize,
}

impl UndoStack {
    pub fn new(max_entries: usize) -> Self {
        Self {
            entries: Vec::new(),
            max_entries: max_entries.max(1),
        }
    }

    pub fn push(&mut self, record: UndoRecord) {
        self.entries.push(record);
        while self.entries.len() > self.max_entries {
            self.entries.remove(0);
        }
    }

    pub fn pop(&mut self) -> Option<UndoRecord> {
        self.entries.pop()
    }

    pub fn len(&self) -> usize {
        self.entries.len()
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use canopy_protocol::crypto::sign_permit;

    #[test]
    fn double_esc_trips_within_window_only() {
        let mut ks = DoubleEscKillSwitch::new(1000);
        assert!(!ks.record_escape(1000));
        assert!(!ks.record_escape(2500)); // > 1000ms gap
        assert!(ks.record_escape(3100));  // 600ms gap -> trips
        assert!(ks.tripped);
    }

    #[test]
    fn permit_replay_guard_enforces_single_use() {
        let secret = b"secret-key".to_vec();
        let mut guard = PermitReplayGuard::new(secret.clone());
        let mut permit = DispatchPermit {
            permit_id: "p1".into(),
            action_id: "a1".into(),
            nonce: "n1".into(),
            issued_at_ms: 100,
            expires_at_ms: 5000,
            signature_hex: String::new(),
        };
        permit.signature_hex = sign_permit(&secret, &permit);
        assert_eq!(guard.consume(&permit, 1000), Ok(()));
        assert_eq!(guard.consume(&permit, 1001), Err(PermitError::ReplayedNonce));
    }

    #[test]
    fn privacy_filter_blocks_password_managers_and_scopes_app() {
        let mut filter = PrivacyFilter::default();
        assert!(filter.is_app_allowed("1Password.exe", "Vault").is_err());
        assert!(filter.is_app_allowed("keepassxc", "Database").is_err());
        assert!(filter.is_app_allowed("firefox", "Docs").is_ok());

        filter.scoped_app_id = Some("code".into());
        assert!(filter.is_app_allowed("firefox", "Docs").is_err());
        assert!(filter.is_app_allowed("code", "main.rs").is_ok());
    }
}
