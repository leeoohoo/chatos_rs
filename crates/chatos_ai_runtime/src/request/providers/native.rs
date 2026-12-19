// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! Shared validation and Responses projection. Vendor-specific fields stay in
//! the provider module. Only completed, paired calls are exposed to the host.
use super::StreamCallbacks;
use crate::tool_call::{build_function_call_item, build_function_tool_call};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};

pub(super) trait Codec {
    const ASSISTANT: &'static str;
    const PARTS: &'static str;
    fn content(part: &Value) -> Result<Value, String>;
    fn call(id: &str, name: &str, args: Value, state: &Value) -> Result<Value, String>;
    fn result(id: &str, name: &str, output: &Value, has_native_id: bool) -> Result<Value, String>;
    fn reasoning(state: &Value) -> Result<Value, String>;
    fn compaction(_: &Value) -> Result<Value, String> {
        Err("cannot resume a foreign compaction block".into())
    }
}

pub(super) fn field<'a>(v: &'a Value, key: &str) -> Result<&'a str, String> {
    v[key]
        .as_str()
        .filter(|s| !s.trim().is_empty())
        .ok_or_else(|| format!("missing native {key}"))
}

pub(super) fn media(part: &Value) -> Result<(&str, &str), String> {
    let url = if part["type"] == "input_file" {
        field(part, "file_data")?
    } else {
        field(part, "image_url")?
    };
    let (mime, data) = url
        .strip_prefix("data:")
        .and_then(|v| v.split_once(";base64,"))
        .ok_or("native attachment requires base64 data")?;
    if data.is_empty() || (!mime.starts_with("image/") && mime != "application/pdf") {
        return Err("invalid native attachment".into());
    }
    Ok((mime, data))
}

pub(super) fn history<C: Codec>(source: &Value) -> Result<(String, Vec<Value>), String> {
    let mut system: Vec<&str> = source["instructions"].as_str().into_iter().collect();
    let mut messages: Vec<Value> = vec![];
    let mut pending = HashMap::new();
    let mut receiving = false;
    let list;
    let items = if let Some(text) = source["input"].as_str() {
        list = vec![json!({"role":"user","content":text})];
        &list
    } else {
        source["input"]
            .as_array()
            .ok_or("expected a Responses input array")?
    };
    for item in items {
        let state = &item["chatos_native"];
        let kind = item["type"].as_str().unwrap_or("message");
        if !pending.is_empty()
            && kind != "function_call_output"
            && (receiving || kind != "function_call")
        {
            return Err("unfinished native tool batch".into());
        }
        let (role, parts) = match kind {
            "message" => {
                let content = &item["content"];
                let role = match field(item, "role")? {
                    "system" | "developer" => {
                        if let Some(s) = content.as_str() {
                            system.push(s);
                        } else {
                            for p in content.as_array().ok_or("invalid instructions")? {
                                system.push(field(p, "text")?);
                            }
                        }
                        continue;
                    }
                    "assistant" => C::ASSISTANT,
                    "user" => "user",
                    _ => return Err("unsupported native role".into()),
                };
                let mut parts = if let Some(s) = content.as_str() {
                    vec![json!({"text":s,"type":"input_text"})]
                } else {
                    content.as_array().ok_or("invalid message content")?.clone()
                };
                if let Some(first) = parts.first_mut().filter(|_| !state.is_null()) {
                    first["chatos_native"] = state.clone();
                }
                (
                    role,
                    parts
                        .iter()
                        .map(C::content)
                        .collect::<Result<Vec<_>, _>>()?,
                )
            }
            "reasoning" => (C::ASSISTANT, vec![C::reasoning(state)?]),
            "compaction" => (C::ASSISTANT, vec![C::compaction(state)?]),
            "function_call" => {
                let id = field(item, "call_id")?;
                let name = field(item, "name")?;
                let args = serde_json::from_str::<Value>(field(item, "arguments")?)
                    .map_err(|_| "invalid function arguments")?;
                if !args.is_object() || pending.insert(id, (name, state["id"] == true)).is_some() {
                    return Err("invalid native function call".into());
                }
                receiving = false;
                (C::ASSISTANT, vec![C::call(id, name, args, state)?])
            }
            "function_call_output" => {
                receiving = true;
                let id = field(item, "call_id")?;
                let (name, has_id) = pending.remove(id).ok_or("unpaired native tool output")?;
                (
                    "user",
                    vec![C::result(
                        id,
                        name,
                        item.get("output").ok_or("missing tool output")?,
                        has_id,
                    )?],
                )
            }
            _ => return Err(format!("unsupported native history item: {kind}")),
        };
        if messages.last().is_none_or(|m| m["role"] != role) {
            messages.push(json!({"role":role,(C::PARTS):[]}));
        }
        messages
            .last_mut()
            .and_then(|message| message.get_mut(C::PARTS))
            .and_then(Value::as_array_mut)
            .ok_or("invalid native message parts")?
            .extend(parts);
    }
    if !pending.is_empty() {
        return Err("missing native tool outputs".into());
    }
    if messages.is_empty() {
        return Err("missing native messages".into());
    }
    Ok((system.join("\n\n"), messages))
}

