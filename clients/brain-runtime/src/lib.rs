//! Native Rust Canopy Brain runtime (`canopy-brain-runtime`):
//! - `budget`: Multi-provider token pricing table & hard BudgetGuard USD enforcer
//! - `telemetry`: 6-clock latency histogram (p50/p95/max) & NDJSON export
//! - `router`: Cloud-to-local failover chain with circuit breaker cooldowns
//! - `session_engine`: End-to-end gated session coordinator combining PolicyGate, DSL parser, and HMAC permits

pub mod budget;
pub mod router;
pub mod session_engine;
pub mod telemetry;
