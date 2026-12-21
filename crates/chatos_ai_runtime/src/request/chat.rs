// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! Convert a Responses input array to one stateless Chat Completions request.
//! https://api-docs.deepseek.com/guides/thinking_mode
//! https://platform.moonshot.cn/docs/api/chat
//! https://docs.bigmodel.cn/cn/guide/models/text/glm-5
use super::providers::ChatFeatures;
use serde_json::{json, Value};
use std::collections::HashSet;

pub(super) fn encode(source: &Value, features: ChatFeatures) -> Result<Value, String> {
    let mut messages = Vec::new();
    if let Some(instructions) = source["instructions"].as_str() {
        messages.push(json!({"role":"system","content":instructions}));
    }
    let input = &source["input"];
    if let Some(text) = input.as_str() {
        messages.push(json!({"role":"user","content":text}));
    } else {
        append_history(
            &mut messages,
            input.as_array().ok_or("expected a Responses input array")?,
            features,
        )?;
    }
    let mut body = json!({"model":source["model"],"messages":messages,"stream":source["stream"]});
    if let Some(limit) = source["max_output_tokens"].as_i64() {
        body["max_tokens"] = json!(limit);
    }
    if let Some(temperature) = source["temperature"]
        .as_f64()
        .filter(|_| features.temperature)
    {
        body["temperature"] = json!(temperature);
    }
    if source["stream"] == true && features.stream_usage {
        body["stream_options"] = json!({"include_usage":true});
    }
    if let Some(tools) = source["tools"].as_array() {
        let mut functions = Vec::with_capacity(tools.len());
        for tool in tools {
            if tool["type"] != "function" || !tool["name"].is_string() {
                return Err("Chat Completions requires function tools".into());
            }
            let mut function = json!({"name":tool["name"]});
            for key in ["description", "parameters", "strict"] {
                if let Some(value) = tool.get(key) {
                    if key == "strict" && !features.strict_tools {
                        if value == true {
                            return Err(
                                "strict tool schema is not enabled for this connection".into()
                            );
                        }
                        continue;
                    }
                    function[key] = value.clone();
                }
            }
            functions.push(json!({"type":"function","function":function}));
        }
        body["tools"] = Value::Array(functions);
    }
    if let Some(format) = source.pointer("/text/format").and_then(Value::as_object) {
        if source["text"]["format"]["type"] == "json_object" {
            body["response_format"] = json!({"type":"json_object"});
        } else {
            if !features.schema {
                return Err("this Chat connection does not guarantee JSON schema output".into());
            }
            let mut schema = format.clone();
            schema.remove("type");
            body["response_format"] = json!({"type":"json_schema","json_schema":schema});
        }
    }
    Ok(body)
}

fn required<'a>(item: &'a Value, key: &str) -> Result<&'a str, String> {
    item[key]
        .as_str()
        .filter(|s| !s.trim().is_empty())
        .ok_or_else(|| format!("missing Chat history field {key}"))
}

fn append_history(
    messages: &mut Vec<Value>,
    items: &[Value],
    features: ChatFeatures,
) -> Result<(), String> {
    let mut pending = HashSet::new();
    let mut reasoning = None;
    for item in items {
        let kind = item["type"].as_str().unwrap_or("message");
        if !pending.is_empty() && kind != "function_call_output" && kind != "function_call" {
            return Err("unfinished Chat tool batch in history".into());
        }
        match kind {
            "reasoning" => {
                if !item["encrypted_content"].is_null() {
                    return Err("cannot transfer encrypted Responses reasoning to Chat".into());
                }
                reasoning = item["content"].as_array().map(|parts| {
                    parts
                        .iter()
                        .filter_map(|v| v["text"].as_str())
                        .collect::<String>()
                });
            }
            "message" => {
                let role = match required(item, "role")? {
                    "developer" => "system",
                    role @ ("assistant" | "user" | "system") => role,
                    _ => return Err("unsupported Chat message role".into()),
                };
                messages.push(json!({"role":role,"content":content(&item["content"])?}));
            }
            "function_call" => {
                let id = required(item, "call_id")?;
                let name = required(item, "name")?;
                let args = required(item, "arguments")?;
                if !pending.insert(id) {
                    return Err("duplicate Chat tool call ID".into());
                }
                if messages.last().is_none_or(|v| v["role"] != "assistant") {
                    messages.push(json!({"role":"assistant","content":null}));
                }
                let message = messages
                    .last_mut()
                    .ok_or("missing Chat assistant message")?;
                if message["tool_calls"].is_null() {
                    message["tool_calls"] = json!([]);
                }
                message["tool_calls"]
                    .as_array_mut()
                    .ok_or("invalid Chat tool call list")?
                    .push(crate::tool_call::build_function_tool_call(id, name, args));
            }
            "function_call_output" => {
                let id = required(item, "call_id")?;
                if !pending.remove(id) {
                    return Err("unmatched Chat tool result".into());
                }
                let output = item.get("output").ok_or("tool result has no output")?;
                let content = output
                    .as_str()
                    .map(str::to_owned)
                    .unwrap_or_else(|| output.to_string());
                messages.push(json!({"role":"tool","tool_call_id":id,"content":content}));
            }
            _ => return Err(format!("unsupported Responses item for Chat: {kind}")),
        }
        if features.reasoning_content && matches!(kind, "function_call" | "message") {
            if let Some(message) = messages.last_mut().filter(|v| v["role"] == "assistant") {
                if let Some(text) = reasoning.take() {
                    message["reasoning_content"] = json!(text);
                }
            }
        }
    }
    if !pending.is_empty() {
        return Err("missing Chat tool results".into());
    }
    Ok(())
}

fn content(value: &Value) -> Result<Value, String> {
    if value.is_string() {
        return Ok(value.clone());
    }
    let mut parts = Vec::new();
    let mut text = String::new();
    let mut has_image = false;
    for part in value.as_array().ok_or("invalid Chat message content")? {
        match part["type"].as_str() {
            Some("input_text" | "output_text" | "text") => {
                let piece = part["text"].as_str().ok_or("missing text part")?;
                text.push_str(piece);
                parts.push(json!({"type":"text","text":piece}));
            }
            Some("input_image" | "image_url") => {
                has_image = true;
                let url = part["image_url"]
                    .as_str()
                    .or_else(|| part["image_url"]["url"].as_str())
                    .ok_or("missing Chat image URL")?;
                let mut image = json!({"url":url});
                if let Some(detail) = part
                    .get("detail")
                    .or_else(|| part["image_url"].get("detail"))
                {
                    image["detail"] = detail.clone();
                }
                parts.push(json!({"type":"image_url","image_url":image}));
            }
            _ => return Err("unsupported Chat content part".into()),
        }
    }
    Ok(if has_image {
        Value::Array(parts)
    } else {
        Value::String(text)
    })
}
