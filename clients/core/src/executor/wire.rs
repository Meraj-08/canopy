//! `action.execute` and `action.result`, exactly as the brain and the Mac app
//! speak them. The permit and the proof match `safety.PermitIssuer`.

use canopy_protocol::crypto::{constant_time_eq, hex_encode, hmac_sha256};
use canopy_protocol::json::JsonValue;

const MAX_EXACT_INTEGER: f64 = 9_007_199_254_740_992.0;

#[derive(Debug, Clone, PartialEq, Default)]
pub struct ActionArgs {
    pub text: Option<String>,
    pub value: Option<String>,
    pub keys: Option<String>,
    pub target: Option<String>,
    pub app: Option<String>,
    pub position: Option<String>,
    pub button: Option<String>,
    pub expect: Option<String>,
    pub x: Option<i64>,
    pub y: Option<i64>,
    pub dx: Option<i64>,
    pub dy: Option<i64>,
    pub count: Option<i64>,
    pub ms: Option<i64>,
    pub review: Option<String>,
    pub repeat: Option<(i64, i64)>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct WirePermit {
    pub permit_id: String,
    pub session_id: String,
    pub cmd_id: String,
    pub target_app: String,
    pub frame_seq: i64,
    pub issued_at: f64,
    pub expires_at: f64,
    pub signature: String,
    pub capture_generation: Option<i64>,
    pub window_id: Option<i64>,
    pub display_id: Option<i64>,
    pub display_scale: Option<f64>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct ActionRequest {
    pub cmd_id: String,
    pub kind: String,
    pub element: Option<i64>,
    pub args: ActionArgs,
    pub permit: WirePermit,
    pub action_proof: String,
}

/// What this client observed and is willing to act on.
#[derive(Debug, Clone, Copy)]
pub struct PermitScope<'a> {
    pub owner_token: &'a [u8],
    pub session_id: &'a str,
    pub app_id: &'a str,
    pub capture_generation: u64,
    pub window_id: u64,
    pub now: f64,
}

fn field<'a>(data: &'a JsonValue, key: &str) -> Option<&'a JsonValue> {
    data.get(key).filter(|value| **value != JsonValue::Null)
}

fn string(data: &JsonValue, key: &str) -> Result<Option<String>, String> {
    match field(data, key) {
        None => Ok(None),
        Some(JsonValue::String(text)) => Ok(Some(text.clone())),
        Some(_) => Err(format!("Malformed {key}")),
    }
}

fn integer(data: &JsonValue, key: &str) -> Result<Option<i64>, String> {
    match field(data, key) {
        None => Ok(None),
        Some(JsonValue::Number(n)) if n.fract() == 0.0 && n.abs() < MAX_EXACT_INTEGER => Ok(Some(*n as i64)),
        Some(_) => Err(format!("Malformed {key}")),
    }
}

fn number(data: &JsonValue, key: &str) -> Result<Option<f64>, String> {
    match field(data, key) {
        None => Ok(None),
        Some(JsonValue::Number(n)) if n.is_finite() => Ok(Some(*n)),
        Some(_) => Err(format!("Malformed {key}")),
    }
}

fn required<T>(value: Option<T>, key: &str) -> Result<T, String> {
    value.ok_or_else(|| format!("Missing {key}"))
}

impl ActionRequest {
    pub fn parse(data: &JsonValue) -> Result<Self, String> {
        let args = match field(data, "args") {
            None => ActionArgs::default(),
            Some(args @ JsonValue::Object(_)) => ActionArgs::parse(args)?,
            Some(_) => return Err("Malformed args".into()),
        };
        let permit = field(data, "permit").ok_or("Missing permit")?;
        Ok(Self {
            cmd_id: required(string(data, "cmd_id")?, "cmd_id")?,
            kind: required(string(data, "kind")?, "kind")?,
            element: integer(data, "element")?,
            args,
            permit: WirePermit::parse(permit)?,
            action_proof: required(string(data, "action_proof")?, "action_proof")?,
        })
    }

