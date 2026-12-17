//! Multi-provider token pricing ledger and hard BudgetGuard USD enforcer.

use canopy_protocol::BudgetStatus;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ModelPricing {
    pub input_per_million_usd: f64,
    pub output_per_million_usd: f64,
}

impl ModelPricing {
    /// Returns published per-million-token pricing; local models (Ollama/LM Studio/MLX) are $0.00.
    pub fn for_model(provider: &str, model: &str) -> Self {
        let p = provider.to_ascii_lowercase();
        let m = model.to_ascii_lowercase();
        if matches!(p.as_str(), "ollama" | "lmstudio" | "mlx" | "fake" | "local") {
            return Self {
                input_per_million_usd: 0.0,
                output_per_million_usd: 0.0,
            };
        }
        if m.contains("gemini-2.5-flash") || m.contains("gemini-2.0-flash") {
            return Self {
                input_per_million_usd: 0.15,
                output_per_million_usd: 0.60,
            };
        }
        if m.contains("gemini-2.5-pro") {
            return Self {
                input_per_million_usd: 1.25,
                output_per_million_usd: 10.00,
            };
        }
        if m.contains("gpt-4o-mini") || m.contains("gpt-4.1-mini") {
            return Self {
                input_per_million_usd: 0.15,
                output_per_million_usd: 0.60,
            };
        }
        if m.contains("gpt-4o") || m.contains("gpt-4.1") {
            return Self {
                input_per_million_usd: 2.50,
                output_per_million_usd: 10.00,
            };
        }
        if m.contains("claude-sonnet") || m.contains("claude-3-7") {
            return Self {
                input_per_million_usd: 3.00,
                output_per_million_usd: 15.00,
            };
        }
        if m.contains("claude-haiku") {
            return Self {
                input_per_million_usd: 0.80,
                output_per_million_usd: 4.00,
            };
        }
        // Conservative default fallback
        Self {
            input_per_million_usd: 1.00,
            output_per_million_usd: 4.00,
        }
    }

    pub fn compute_cost_usd(&self, input_tokens: u64, output_tokens: u64) -> f64 {
        let in_cost = (input_tokens as f64 / 1_000_000.0) * self.input_per_million_usd;
        let out_cost = (output_tokens as f64 / 1_000_000.0) * self.output_per_million_usd;
        in_cost + out_cost
    }
}

#[derive(Debug, Clone)]
pub struct UsageEntry {
    pub provider: String,
    pub model: String,
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub cost_usd: f64,
    pub timestamp_ms: u64,
}

#[derive(Debug, Clone)]
pub struct BudgetLedger {
    pub limit_usd: f64,
    pub total_input_tokens: u64,
    pub total_output_tokens: u64,
    pub total_spent_usd: f64,
    pub entries: Vec<UsageEntry>,
}

impl BudgetLedger {
    pub fn new(limit_usd: f64) -> Self {
        Self {
            limit_usd: limit_usd.max(0.0),
            total_input_tokens: 0,
            total_output_tokens: 0,
            total_spent_usd: 0.0,
            entries: Vec::new(),
        }
    }

    pub fn record_call(
        &mut self,
        provider: &str,
        model: &str,
        input_tokens: u64,
        output_tokens: u64,
        timestamp_ms: u64,
    ) -> Result<BudgetStatus, String> {
        let pricing = ModelPricing::for_model(provider, model);
        let cost = pricing.compute_cost_usd(input_tokens, output_tokens);
        self.total_input_tokens += input_tokens;
        self.total_output_tokens += output_tokens;
        self.total_spent_usd += cost;
        self.entries.push(UsageEntry {
            provider: provider.to_string(),
            model: model.to_string(),
            input_tokens,
            output_tokens,
            cost_usd: cost,
            timestamp_ms,
        });
        let status = self.status();
        if status.is_exceeded() {
            Err(format!(
                "BudgetGuard limit reached: ${:.4} / ${:.2}",
                status.spent_usd, status.limit_usd
            ))
        } else {
            Ok(status)
        }
    }

    pub fn status(&self) -> BudgetStatus {
        BudgetStatus {
            spent_usd: self.total_spent_usd,
            limit_usd: self.limit_usd,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn budget_ledger_tracks_cloud_cost_and_zero_cost_local_models() {
        let mut ledger = BudgetLedger::new(0.50);
        let s1 = ledger
            .record_call("ollama", "qwen2.5-vl", 50_000, 10_000, 100)
            .unwrap();
        assert_eq!(s1.spent_usd, 0.0);

        let s2 = ledger
            .record_call("gemini", "gemini-2.5-flash", 100_000, 20_000, 200)
            .unwrap();
        assert!(s2.spent_usd > 0.02 && s2.spent_usd < 0.05);

        let exceeded = ledger.record_call("openai", "gpt-4o", 200_000, 50_000, 300);
        assert!(exceeded.is_err());
    }
}
