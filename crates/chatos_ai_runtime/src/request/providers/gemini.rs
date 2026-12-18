// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! Google Gen AI SDK, models.generateContent / streamGenerateContent.
//! https://github.com/googleapis/js-genai/blob/main/src/types.ts
use super::{
    native::{self, field, Output},
    StreamCallbacks,
};
use serde_json::{json, Value};

struct Gemini;
fn signed(mut part: Value, state: &Value) -> Value {
    if let Some(signature) = state["signature"].as_str() {
        part["thoughtSignature"] = json!(signature);
    }
    part
}
impl native::Codec for Gemini {
    const ASSISTANT: &'static str = "model";
    const PARTS: &'static str = "parts";
    fn content(part: &Value) -> Result<Value, String> {
        match part["type"].as_str() {
            Some("input_text" | "output_text" | "text") => Ok(signed(
                json!({"text":part["text"].as_str().ok_or("invalid Gemini text")?}),
                &part["chatos_native"],
            )),
            Some("input_image" | "input_file") => {
                if let Some(url) = part["image_url"]
                    .as_str()
                    .filter(|s| s.starts_with("https://"))
                {
                    return Ok(json!({"fileData":{"fileUri":url}}));
                }
                let (mime, data) = native::media(part)?;
                Ok(json!({"inlineData":{"mimeType":mime,"data":data}}))
            }
            _ => Err("unsupported Gemini content".into()),
        }
    }
    fn call(id: &str, name: &str, args: Value, state: &Value) -> Result<Value, String> {
        let mut call = json!({"name":name,"args":args});
        if state["id"] == true {
            call["id"] = json!(id);
        }
        Ok(signed(json!({"functionCall":call}), state))
    }
    fn result(id: &str, name: &str, output: &Value, has_id: bool) -> Result<Value, String> {
        let mut result = json!({"name":name,"response":{"output":output}});
        if has_id {
            result["id"] = json!(id);
        }
        Ok(json!({"functionResponse":result}))
    }
    fn reasoning(state: &Value) -> Result<Value, String> {
        if !state["part"].is_object() {
            return Err("missing Gemini thought part".into());
        }
        Ok(state["part"].clone())
    }
}
pub(super) fn encode(
    base: &str,
    source: &Value,
    level: Option<&str>,
) -> Result<(String, Value), String> {
    let model = field(source, "model")?.trim_start_matches("models/");
    if model.is_empty()
        || !model
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b))
    {
        return Err("invalid Gemini model ID".into());
    }
    let action = if source["stream"] == true {
        "streamGenerateContent?alt=sse"
    } else {
        "generateContent"
    };
    let (system, contents) = native::history::<Gemini>(source)?;
    let mut body = json!({"contents":contents});
    if !system.is_empty() {
        body["systemInstruction"] = json!({"parts":[{"text":system}]});
    }
    let mut generation = json!({});
    for (src, dst) in [
        ("max_output_tokens", "maxOutputTokens"),
        ("temperature", "temperature"),
    ] {
        if source[src].is_number() {
            generation[dst] = source[src].clone();
        }
    }
    if let Some(format) = source.pointer("/text/format") {
        generation["responseMimeType"] = json!("application/json");
        if let Some(schema) = format.get("schema") {
            generation["responseJsonSchema"] = schema.clone();
        }
    }
    if let Some(level) = level.filter(|s| !s.is_empty() && *s != "auto") {
        if model.starts_with("gemini-3") {
            let level = match level {
                "none" | "minimal" if model.contains("flash") => "MINIMAL",
                "none" | "minimal" | "low" => "LOW",
                "medium" if model.contains("flash") || model.starts_with("gemini-3.1") => "MEDIUM",
                _ => "HIGH",
            };
            generation["thinkingConfig"] = json!({"thinkingLevel":level});
        } else if model.starts_with("gemini-2.5") {
            let budget = match level {
                "none" if model.contains("flash") => 0,
                "minimal" | "none" | "low" => 1024,
                "medium" => 4096,
                _ => 8192,
            };
            generation["thinkingConfig"] = json!({"thinkingBudget":budget});
        }
    }
    if generation != json!({}) {
        body["generationConfig"] = generation;
    }
    let mut declarations = vec![];
    for tool in native::tools(source)? {
        if tool["strict"] == true {
            return Err("strict function schemas are unavailable on Gemini".into());
        }
        let mut decl = json!({"name":tool["name"]});
        if tool["description"].is_string() {
            decl["description"] = tool["description"].clone();
        }
        if tool["parameters"].is_object() {
            decl["parametersJsonSchema"] = tool["parameters"].clone();
        }
        declarations.push(decl);
    }
    if !declarations.is_empty() {
        body["tools"] = json!([{"functionDeclarations":declarations}]);
    }
    Ok((format!("{base}/models/{model}:{action}"), body))
}
pub(super) fn ingest(event: Value, out: &mut Output, cb: &StreamCallbacks) -> Result<(), String> {
    if let Some(id) = event["responseId"].as_str() {
        out.response.response_id = Some(id.into());
    }
    if let Some(u) = event["usageMetadata"].as_object() {
        let n = |key: &str| u.get(key).and_then(Value::as_u64).unwrap_or_default();
        let input = n("promptTokenCount").saturating_add(n("toolUsePromptTokenCount"));
        let output = n("candidatesTokenCount").saturating_add(n("thoughtsTokenCount"));
        out.response.usage = Some(json!({"input_tokens":input,"output_tokens":output,
            "input_tokens_details":{"cached_tokens":n("cachedContentTokenCount")},
            "output_tokens_details":{"reasoning_tokens":n("thoughtsTokenCount")},
            "total_tokens":n("totalTokenCount").max(input.saturating_add(output))}));
    }
    if let Some(reason) = event["promptFeedback"]["blockReason"].as_str() {
        out.terminal(reason, false);
        return Ok(());
    }
    let Some(candidates) = event["candidates"].as_array().filter(|v| !v.is_empty()) else {
        return if event["usageMetadata"].is_object() {
            Ok(())
        } else {
            Err("missing Gemini candidates".into())
        };
    };
    let candidate = &candidates[0];
    if out.response.terminal_event_seen
        || candidates.len() != 1
        || candidate["index"].as_u64().unwrap_or_default() != 0
    {
        return Err("unexpected Gemini candidate".into());
    }
    for part in candidate["content"]["parts"]
        .as_array()
        .into_iter()
        .flatten()
    {
        let mut state = json!({"vendor":"gemini"});
        if let Some(value) = part.get("thoughtSignature") {
            state["signature"] = value.clone();
        }
        if let Some(call) = part.get("functionCall") {
            if call["willContinue"] == true || call.get("partialArgs").is_some() {
                return Err("incomplete Gemini function call".into());
            }
            let id = if let Some(id) = call["id"].as_str() {
                state["id"] = json!(true);
                id.to_string()
            } else {
                format!("call_{}", uuid::Uuid::new_v4().simple())
            };
            out.call(
                &id,
                field(call, "name")?,
                call.get("args").unwrap_or(&json!({})),
                state,
            )?;
        } else if part["thought"] == true
            || (part["text"].is_null() && part["thoughtSignature"].is_string())
        {
            if let Some(text) = part["text"].as_str() {
                out.delta(text, true, cb);
            }
            out.reasoning(json!({"vendor":"gemini","part":part}));
        } else if let Some(text) = part["text"].as_str() {
            out.delta(text, false, cb);
            // Signed parts cannot be merged with neighbouring text.
            if part["thoughtSignature"].is_string() {
                out.message(text, state);
            } else if let Some(last) = out
                .response
                .response_output_items
                .last_mut()
                .filter(|p| p["type"] == "message" && p["chatos_native"].is_null())
            {
                let acc = &mut last["content"][0]["text"];
                if let Value::String(s) = acc {
                    s.push_str(text);
                }
            } else {
                out.message(text, Value::Null);
            }
        } else {
            return Err("unsupported Gemini output part".into());
        }
    }
    if let Some(reason) = candidate["finishReason"]
        .as_str()
        .filter(|r| *r != "FINISH_REASON_UNSPECIFIED")
    {
        out.terminal(reason, reason == "STOP");
    }
    Ok(())
}