    /// Match `PermitIssuer.action_proof`. Byte lengths distinguish a missing
    /// argument, an empty one and text that contains separators.
    fn signed_content(&self) -> Vec<u8> {
        let args = &self.args;
        let mut values: Vec<Option<String>> = vec![
            Some(self.permit.signature.clone()),
            Some(self.kind.clone()),
            self.element.map(|n| n.to_string()),
        ];
        for text in [
            &args.text, &args.value, &args.keys, &args.target, &args.app, &args.position, &args.button,
            &args.expect,
        ] {
            values.push(text.clone());
        }
        for number in [args.x, args.y, args.dx, args.dy, args.count, args.ms] {
            values.push(number.map(|n| n.to_string()));
        }
        if let Some(review) = &args.review {
            values.push(Some(review.clone()));
        }
        if let Some((index, total)) = args.repeat {
            values.extend([Some("repeat".to_string()), Some(index.to_string()), Some(total.to_string())]);
        }
        let mut content = b"canopy action\n".to_vec();
        for value in values {
            match value {
                None => content.extend_from_slice(b"-:"),
                Some(text) => {
                    content.extend_from_slice(format!("{}:", text.len()).as_bytes());
                    content.extend_from_slice(text.as_bytes());
                }
            }
        }
        content
    }

    /// Everything except single use, which the engine records after this passes.
    pub fn authorize(&self, scope: &PermitScope<'_>) -> Result<(), &'static str> {
        const REJECTED: &str = "Permit rejected";
        let permit = &self.permit;
        if scope.owner_token.is_empty()
            || scope.session_id.is_empty()
            || self.cmd_id.is_empty()
            || permit.permit_id.is_empty()
            || permit.cmd_id != self.cmd_id
            || permit.session_id != scope.session_id
            || scope.app_id.is_empty()
            || scope.app_id == "*"
            || permit.target_app != scope.app_id
        {
            return Err(REJECTED);
        }
        if permit.issued_at > scope.now + 1.0 || scope.now >= permit.expires_at {
            return Err("Permit expired");
        }
        let signature = hex_encode(&hmac_sha256(scope.owner_token, permit.signed_content().as_bytes()));
        let proof = hex_encode(&hmac_sha256(scope.owner_token, &self.signed_content()));
        if !constant_time_eq(signature.as_bytes(), permit.signature.as_bytes())
            || !constant_time_eq(proof.as_bytes(), self.action_proof.as_bytes())
        {
            return Err(REJECTED);
        }
        // Signed for another observation: the brain planned from an old screen.
        if permit.capture_generation != i64::try_from(scope.capture_generation).ok()
            || permit.window_id != i64::try_from(scope.window_id).ok()
        {
            return Err("Permit is for an earlier observation");
        }
        Ok(())
    }
}

impl ActionArgs {
    fn parse(args: &JsonValue) -> Result<Self, String> {
        let repeat = match (integer(args, "repeat_index")?, integer(args, "repeat_total")?) {
            (None, None) => None,
            (Some(index), Some(total)) => Some((index, total)),
            _ => return Err("Malformed repeat".into()),
        };
        Ok(Self {
            text: string(args, "text")?,
            value: string(args, "value")?,
            keys: string(args, "keys")?,
            target: string(args, "target")?,
            app: string(args, "app")?,
            position: string(args, "position")?,
            button: string(args, "button")?,
            expect: string(args, "expect")?,
            x: integer(args, "x")?,
            y: integer(args, "y")?,
            dx: integer(args, "dx")?,
            dy: integer(args, "dy")?,
            count: integer(args, "count")?,
            ms: integer(args, "ms")?,
            review: string(args, "review")?,
            repeat,
        })
    }
}

impl WirePermit {
    fn parse(data: &JsonValue) -> Result<Self, String> {
        Ok(Self {
            permit_id: required(string(data, "permit_id")?, "permit_id")?,
            session_id: required(string(data, "session_id")?, "session_id")?,
            cmd_id: required(string(data, "cmd_id")?, "permit cmd_id")?,
            target_app: required(string(data, "target_app")?, "target_app")?,
            frame_seq: required(integer(data, "frame_seq")?, "frame_seq")?,
            issued_at: required(number(data, "issued_at")?, "issued_at")?,
            expires_at: required(number(data, "expires_at")?, "expires_at")?,
            signature: required(string(data, "signature")?, "signature")?,
            capture_generation: integer(data, "capture_generation")?,
            window_id: integer(data, "window_id")?,
            display_id: integer(data, "display_id")?,
            display_scale: number(data, "display_scale")?,
        })
    }

