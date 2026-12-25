// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use chatos_service_runtime::model_transport::{ModelTransport, WireProtocol};
use serde_json::{json, Value};

use crate::input_transform::normalize_responses_request_input;
use crate::model_config::{
    normalize_provider, normalize_thinking_level, reasoning_effort_for_provider,
};
use crate::{AiRequestOptions, JsonSchemaOutputFormat};

pub const CHAT_PROMPT_CACHE_RETENTION: &str = "24h";

pub fn build_responses_request_payload(
    input: Value,
    model: String,
    instructions: Option<String>,
    tools: Option<Vec<Value>>,
    temperature: Option<f64>,
    max_output_tokens: Option<i64>,
    provider: Option<String>,
    thinking_level: Option<String>,
    options: &AiRequestOptions,
) -> Value {
    let reasoning_effort = request_reasoning_effort(
        provider.as_deref(),
        model.as_str(),
        thinking_level.as_deref(),
    );
    let input = normalize_responses_request_input(&input);
    let mut payload = json!({
        "model": model,
        "input": input,
        "store": false,
    });
    if let Some(instructions) = normalized_option(instructions.as_deref()) {
        payload["instructions"] = Value::String(instructions);
    }
    let mut has_prompt_cache_key = false;
    if let Some(cache_key) = normalized_option(options.prompt_cache_key.as_deref()) {
        payload["prompt_cache_key"] = Value::String(cache_key);
        has_prompt_cache_key = true;
    }
    if has_prompt_cache_key && options.include_prompt_cache_retention {
        payload["prompt_cache_retention"] = Value::String(CHAT_PROMPT_CACHE_RETENTION.to_string());
    }
    if let Some(mut tools) = tools.filter(|items| !items.is_empty()) {
        let transport = ModelTransport::resolve(provider.as_deref().unwrap_or("gpt"));
        if transport.protocol == WireProtocol::Responses
            && (transport.supports_strict_tools() || transport.vendor == "openai_compatible")
        {
            preserve_optional_arguments(&mut tools);
        }
        payload["tools"] = Value::Array(tools);
    }
    if let Some(cwd) = normalized_option(options.request_cwd.as_deref()) {
        payload["cwd"] = Value::String(cwd);
    }
    if let Some(value) = temperature {
        payload["temperature"] = json!(value);
    }
    if let Some(value) = max_output_tokens {
        payload["max_output_tokens"] = json!(value);
    }
    if let Some(level) = reasoning_effort {
        payload["reasoning"] = json!({ "effort": level });
        payload["include"] = json!(["reasoning.encrypted_content"]);
    }
    if let Some(output_format) = options.output_format.clone() {
        payload["text"] = json!({
            "format": responses_json_schema_format(output_format),
        });
    }
    payload["stream"] = Value::Bool(options.stream);
    payload
}

// Responses may otherwise promote every property to required. Keep explicit
// provider contracts and the original schema used by local execution intact.
fn preserve_optional_arguments(tools: &mut [Value]) {
    for tool in tools {
        if tool["type"] == "function"
            && tool.get("strict").is_none()
            && has_optional_arguments(&tool["parameters"])
        {
            tool["strict"] = Value::Bool(false);
        }
    }
}

fn has_optional_arguments(schema: &Value) -> bool {
    if let Some(properties) = schema["properties"].as_object() {
        let required = schema["required"].as_array();
        if properties.iter().any(|(name, child)| {
            !required.is_some_and(|keys| keys.iter().any(|key| key == name))
                || has_optional_arguments(child)
        }) {
            return true;
        }
    }
    schema.get("items").is_some_and(has_optional_arguments)
}

fn request_reasoning_effort(
    provider: Option<&str>,
    model: &str,
    thinking_level: Option<&str>,
) -> Option<String> {
    if thinking_level.is_none_or(|level| level.trim().eq_ignore_ascii_case("auto")) {
        return None;
    }
    if let Some(capability) = crate::model_reasoning::capabilities_for_model(model) {
        return capability.normalized(thinking_level);
    }
    let provider = normalize_provider(provider.unwrap_or("gpt"));
    let model = model.trim().to_ascii_lowercase();
    if provider == "kimi" {
        if !model.starts_with("kimi-k3") {
            return None;
        }
        let level = normalize_thinking_level("kimi", thinking_level)
            .ok()
            .flatten()?;
        return match level.as_str() {
            // Kimi K3 always reasons; omitting the field is safer than sending
            // an unsupported attempt to disable it.
            "none" => None,
            "low" => Some("low".to_string()),
            "medium" | "high" => Some("high".to_string()),
            "xhigh" | "max" => Some("max".to_string()),
            _ => None,
        };
    }
    if provider == "glm" && !model.starts_with("glm-5.2") {
        return None;
    }
    reasoning_effort_for_provider(Some(provider.as_str()), thinking_level)
}

fn responses_json_schema_format(output_format: JsonSchemaOutputFormat) -> Value {
    let mut format = json!({
        "type": "json_schema",
        "name": output_format.name,
        "schema": output_format.schema,
        "strict": output_format.strict,
    });
    if let Some(description) = output_format.description {
        format["description"] = Value::String(description);
    }
    format
}

pub fn normalized_option(value: Option<&str>) -> Option<String> {
    value
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(ToOwned::to_owned)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn optional_fields_remain_optional_on_responses() {
        let schema = json!({"type":"object", "required":["command"], "properties":{
            "command":{"type":"string"}, "purpose":{"type":"string"}
        }});
        let tools = vec![
            json!({"type":"function","name":"terminal","parameters":schema}),
            json!({"type":"function","name":"explicit","strict":true,"parameters":schema}),
            json!({"type":"function","name":"batch","parameters":{"type":"object",
                "required":["jobs"],"properties":{"jobs":{"type":"array","items":schema}}}}),
            json!({"type":"function","name":"empty","parameters":{"type":"object"}}),
            json!({"type":"web_search"}),
        ];
        let payload = |provider: &str| {
            build_responses_request_payload(
                json!([]),
                "example".into(),
                None,
                Some(tools.clone()),
                None,
                None,
                Some(provider.into()),
                None,
                &AiRequestOptions::default(),
            )
        };
        let result = payload("openai_responses");
        assert_eq!(payload("gpt")["tools"], result["tools"]);
        assert_eq!(payload("responses_compatible")["tools"], result["tools"]);
        assert_eq!(result["tools"][0]["strict"], false);
        assert_eq!(result["tools"][0]["parameters"], schema);
        assert_eq!(result["tools"][1], tools[1]);
        assert_eq!(result["tools"][2]["strict"], false);
        assert_eq!(result["tools"][3], tools[3]);
        assert_eq!(result["tools"][4], tools[4]);
        assert_eq!(payload("deepseek")["tools"], json!(tools));
        assert_eq!(payload("chat_compatible")["tools"], json!(tools));
    }
}
