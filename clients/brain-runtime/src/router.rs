//! Multi-model failover router with circuit-breaker cooldowns and local-only privacy enforcement.

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProviderSpec {
    pub provider: String,
    pub model: String,
    pub is_local: bool,
}

impl ProviderSpec {
    pub fn parse(raw: &str) -> Result<Self, String> {
        let trimmed = raw.trim();
        let (provider, model) = trimmed
            .split_once(':')
            .ok_or_else(|| format!("Expected 'provider:model', got '{}'", trimmed))?;
        let p = provider.trim().to_ascii_lowercase();
        let m = model.trim().to_string();
        if p.is_empty() || m.is_empty() {
            return Err(format!("Empty provider or model in '{}'", trimmed));
        }
        let is_local = matches!(p.as_str(), "ollama" | "lmstudio" | "mlx" | "local" | "fake");
        Ok(Self {
            provider: p,
            model: m,
            is_local,
        })
    }

    pub fn parse_chain(chain: &str) -> Result<Vec<Self>, String> {
        let mut out = Vec::new();
        for part in chain.split(',') {
            if !part.trim().is_empty() {
                out.push(Self::parse(part)?);
            }
        }
        if out.is_empty() {
            return Err("Provider chain cannot be empty".into());
        }
        Ok(out)
    }
}

#[derive(Debug, Clone)]
struct CircuitState {
    consecutive_failures: u32,
    cooldown_until_ms: u64,
}

#[derive(Debug, Clone)]
pub struct ProviderRouter {
    chain: Vec<ProviderSpec>,
    circuits: Vec<CircuitState>,
    pub local_only: bool,
    pub failure_threshold: u32,
    pub cooldown_ms: u64,
}

impl ProviderRouter {
    pub fn from_chain(chain_str: &str, local_only: bool) -> Result<Self, String> {
        let chain = ProviderSpec::parse_chain(chain_str)?;
        let circuits = vec![
            CircuitState {
                consecutive_failures: 0,
                cooldown_until_ms: 0,
            };
            chain.len()
        ];
        Ok(Self {
            chain,
            circuits,
            local_only,
            failure_threshold: 2,
            cooldown_ms: 30_000,
        })
    }

    /// Selects the highest-priority healthy provider respecting `local_only` and circuit cooldowns.
    pub fn select(&self, now_ms: u64) -> Option<(usize, &ProviderSpec)> {
        for (idx, spec) in self.chain.iter().enumerate() {
            if self.local_only && !spec.is_local {
                continue;
            }
            if now_ms >= self.circuits[idx].cooldown_until_ms {
                return Some((idx, spec));
            }
        }
        None
    }

    pub fn record_success(&mut self, idx: usize) {
        if let Some(c) = self.circuits.get_mut(idx) {
            c.consecutive_failures = 0;
            c.cooldown_until_ms = 0;
        }
    }

    pub fn record_failure(&mut self, idx: usize, now_ms: u64) {
        if let Some(c) = self.circuits.get_mut(idx) {
            c.consecutive_failures += 1;
            if c.consecutive_failures >= self.failure_threshold {
                c.cooldown_until_ms = now_ms + self.cooldown_ms;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn router_fails_over_on_circuit_break_and_respects_local_only() {
        let mut router = ProviderRouter::from_chain(
            "gemini:gemini-2.5-flash,anthropic:claude-sonnet-4,ollama:qwen2.5-vl",
            false,
        )
        .unwrap();

        assert_eq!(router.select(1000).unwrap().1.provider, "gemini");
        router.record_failure(0, 1000);
        router.record_failure(0, 1100);
        // Gemini tripped -> fails over to Anthropic
        assert_eq!(router.select(1200).unwrap().1.provider, "anthropic");

        // Local-only mode skips all cloud models immediately
        router.local_only = true;
        assert_eq!(router.select(1200).unwrap().1.provider, "ollama");
    }
}
