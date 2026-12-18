// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! https://api-docs.deepseek.com/guides/responses_api
use super::{effort, enabled, ChatFeatures};
use serde_json::{json, Value};

pub(super) fn chat(source: &Value, level: Option<&str>) -> Result<Value, String> {
    let mut body = super::super::chat::encode(
        source,
        ChatFeatures {
            temperature: true,
            stream_usage: true,
            reasoning_content: true,
            ..Default::default()
        },
    )?;
    if let Some(level) = level {
        body["thinking"] = json!({"type":if enabled(level){"enabled"}else{"disabled"}});
        if enabled(level) {
            body["reasoning_effort"] = json!(effort(level));
        }
    }
    Ok(body)
}
pub(super) fn responses(source: &mut Value) -> Result<(), String> {
    if source["input"].as_array().is_some_and(|items| {
        items
            .iter()
            .any(|item| item["type"] == "reasoning" && !item["encrypted_content"].is_null())
    }) {
        return Err("DeepSeek Responses cannot resume encrypted reasoning".into());
    }
    if let Some(map) = source.as_object_mut() {
        map.remove("store");
    }
    Ok(())
}
