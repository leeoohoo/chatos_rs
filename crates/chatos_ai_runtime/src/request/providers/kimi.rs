// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! https://platform.moonshot.cn/docs/api/chat
use super::{effort, enabled, ChatFeatures};
use serde_json::{json, Value};

pub(super) fn chat(source: &Value, level: Option<&str>) -> Result<Value, String> {
    let mut body = super::super::chat::encode(
        source,
        ChatFeatures {
            stream_usage: true,
            reasoning_content: true,
            strict_tools: true,
            schema: true,
            ..Default::default()
        },
    )?;
    let model = source["model"]
        .as_str()
        .unwrap_or_default()
        .to_ascii_lowercase();
    if let Some(level) = level {
        if model.starts_with("kimi-k3") && enabled(level) {
            body["reasoning_effort"] = json!(effort(level));
        } else if model.starts_with("kimi-k2.5") || model.starts_with("kimi-k2.6") {
            body["thinking"] = json!({"type":if enabled(level){"enabled"}else{"disabled"}});
        }
    }
    Ok(body)
}
