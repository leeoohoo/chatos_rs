// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! https://github.com/anthropics/anthropic-sdk-typescript/blob/main/src/resources/messages/messages.ts
use super::{
    native::{self, field, Output},
    StreamCallbacks,
};
use serde_json::{json, Value};

/// https://platform.claude.com/docs/en/build-with-claude/compaction-threshold
/// The Messages beta is model-specific. Accept dated versions of the listed aliases.
pub(in crate::request) fn supports_compaction(model: &str) -> bool {
    let model = model.trim();
    let alias = model
        .rsplit_once('-')
        .filter(|(_, date)| date.len() == 8 && date.bytes().all(|c| c.is_ascii_digit()))
        .map_or(model, |(alias, _)| alias);
    matches!(
        alias,
        "claude-opus-4-6"
            | "claude-opus-4-7"
            | "claude-opus-4-8"
            | "claude-sonnet-4-6"
            | "claude-haiku-4-5"
            | "claude-haiku-5-5"
            | "claude-sonnet-5"
            | "claude-sonnet-5-5"
            | "claude-opus-5"
            | "claude-opus-5-5"
            | "claude-fable-5"
            | "claude-fable-5-1"
            | "claude-fable-5-2"
            | "claude-mythos-preview"
            | "claude-mythos-5"
            | "claude-mythos-5-1"
            | "claude-mythos-5-2"
    )
}

struct Claude;
impl native::Codec for Claude {
    const ASSISTANT: &'static str = "assistant";
    const PARTS: &'static str = "content";
    fn content(part: &Value) -> Result<Value, String> {
        match part["type"].as_str() {
            Some("input_text" | "output_text" | "text") => {
                Ok(json!({"type":"text","text":part["text"].as_str().ok_or("invalid text")?}))
            }
            Some("input_image" | "input_file") => {
                let kind = if part["type"] == "input_image" {
                    "image"
                } else {
                    "document"
                };
                if let Some(url) = part["image_url"]
                    .as_str()
                    .filter(|v| v.starts_with("https://"))
                {
                    return Ok(json!({"type":kind,"source":{"type":"url","url":url}}));
                }
                let (mime, data) = native::media(part)?;
                Ok(json!({"type":kind,"source":{"type":"base64","media_type":mime,"data":data}}))
            }
            _ => Err("unsupported Claude content".into()),
        }
    }
    fn call(id: &str, name: &str, args: Value, _: &Value) -> Result<Value, String> {
        Ok(json!({"type":"tool_use","id":id,"name":name,"input":args}))
    }
    fn result(id: &str, _: &str, output: &Value, _: bool) -> Result<Value, String> {
        let content = if let Some(parts) = output.as_array() {
            Value::Array(parts.iter().map(Self::content).collect::<Result<_, _>>()?)
        } else if output.is_string() {
            output.clone()
        } else {
            json!(output.to_string())
        };
        Ok(json!({"type":"tool_result","tool_use_id":id,"content":content}))
    }
    fn compaction(state: &Value) -> Result<Value, String> {
        let block = &state["block"];
        if state["vendor"] != "anthropic" || block["type"] != "compaction" {
            return Err("invalid Claude compaction".into());
        }
        Ok(json!({"type":"compaction", "content":field(block,"content")?}))
    }
    fn reasoning(state: &Value) -> Result<Value, String> {
        if !matches!(
            state["block"]["type"].as_str(),
            Some("thinking" | "redacted_thinking")
        ) {
            return Err("missing Claude signed reasoning".into());
        }
        Ok(state["block"].clone())
    }
}
pub(super) fn encode(source: &Value, level: Option<&str>) -> Result<Value, String> {
    let (system, messages) = native::history::<Claude>(source)?;
    let max = source["max_output_tokens"]
        .as_u64()
        .filter(|v| *v > 0)
        .ok_or("Anthropic Messages requires max_tokens. Refresh the model catalog to obtain the provider’s maximum output.")?;
    let mut body = json!({"model":source["model"],"messages":messages,"stream":source["stream"],"max_tokens":max});
    if let Some(threshold) = source
        .pointer("/context_management/0/compact_threshold")
        .and_then(Value::as_u64)
    {
        let mut edit = json!({"type":"compact_20260112"});
        // Older device catalogs may only contain a small planning estimate.
        // Below the API minimum omit the trigger and let Claude use its default.
        if threshold >= 50_000 {
            edit["trigger"] = json!({"type":"input_tokens","value":threshold});
        }
        body["context_management"] = json!({"edits":[edit]});
    }
    if !system.is_empty() {
        body["system"] = json!(system);
    }
    let mut tools = vec![];
    for t in native::tools(source)? {
        let mut tool = json!({"name":t["name"],"input_schema":t.get("parameters").cloned().unwrap_or_else(||json!({"type":"object","properties":{}}))});
        if t["description"].is_string() {
            tool["description"] = t["description"].clone();
        }
        if t["strict"] == true {
            tool["strict"] = json!(true);
        }
        tools.push(tool);
    }
    if !tools.is_empty() {
        body["tools"] = json!(tools);
    }
    if let Some(format) = source.pointer("/text/format") {
        if format["type"] != "json_schema" {
            return Err("Claude structured output requires a schema".into());
        }
        body["output_config"] = json!({"format":{"type":"json_schema","schema":format["schema"]}});
    }
    let model = source["model"].as_str().unwrap_or_default();
    let adaptive = [
        "claude-opus-4-6",
        "claude-sonnet-4-6",
        "claude-opus-4-7",
        "claude-opus-4-8",
        "claude-sonnet-4-8",
    ]
    .iter()
    .any(|m| model.starts_with(m));
    if let Some(level) = level.filter(|v| !v.is_empty() && *v != "auto" && super::enabled(v)) {
        if adaptive {
            body["thinking"] = json!({"type":"adaptive"});
            body["output_config"]["effort"] = json!(match level {
                "low" | "minimal" => "low",
                "medium" => "medium",
                _ => "high",
            });
        } else {
            if max <= 1024 {
                return Err("Claude thinking requires more than 1024 output tokens".into());
            }
            let budget = match level {
                "low" | "minimal" => 1024,
                "medium" => 4096,
                _ => 8192,
            };
            body["thinking"] = json!({"type":"enabled","budget_tokens":budget.min(max-1)});
        }
    } else if !adaptive && source["temperature"].is_number() {
        body["temperature"] = source["temperature"].clone();
    }
    Ok(body)
}

