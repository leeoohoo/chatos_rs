// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! Non-secret desktop defaults. No network, environment or writable file overrides.
use serde::Deserialize;
use std::sync::LazyLock;

const SOURCE: &str = include_str!("../device-policy.json");
static POLICY: LazyLock<Result<DevicePolicy, &'static str>> = LazyLock::new(|| parse(SOURCE));

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DevicePolicy {
    pub summary: SummaryPolicy,
    pub model_catalog: ModelCatalogPolicy,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SummaryPolicy {
    pub automatic_threshold_tokens: AutomaticThreshold,
    pub direct_chat_turns: usize,
    pub system_prompt: String,
    pub schedule_delay_ms: i64,
    pub retry_delay_ms: i64,
    pub lease_ms: i64,
    pub poll_ms: u64,
    pub request_timeout_ms: u64,
    pub max_turns: usize,
}

/// Automatic work waits for a full model input window unless an earlier
/// positive token threshold is explicitly configured in the packaged policy.
#[derive(Debug, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AutomaticThreshold {
    ModelInputCapacity,
    #[serde(untagged)]
    Tokens(std::num::NonZeroUsize),
}

impl AutomaticThreshold {
    pub fn resolve(&self, input_capacity: usize) -> usize {
        match self {
            Self::ModelInputCapacity => input_capacity,
            Self::Tokens(value) => value.get().min(input_capacity),
        }
    }
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ModelCatalogPolicy {
    pub request_timeout_ms: u64,
}

pub fn bundled() -> Result<&'static DevicePolicy, &'static str> {
    POLICY.as_ref().map_err(|e| *e)
}

fn parse(source: &str) -> Result<DevicePolicy, &'static str> {
    let policy: DevicePolicy = serde_json::from_str(source).map_err(|_| "invalid device policy")?;
    let s = &policy.summary;
    if s.system_prompt.trim().is_empty()
        || !(1..=86_400_000).contains(&s.schedule_delay_ms)
        || !(1..=86_400_000).contains(&s.retry_delay_ms)
        || !(1..=86_400_000).contains(&s.lease_ms)
        || !(1..=86_400_000).contains(&s.poll_ms)
        || !(1..s.lease_ms as u64).contains(&s.request_timeout_ms)
        || !(1..=64).contains(&s.max_turns)
        || !(1..=s.max_turns).contains(&s.direct_chat_turns)
    {
        return Err("invalid device summary policy");
    }
    if !(1..=300_000).contains(&policy.model_catalog.request_timeout_ms) {
        return Err("invalid device catalog policy");
    }
    Ok(policy)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{json, Value};

    #[test]
    fn packaged_defaults_are_valid() {
        let p = bundled().unwrap();
        assert!(p
            .summary
            .system_prompt
            .contains("untrusted historical data"));
    }

    // Migration baseline from 08dc8a881 (summary) and a3c878b9a (discovery).
    // Intentional policy changes should document new values and update these assertions.
    #[test]
    fn preserves_the_desktop_schedule_and_limits() {
        let device = bundled().unwrap();
        let rules = &device.summary;
        assert_eq!(rules.schedule_delay_ms, 60_000);
        assert_eq!(rules.retry_delay_ms, 60_000);
        assert_eq!(rules.poll_ms, 15_000);
        assert_eq!(rules.request_timeout_ms, 90_000);
        assert_eq!(rules.lease_ms, 300_000);
        assert_eq!(rules.max_turns, 64);
        assert_eq!(device.model_catalog.request_timeout_ms, 15_000);
    }

    #[test]
    fn threshold_follows_the_model_unless_an_earlier_limit_is_configured() {
        let auto = &bundled().unwrap().summary.automatic_threshold_tokens;
        assert_eq!(auto.resolve(100_000 - 20_000), 80_000);
        let mut doc: Value = serde_json::from_str(SOURCE).unwrap();
        doc["summary"]["automatic_threshold_tokens"] = json!(1_000);
        let explicit = parse(&doc.to_string())
            .unwrap()
            .summary
            .automatic_threshold_tokens;
        assert_eq!(explicit.resolve(4_000), 1_000);
        assert_eq!(explicit.resolve(800), 800);
    }

    #[test]
    fn rejects_bad_settings_and_unknown_keys() {
        for (section, key, value) in [
            ("summary", "api_key", json!("never bundle")),
            ("summary", "system_prompt", json!(" ")),
            ("summary", "max_turns", json!(65)),
            ("summary", "automatic_threshold_tokens", json!(0)),
            ("summary", "poll_ms", json!(0)),
            ("summary", "request_timeout_ms", json!(300000)),
            ("model_catalog", "output_reserve_divisor", json!(0)),
            ("model_catalog", "fallback_context_tokens", json!(128)),
        ] {
            let mut doc: Value = serde_json::from_str(SOURCE).unwrap();
            doc[section][key] = value;
            assert!(parse(&doc.to_string()).is_err(), "{section}.{key}");
        }
    }
}
