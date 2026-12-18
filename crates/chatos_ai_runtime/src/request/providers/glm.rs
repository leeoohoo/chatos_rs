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
