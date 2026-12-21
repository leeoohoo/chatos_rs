// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! https://docs.z.ai/api-reference/llm/chat-completion
use super::{effort, enabled, ChatFeatures};
use serde_json::{json, Value};

pub(super) fn chat(source: &Value, level: Option<&str>) -> Result<Value, String> {
    let mut body = super::super::chat::encode(
        source,
        ChatFeatures {
            temperature: true,
            reasoning_content: true,
            ..Default::default()
        },
    )?;
    if let Some(level) = level {
        if source["model"]
            .as_str()
            .unwrap_or_default()
            .to_ascii_lowercase()
            .starts_with("glm-5.2")
        {
            if enabled(level) {
                body["reasoning_effort"] = json!(effort(level));
            }
        } else {
            body["thinking"] = json!({"type":if enabled(level){"enabled"}else{"disabled"}});
        }
    }
    Ok(body)
}

/// https://docs.bigmodel.cn/cn/guide/develop/responses/introduction
/// Only the official GLM origin separates the Responses root from the model
/// catalog / Chat root. Never rewrite a proxy's prefix or change its origin.
pub(crate) fn base(base: &str, responses: bool) -> &str {
    match (base.trim_end_matches('/'), responses) {
        ("https://open.bigmodel.cn/api/paas/v4", true) => "https://open.bigmodel.cn/api/v1",
        ("https://open.bigmodel.cn/api/v1", false) => "https://open.bigmodel.cn/api/paas/v4",
        _ => base,
    }
}

pub(super) fn responses(body: &mut Value, level: Option<&str>) {
    if let Some(effort) = level.filter(|value| {
        matches!(
            *value,
            "none" | "minimal" | "low" | "medium" | "high" | "xhigh" | "max"
        )
    }) {
        body["reasoning"] = json!({"effort": effort});
    }
}
