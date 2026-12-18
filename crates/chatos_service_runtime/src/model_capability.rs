// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use serde::{Deserialize, Serialize};
use std::collections::HashMap;

pub const MODEL_CAPABILITIES_CONFIG_KEY: &str = "shared.ai.model_capabilities";
pub const MODEL_CAPABILITY_BINDINGS_CONFIG_KEY: &str = "shared.ai.model_capability_bindings";
pub const ACTIVE_MODEL_CAPABILITY_CONFIG_KEY: &str = "shared.ai.active_model_capability_revision";

/// An explicitly published request budget. There is no product or model-name fallback.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PublishedModelCapability {
    pub context_window_tokens: usize,
    pub output_reserve_tokens: usize,
    pub protocol_overhead_estimator_id: String,
    pub tokenizer_id: Option<String>,
}

impl PublishedModelCapability {
    pub fn input_limit(&self) -> Result<usize, String> {
        if self.output_reserve_tokens == 0 || self.protocol_overhead_estimator_id.trim().is_empty()
        {
            return Err(
                "published model budget requires positive output reserve and an estimator".into(),
            );
        }
        self.context_window_tokens
            .checked_sub(self.output_reserve_tokens)
            .filter(|input| *input > 0)
            .ok_or_else(|| "published model budget has no input capacity".into())
    }
}

pub fn parse_catalog(raw: &str) -> Result<HashMap<String, PublishedModelCapability>, String> {
    let catalog: HashMap<String, PublishedModelCapability> =
        serde_json::from_str(raw).map_err(|error| {
            format!("invalid Configuration Center model capability catalog: {error}")
        })?;
    for (revision, capability) in &catalog {
        if revision.trim().is_empty() {
            return Err("model capability revision must not be empty".into());
        }
        capability.input_limit()?;
    }
    Ok(catalog)
}

pub fn catalog_from_env() -> Result<HashMap<String, PublishedModelCapability>, String> {
    let raw = std::env::var("CHATOS_MODEL_CAPABILITIES_JSON").map_err(|_| {
        format!("{MODEL_CAPABILITIES_CONFIG_KEY} is required from Configuration Center")
    })?;
    parse_catalog(&raw)
}

/// Select a frozen budget per model. Configuration IDs override the
/// provider/model binding. Unbound models keep the published common budget.
pub fn for_model_from_env(
    id: &str,
    provider: &str,
    model: &str,
) -> Result<Option<(String, PublishedModelCapability)>, String> {
    let Ok(raw) = std::env::var("CHATOS_MODEL_CAPABILITY_BINDINGS_JSON") else {
        return active_from_env();
    };
    let bindings = parse_bindings(&raw)?;
    let Some(revision) = bound_revision(&bindings, id, provider, model) else {
        return active_from_env();
    };
    let capability = catalog_from_env()?.remove(revision).ok_or_else(|| {
        format!("model capability revision {revision} is not published in Configuration Center")
    })?;
    Ok(Some((revision.to_owned(), capability)))
}

fn bound_revision<'a>(
    bindings: &'a HashMap<String, String>,
    id: &str,
    provider: &str,
    model: &str,
) -> Option<&'a str> {
    bindings
        .get(&format!("id:{id}"))
        .or_else(|| bindings.get(&format!("{provider}/{model}")))
        .map(String::as_str)
}

pub fn parse_bindings(raw: &str) -> Result<HashMap<String, String>, String> {
    let bindings: HashMap<String, String> = serde_json::from_str(raw)
        .map_err(|err| format!("invalid {MODEL_CAPABILITY_BINDINGS_CONFIG_KEY}: {err}"))?;
    for (key, revision) in &bindings {
        if revision.trim().is_empty()
            || !(key
                .strip_prefix("id:")
                .is_some_and(|v| !v.trim().is_empty())
                || key
                    .split_once('/')
                    .is_some_and(|(k, m)| !k.trim().is_empty() && !m.trim().is_empty()))
        {
            return Err(format!("invalid model capability binding {key}, expected id:<config> or <provider>/<model> and a revision"));
        }
    }
    Ok(bindings)
}

pub fn active_from_env() -> Result<Option<(String, PublishedModelCapability)>, String> {
    let Ok(revision) = std::env::var("CHATOS_ACTIVE_MODEL_CAPABILITY_REVISION") else {
        return Ok(None);
    };
    if revision.trim().is_empty() {
        return Ok(None);
    }
    let mut catalog = catalog_from_env()?;
    let capability = catalog.remove(&revision).ok_or_else(|| {
        format!(
            "active model capability revision {revision} is not published in Configuration Center"
        )
    })?;
    Ok(Some((revision, capability)))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn model_bindings_isolate_accounts_and_provider_budgets() {
        let bindings =
            parse_bindings(r#"{"id:m1":"small","deepseek_chat/example":"large"}"#).unwrap();
        assert_eq!(
            bound_revision(&bindings, "m1", "deepseek_chat", "example"),
            Some("small")
        );
        assert_eq!(
            bound_revision(&bindings, "m2", "deepseek_chat", "example"),
            Some("large")
        );
        assert_eq!(
            bound_revision(&bindings, "m2", "kimi_chat", "example"),
            None
        );
        assert!(parse_bindings(r#"{"bad":"x"}"#).is_err());
    }

    #[test]
    fn catalog_requires_explicit_budgets_without_catalog_rules_or_documentation() {
        assert!(parse_catalog("{}").unwrap().is_empty());
        assert!(parse_catalog(r#"{"missing":{}}"#).is_err());
        let mut cap = PublishedModelCapability {
            context_window_tokens: 9137,
            output_reserve_tokens: 1137,
            protocol_overhead_estimator_id: "responses-json-v1".into(),
            tokenizer_id: None,
        };
        assert_eq!(cap.input_limit().unwrap(), 8000);
        cap.context_window_tokens = 17137;
        assert_eq!(cap.input_limit().unwrap(), 16000);
        let published = serde_json::to_value(&cap).unwrap();
        assert_eq!(published.as_object().unwrap().len(), 4);
        assert_eq!(
            parse_catalog(&serde_json::json!({"common": published}).to_string()).unwrap()["common"],
            cap
        );
        cap.protocol_overhead_estimator_id.clear();
        assert!(cap.input_limit().is_err());
    }
}
