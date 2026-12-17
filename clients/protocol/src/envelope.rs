//! Protocol v2 client <-> brain envelope builders and decoders.

use crate::json::JsonValue;
use crate::{ExecutionMode, PROTOCOL_VERSION};

#[derive(Debug, Clone, PartialEq)]
pub enum ClientEnvelope {
    Hello {
        platform: String,
        client_version: String,
        capabilities: Vec<String>,
        owner_proof: String,
    },
    SessionStart {
        session_id: String,
        goal: String,
        mode: ExecutionMode,
        max_spend_usd: f64,
    },
    ActionResult {
        action_id: String,
        ok: bool,
        message: String,
        elapsed_ms: u64,
    },
    Cancel {
        reason: String,
    },
    UndoRequest {
        action_id: String,
    },
}

impl ClientEnvelope {
    pub fn to_json(&self) -> JsonValue {
        match self {
            ClientEnvelope::Hello {
                platform,
                client_version,
                capabilities,
                owner_proof,
            } => JsonValue::obj(vec![
                ("protocol_version", JsonValue::Number(PROTOCOL_VERSION as f64)),
                ("type", JsonValue::String("hello".into())),
                ("platform", JsonValue::String(platform.clone())),
                ("client_version", JsonValue::String(client_version.clone())),
                (
                    "capabilities",
                    JsonValue::Array(
                        capabilities
                            .iter()
                            .map(|c| JsonValue::String(c.clone()))
                            .collect(),
                    ),
                ),
                ("owner_proof", JsonValue::String(owner_proof.clone())),
            ]),
            ClientEnvelope::SessionStart {
                session_id,
                goal,
                mode,
                max_spend_usd,
            } => JsonValue::obj(vec![
                ("protocol_version", JsonValue::Number(PROTOCOL_VERSION as f64)),
                ("type", JsonValue::String("session.start".into())),
                ("session_id", JsonValue::String(session_id.clone())),
                ("goal", JsonValue::String(goal.clone())),
                ("mode", JsonValue::String(mode.as_str().into())),
                ("max_spend_usd", JsonValue::Number(*max_spend_usd)),
            ]),
            ClientEnvelope::ActionResult {
                action_id,
                ok,
                message,
                elapsed_ms,
            } => JsonValue::obj(vec![
                ("protocol_version", JsonValue::Number(PROTOCOL_VERSION as f64)),
                ("type", JsonValue::String("action.result".into())),
                ("action_id", JsonValue::String(action_id.clone())),
                ("ok", JsonValue::Bool(*ok)),
                ("message", JsonValue::String(message.clone())),
                ("elapsed_ms", JsonValue::Number(*elapsed_ms as f64)),
            ]),
            ClientEnvelope::Cancel { reason } => JsonValue::obj(vec![
                ("protocol_version", JsonValue::Number(PROTOCOL_VERSION as f64)),
                ("type", JsonValue::String("session.cancel".into())),
                ("reason", JsonValue::String(reason.clone())),
            ]),
            ClientEnvelope::UndoRequest { action_id } => JsonValue::obj(vec![
                ("protocol_version", JsonValue::Number(PROTOCOL_VERSION as f64)),
                ("type", JsonValue::String("action.undo".into())),
                ("action_id", JsonValue::String(action_id.clone())),
            ]),
        }
    }

    pub fn to_wire_string(&self) -> String {
        self.to_json().to_json_string()
    }
}