pub(super) fn tools(source: &Value) -> Result<Vec<&Value>, String> {
    let mut result = vec![];
    for t in source["tools"].as_array().into_iter().flatten() {
        if t["type"] != "function" || field(t, "name").is_err() {
            return Err("native connections require named function tools".into());
        }
        result.push(t);
    }
    Ok(result)
}

#[derive(Default)]
pub(super) struct Output {
    pub response: super::AiResponse,
    pub has_output: bool,
    calls: Vec<Value>,
    ids: HashSet<String>,
}

impl Output {
    pub fn delta(&mut self, s: &str, thinking: bool, cb: &StreamCallbacks) {
        if s.is_empty() {
            return;
        }
        self.has_output = true;
        let callback = if thinking {
            self.response.reasoning.get_or_insert_default().push_str(s);
            &cb.on_thinking
        } else {
            self.response.content.push_str(s);
            &cb.on_chunk
        };
        if let Some(callback) = callback {
            callback(s.to_owned());
        }
    }
    pub fn message(&mut self, text: &str, state: Value) {
        let mut msg = json!({"type":"message","role":"assistant","content":[{"type":"output_text","text":text}]});
        if !state.is_null() {
            msg["chatos_native"] = state;
        }
        self.response.response_output_items.push(msg);
    }
    pub fn reasoning(&mut self, state: Value) {
        self.response
            .response_output_items
            .push(json!({"type":"reasoning","summary":[],"chatos_native":state}));
    }
    pub fn call(&mut self, id: &str, name: &str, args: &Value, state: Value) -> Result<(), String> {
        if id.trim().is_empty()
            || name.trim().is_empty()
            || !args.is_object()
            || !self.ids.insert(id.into())
        {
            return Err("invalid native tool call".into());
        }
        self.has_output = true;
        let args = args.to_string();
        let mut item = build_function_call_item(id, name, &args);
        item["chatos_native"] = state;
        self.response.response_output_items.push(item);
        self.calls.push(build_function_tool_call(id, name, &args));
        Ok(())
    }
    pub fn terminal(&mut self, reason: &str, complete: bool) {
        self.response.terminal_event_seen = true;
        self.response.terminal_event_type = Some(reason.into());
        self.response.finish_reason = Some(reason.into());
        self.response.response_status =
            Some(if complete { "completed" } else { "incomplete" }.into());
        if !complete {
            self.response.incomplete_details = Some(json!({"reason":reason}));
        }
    }
    pub fn finish(mut self) -> Result<super::AiResponse, String> {
        if !self.response.terminal_event_seen {
            return Err("native stream missing terminal event".into());
        }
        if self.response.response_status.as_deref() == Some("completed") {
            if matches!(
                self.response.finish_reason.as_deref(),
                Some("tool_use" | "end_turn" | "stop_sequence")
            ) && (self.response.finish_reason.as_deref() == Some("tool_use"))
                == self.calls.is_empty()
            {
                return Err("Claude stop_reason and tool calls disagree".into());
            }
            if !self.calls.is_empty() {
                self.response.tool_calls = Some(Value::Array(self.calls));
            }
        } else {
            self.response.response_output_items.clear();
        }
        Ok(self.response)
    }
}