#[derive(Default)]
pub(super) struct Decoder {
    started: bool,
    index: u64,
    block: Option<Value>,
    args: String,
    reason: Option<String>,
    usage: Value,
}

fn append(block: &mut Value, key: &str, delta: &Value) -> Result<(), String> {
    if block[key].is_null() {
        block[key] = Value::String(String::new());
    }
    let Value::String(text) = &mut block[key] else {
        return Err("invalid Claude content".into());
    };
    text.push_str(delta[key].as_str().ok_or("invalid Claude delta")?);
    Ok(())
}

impl Decoder {
    fn block(block: Value, out: &mut Output) -> Result<(), String> {
        match field(&block, "type")? {
            "text" => out.message(
                block["text"].as_str().ok_or("missing Claude text")?,
                Value::Null,
            ),
            "compaction" => {
                // A null summary means no compaction. Do not prune any history.
                match block.get("content") {
                    Some(Value::Null) => {}
                    Some(Value::String(text)) if !text.trim().is_empty() => {
                        out.response.response_output_items.push(json!({
                            "type":"compaction","chatos_native":{"vendor":"anthropic","block":block}
                        }));
                    }
                    _ => return Err("invalid Claude compaction content".into()),
                }
            }
            "thinking" | "redacted_thinking" => {
                field(
                    &block,
                    if block["type"] == "thinking" {
                        "signature"
                    } else {
                        "data"
                    },
                )?;
                out.reasoning(json!({"vendor":"anthropic","block":block}));
            }
            "tool_use" => out.call(
                field(&block, "id")?,
                field(&block, "name")?,
                &block["input"],
                json!({"vendor":"anthropic"}),
            )?,
            _ => return Err("unsupported Claude response block".into()),
        }
        Ok(())
    }
    fn finish(&mut self, out: &mut Output) -> Result<(), String> {
        let reason = self.reason.as_deref().ok_or("missing Claude stop_reason")?;
        if self.block.is_some() {
            return Err("unfinished Claude content block".into());
        }
        out.terminal(
            reason,
            matches!(reason, "end_turn" | "tool_use" | "stop_sequence"),
        );
        if let Some(u) = self.usage.as_object() {
            // Top-level usage excludes the summary. The iterations array
            // includes both compaction and message generation. Count each once.
            let iterations = u.get("iterations").and_then(Value::as_array);
            let n = |key: &str| {
                iterations
                    .into_iter()
                    .flatten()
                    .filter_map(|entry| entry[key].as_u64())
                    .reduce(u64::saturating_add)
                    .or_else(|| u.get(key).and_then(Value::as_u64))
                    .unwrap_or_default()
            };
            let cached = n("cache_read_input_tokens");
            let input = n("input_tokens")
                .saturating_add(cached)
                .saturating_add(n("cache_creation_input_tokens"));
            out.response.usage = Some(
                json!({"input_tokens":input,"output_tokens":n("output_tokens"),
                "input_tokens_details":{"cached_tokens":cached},"total_tokens":input.saturating_add(n("output_tokens"))}),
            );
        }
        Ok(())
    }
    pub fn ingest(
        &mut self,
        e: Value,
        out: &mut Output,
        cb: &StreamCallbacks,
    ) -> Result<(), String> {
        if out.response.terminal_event_seen {
            return Err("Claude event after message_stop".into());
        }
        let kind = field(&e, "type")?;
        if kind == "ping" {
            return Ok(());
        }
        if !self.started {
            let msg = match kind {
                "message_start" => &e["message"],
                "message" => &e,
                _ => return Err("missing Claude message_start".into()),
            };
            self.started = true;
            out.response.response_id = Some(field(msg, "id")?.to_owned());
            self.usage = msg["usage"].clone();
            if kind == "message" {
                for block in msg["content"].as_array().ok_or("missing Claude content")? {
                    Self::emit(block, out, cb);
                    Self::block(block.clone(), out)?;
                }
                self.reason = Some(field(msg, "stop_reason")?.into());
                return self.finish(out);
            }
            return Ok(());
        }
        if kind.starts_with("content_block_")
            && (self.reason.is_some() || e["index"].as_u64() != Some(self.index))
        {
            return Err("invalid Claude content block sequence".into());
        }
        match kind {
            "content_block_start" if self.block.is_none() => {
                Self::emit(&e["content_block"], out, cb);
                if e["content_block"]["type"] == "tool_use" {
                    cb.tool_delta(self.index, e["content_block"]["name"].as_str(), None);
                }
                self.block = Some(e["content_block"].clone());
            }
            "content_block_delta" => {
                let block = self.block.as_mut().ok_or("missing Claude block start")?;
                let d = &e["delta"];
                match (field(block, "type")?, field(d, "type")?) {
                    ("text", "text_delta") => {
                        Self::emit(d, out, cb);
                        append(block, "text", d)?;
                    }
                    ("thinking", "thinking_delta") => {
                        Self::emit(d, out, cb);
                        append(block, "thinking", d)?;
                    }
                    ("thinking", "signature_delta") => append(block, "signature", d)?,
                    ("compaction", "compaction_delta") if block["content"].is_null() => {
                        block["content"] = d
                            .get("content")
                            .ok_or("missing Claude compaction delta")?
                            .clone();
                    }
                    ("tool_use", "input_json_delta") => {
                        let piece = d["partial_json"].as_str().ok_or("missing partial_json")?;
                        self.args.push_str(piece);
                        cb.tool_delta(self.index, None, Some(piece));
                    }
                    _ => return Err("invalid Claude content delta".into()),
                }
            }
            "content_block_stop" => {
                let mut block = self.block.take().ok_or("missing Claude block start")?;
                if !self.args.is_empty() {
                    block["input"] =
                        serde_json::from_str(&self.args).map_err(|_| "invalid Claude tool JSON")?;
                    self.args.clear();
                }
                Self::block(block, out)?;
                self.index += 1;
            }
            "message_delta" if self.block.is_none() => {
                if let Some(reason) = e["delta"]["stop_reason"].as_str() {
                    self.reason = Some(reason.into());
                }
                if let Some(u) = e["usage"].as_object() {
                    for (k, v) in u {
                        self.usage[k] = v.clone();
                    }
                }
            }
            "message_stop" => return self.finish(out),
            _ => return Err("unexpected Claude event".into()),
        }
        Ok(())
    }
    fn emit(block: &Value, out: &mut Output, cb: &StreamCallbacks) {
        if let Some(s) = block["text"].as_str() {
            out.delta(s, false, cb);
        }
        if let Some(s) = block["thinking"].as_str() {
            out.delta(s, true, cb);
        }
    }
}