    /// Match `PermitIssuer._sign`.
    pub fn signed_content(&self) -> String {
        let mut content = format!(
            "{}|{}|{}|{}|{}|{:.3}",
            self.permit_id, self.session_id, self.cmd_id, self.target_app, self.frame_seq, self.expires_at
        );
        if self.capture_generation.is_some()
            || self.window_id.is_some()
            || self.display_id.is_some()
            || self.display_scale.is_some()
        {
            let part = |value: Option<i64>| value.map(|n| n.to_string()).unwrap_or_default();
            content.push_str(&format!(
                "|{}|{}|{}|{}",
                part(self.capture_generation),
                part(self.window_id),
                part(self.display_id),
                self.display_scale.map(|scale| format!("{scale:.2}")).unwrap_or_default()
            ));
        }
        content
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DispatchCertainty {
    NotSent,
    PossiblySent,
    ObservedEffect,
    /// Accepted once. Whether it did what was wanted is not proven.
    Dispatched,
}

impl DispatchCertainty {
    pub fn wire_name(self) -> &'static str {
        match self {
            DispatchCertainty::NotSent => "not_sent",
            DispatchCertainty::PossiblySent => "possibly_sent",
            DispatchCertainty::ObservedEffect => "observed_effect",
            DispatchCertainty::Dispatched => "dispatched",
        }
    }
}

/// Built only through the constructors, which keep the fields consistent.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ActionResult {
    pub ok: bool,
    pub verified: bool,
    pub message: String,
    pub evidence: String,
    /// The brain may plan again from a fresh observation. Only ever true when
    /// nothing was sent.
    pub retryable: bool,
    pub certainty: DispatchCertainty,
    pub change_observed: bool,
    pub approved: bool,
}

impl ActionResult {
    fn new(ok: bool, verified: bool, message: &str, evidence: &str, certainty: DispatchCertainty) -> Self {
        Self {
            ok,
            verified,
            message: message.into(),
            evidence: evidence.into(),
            retryable: false,
            certainty,
            change_observed: false,
            approved: false,
        }
    }

    pub fn refused(message: &str) -> Self {
        Self::new(false, false, message, "", DispatchCertainty::NotSent)
    }

    pub fn stale(message: &str) -> Self {
        Self { retryable: true, ..Self::refused(message) }
    }

    pub fn uncertain(message: &str) -> Self {
        Self::new(false, false, message, "", DispatchCertainty::PossiblySent)
    }

    pub fn dispatched(evidence: &str, changed: bool) -> Self {
        let result = Self::new(true, false, "Sent, not verified", evidence, DispatchCertainty::Dispatched);
        Self { change_observed: changed, ..result }
    }

    pub fn verified(evidence: &str) -> Self {
        Self::new(true, true, "Verified", evidence, DispatchCertainty::ObservedEffect)
    }

    pub fn inspected(evidence: &str) -> Self {
        Self::new(true, true, "Verified", evidence, DispatchCertainty::NotSent)
    }

    /// The `data` of an `action.result` message.
    pub fn to_json(&self, cmd_id: &str) -> JsonValue {
        let mut entries = vec![
            ("cmd_id", JsonValue::String(cmd_id.into())),
            ("ok", JsonValue::Bool(self.ok)),
            ("verified", JsonValue::Bool(self.verified)),
            ("message", JsonValue::String(self.message.clone())),
            ("evidence", JsonValue::String(self.evidence.clone())),
            ("retryable", JsonValue::Bool(self.retryable)),
            ("partial_change", JsonValue::Bool(false)),
            ("dispatch_certainty", JsonValue::String(self.certainty.wire_name().into())),
        ];
        if self.certainty == DispatchCertainty::Dispatched {
            entries.push(("change_observed", JsonValue::Bool(self.change_observed)));
        }
        if self.approved {
            entries.push(("approved", JsonValue::Bool(true)));
        }
        JsonValue::obj(entries)
    }
}

/// Sign as the brain does. For tests that have no Python.
#[doc(hidden)]
pub fn sign_for_tests(request: &mut ActionRequest, owner_token: &[u8]) {
    request.permit.signature = hex_encode(&hmac_sha256(owner_token, request.permit.signed_content().as_bytes()));
    request.action_proof = hex_encode(&hmac_sha256(owner_token, &request.signed_content()));
}
