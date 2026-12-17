//! 6-Clock latency telemetry engine (capture, frame_gate, stt, llm_ttft, permit_verify, dispatch)
//! with p50/p95/max summaries and NDJSON export.

use std::collections::BTreeMap;

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum ClockKind {
    Capture,
    FrameGate,
    Stt,
    LlmTtft,
    PermitVerify,
    Dispatch,
}

impl ClockKind {
    pub fn as_str(&self) -> &'static str {
        match self {
            ClockKind::Capture => "capture",
            ClockKind::FrameGate => "frame_gate",
            ClockKind::Stt => "stt",
            ClockKind::LlmTtft => "llm_ttft",
            ClockKind::PermitVerify => "permit_verify",
            ClockKind::Dispatch => "dispatch",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ClockPercentiles {
    pub count: usize,
    pub p50_ms: f64,
    pub p95_ms: f64,
    pub max_ms: f64,
}

#[derive(Debug, Default, Clone)]
pub struct SixClockTelemetry {
    samples: BTreeMap<ClockKind, Vec<f64>>,
}

impl SixClockTelemetry {
    pub fn record(&mut self, clock: ClockKind, elapsed_ms: f64) {
        if elapsed_ms.is_finite() && elapsed_ms >= 0.0 {
            self.samples.entry(clock).or_default().push(elapsed_ms);
        }
    }

    pub fn summary(&self, clock: ClockKind) -> Option<ClockPercentiles> {
        let vals = self.samples.get(&clock)?;
        if vals.is_empty() {
            return None;
        }
        let mut sorted = vals.clone();
        sorted.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
        let idx = |pct: f64| -> usize {
            let raw = ((sorted.len() as f64 - 1.0) * pct).round() as usize;
            raw.min(sorted.len() - 1)
        };
        Some(ClockPercentiles {
            count: sorted.len(),
            p50_ms: sorted[idx(0.50)],
            p95_ms: sorted[idx(0.95)],
            max_ms: *sorted.last().unwrap(),
        })
    }

    pub fn to_ndjson(&self) -> String {
        let mut lines = Vec::new();
        for (&clock, vals) in &self.samples {
            if let Some(p) = self.summary(clock) {
                lines.push(format!(
                    "{{\"clock\":\"{}\",\"count\":{},\"p50_ms\":{:.2},\"p95_ms\":{:.2},\"max_ms\":{:.2}}}",
                    clock.as_str(),
                    vals.len(),
                    p.p50_ms,
                    p.p95_ms,
                    p.max_ms
                ));
            }
        }
        lines.join("\n")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn six_clock_computes_percentiles_and_ndjson() {
        let mut t = SixClockTelemetry::default();
        for ms in [10.0, 12.0, 14.0, 20.0, 95.0] {
            t.record(ClockKind::LlmTtft, ms);
        }
        let s = t.summary(ClockKind::LlmTtft).unwrap();
        assert_eq!(s.count, 5);
        assert_eq!(s.p50_ms, 14.0);
        assert_eq!(s.max_ms, 95.0);
        assert!(t.to_ndjson().contains("\"clock\":\"llm_ttft\""));
    }
}
