//! End-to-end Rust Brain SessionEngine combining:
//! - `PromptInjectionGuard` (quarantines untrusted AX/OCR text)
//! - `canopy-brain-lines` DSL parser
//! - `PolicyGate` (Deny / Confirm / Allow enforcement on every parsed command)
//! - `BudgetLedger` (USD spend cap enforcement)
//! - `ProviderRouter` (cloud -> local failover)
//! - HMAC-SHA256 single-use `DispatchPermit` minting

use crate::budget::BudgetLedger;
use crate::router::ProviderRouter;
use crate::telemetry::{ClockKind, SixClockTelemetry};
use canopy_brain_gate::prompt_injection::quarantine_untrusted_text;
use canopy_brain_gate::{PolicyGate, Verdict};
use canopy_brain_lines::parser::parse_script;
use canopy_brain_lines::LineCommand;
use canopy_protocol::crypto::sign_permit;
use canopy_protocol::{DispatchPermit, ExecutionMode};

#[derive(Debug, Clone, PartialEq)]
pub enum PlannedStep {
    Execute {
        command: LineCommand,
        permit: Option<DispatchPermit>,
    },
    RequireConfirmation {
        command: LineCommand,
        reason: String,
    },
    Blocked {
        command: LineCommand,
        rule_id: String,
        reason: String,
    },
}

pub struct SessionEngine {
    pub session_id: String,
    pub mode: ExecutionMode,
    pub gate: PolicyGate,
    pub budget: BudgetLedger,
    pub router: ProviderRouter,
    pub telemetry: SixClockTelemetry,
    permit_secret: Vec<u8>,
    nonce_seq: u64,
    pub injections_quarantined: usize,
}

impl SessionEngine {
    pub fn new(
        session_id: String,
        mode: ExecutionMode,
        provider_chain: &str,
        max_spend_usd: f64,
        permit_secret: Vec<u8>,
    ) -> Result<Self, String> {
        Ok(Self {
            session_id,
            mode,
            gate: PolicyGate::default(),
            budget: BudgetLedger::new(max_spend_usd),
            router: ProviderRouter::from_chain(provider_chain, false)?,
            telemetry: SixClockTelemetry::default(),
            permit_secret,
            nonce_seq: 0,
            injections_quarantined: 0,
        })
    }

    /// Quarantines untrusted screen OCR / AX text before sending it into model context.
    pub fn ingest_untrusted_screen_text(&mut self, text: &str) -> String {
        let (safe, count) = quarantine_untrusted_text(text);
        self.injections_quarantined += count;
        safe
    }

    fn mint_permit(&mut self, action_id: &str, now_ms: u64) -> DispatchPermit {
        self.nonce_seq += 1;
        let mut permit = DispatchPermit {
            permit_id: format!("{}-p{}", self.session_id, self.nonce_seq),
            action_id: action_id.to_string(),
            nonce: format!("n-{}-{}", now_ms, self.nonce_seq),
            issued_at_ms: now_ms,
            expires_at_ms: now_ms + 15_000,
            signature_hex: String::new(),
        };
        permit.signature_hex = sign_permit(&self.permit_secret, &permit);
        permit
    }

    /// Parses a model-emitted Action-Line DSL script, runs every step through `PolicyGate`,
    /// enforces `ExecutionMode`, and mints single-use HMAC permits for permitted mutating actions.
    pub fn compile_plan(&mut self, dsl_script: &str, now_ms: u64) -> Result<Vec<PlannedStep>, String> {
        if self.budget.status().is_exceeded() {
            return Err("BudgetGuard cap exceeded; refusing to plan further actions".into());
        }
        let commands = parse_script(dsl_script).map_err(|e| e.to_string())?;
        let mut plan = Vec::with_capacity(commands.len());

        for (idx, cmd) in commands.into_iter().enumerate() {
            let verdict = match &cmd {
                LineCommand::TypeText { text } => self.gate.evaluate_text(text),
                LineCommand::AxSetValue { value, .. } => self.gate.evaluate_text(value),
                LineCommand::AxInvoke { target_ref } => {
                    self.gate.evaluate_ui_target("active", target_ref, "Button")
                }
                LineCommand::KeyChord { keys } => {
                    let refs: Vec<&str> = keys.iter().map(|s| s.as_str()).collect();
                    self.gate.evaluate_chord(&refs)
                }
                LineCommand::AskConfirm { prompt } => {
                    plan.push(PlannedStep::RequireConfirmation {
                        command: cmd.clone(),
                        reason: prompt.clone(),
                    });
                    continue;
                }
                _ => canopy_brain_gate::GateDecision::allow(String::new()),
            };

            match verdict.verdict {
                Verdict::Deny => {
                    plan.push(PlannedStep::Blocked {
                        command: cmd,
                        rule_id: verdict.rule_id.unwrap_or_else(|| "POLICY-DENY".into()),
                        reason: verdict.reason,
                    });
                }
                Verdict::Confirm => {
                    plan.push(PlannedStep::RequireConfirmation {
                        command: cmd,
                        reason: verdict.reason,
                    });
                }
                Verdict::Allow => {
                    let needs_permit = matches!(
                        cmd,
                        LineCommand::Click { .. }
                            | LineCommand::Drag { .. }
                            | LineCommand::TypeText { .. }
                            | LineCommand::KeyChord { .. }
                            | LineCommand::AxInvoke { .. }
                            | LineCommand::AxSetValue { .. }
                    );
                    let permit = if needs_permit && self.mode.allows_ax_mutation() {
                        self.telemetry.record(ClockKind::PermitVerify, 0.05);
                        Some(self.mint_permit(&format!("act-{}", idx + 1), now_ms))
                    } else {
                        None
                    };
                    plan.push(PlannedStep::Execute {
                        command: cmd,
                        permit,
                    });
                }
            }
        }
        Ok(plan)
    }
}
