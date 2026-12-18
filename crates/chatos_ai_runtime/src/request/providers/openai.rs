// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{ChatFeatures, ModelTransport};
use chatos_service_runtime::model_transport::Compaction;
use serde_json::Value;

pub(super) fn chat(source: &Value) -> Result<Value, String> {
    let mut body = super::super::chat::encode(
        source,
        ChatFeatures {
            temperature: true,
            strict_tools: true,
            schema: true,
            ..Default::default()
        },
    )?;
    if let Some(value) = source.pointer("/reasoning/effort") {
        body["reasoning_effort"] = value.clone();
    }
    Ok(body)
}

pub(super) fn responses(payload: &mut Value, transport: ModelTransport) -> Result<(), String> {
    if transport.legacy {
        return Ok(());
    }
    let fields = payload
        .as_object_mut()
        .ok_or("expected a Responses payload object")?;
    fields.remove("cwd");
    if transport.compaction == Compaction::Runtime {
        fields.remove("context_management");
        if fields
            .get("input")
            .and_then(Value::as_array)
            .is_some_and(|items| items.iter().any(|i| i["type"] == "compaction"))
        {
            return Err("this connection cannot resume opaque upstream compaction".into());
        }
    }
    if transport.compaction == Compaction::Runtime || transport.vendor == "openai_compatible" {
        for key in ["prompt_cache_key", "prompt_cache_retention", "include"] {
            fields.remove(key);
        }
        if let Some(reasoning) = fields.get_mut("reasoning").and_then(Value::as_object_mut) {
            reasoning.remove("summary");
        }
    }
    Ok(())
}
