// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use std::collections::HashSet;

use serde_json::Value;

use crate::input_transform::{to_message_item, to_message_item_with_reasoning};
use crate::tool_call::{
    build_function_call_item, build_function_call_output_item, extract_message_tool_calls,
    extract_tool_call_id, extract_tool_call_name, tool_call_arguments_text,
};

#[derive(Debug, Clone, Default)]
pub struct StatelessHistoryMessage {
    pub role: String,
    pub content: String,
    pub reasoning: Option<String>,
    pub tool_calls: Option<Value>,
    pub tool_call_id: Option<String>,
    pub metadata: Option<Value>,
    pub skip_in_input: bool,
}

/// Appends an exact Responses `response.output` plus any caller-generated
/// continuation items to a stateless input history. When OpenAI emits a
/// compaction item, everything before the latest such item is no longer
/// required and must be discarded before the next request.
pub fn append_responses_history_items(
    input: Value,
    response_output_items: &[Value],
    continuation_items: &[Value],
) -> Value {
    // Move the owned history. Deep-cloning here also copies every image payload.
    let mut items = match input {
        Value::Array(items) => items,
        item => vec![item],
    };
    items.extend_from_slice(response_output_items);
    items.extend_from_slice(continuation_items);
    Value::Array(prune_items_before_latest_compaction(items))
}

/// A transcript can be recalled with a different model. Keep native signatures
/// and retry/compaction state in the owning run checkpoint only.
pub fn memory_response_output(items: &[Value]) -> Vec<Value> {
    items
        .iter()
        .filter_map(|item| {
            if item["type"] == "chatos_compacted_input"
                || (matches!(item["type"].as_str(), Some("reasoning" | "compaction"))
                    && item.get("chatos_native").is_some())
            {
                return None;
            }
            let mut value = item.clone();
            if let Some(fields) = value.as_object_mut() {
                fields.remove("chatos_native");
                fields.remove("_meta");
            }
            Some(value)
        })
        .collect()
}

pub fn prune_items_before_latest_compaction(mut items: Vec<Value>) -> Vec<Value> {
    if let Some(index) = items
        .iter()
        .rposition(|item| item.get("type").and_then(Value::as_str) == Some("compaction"))
    {
        if index > 0 {
            items.drain(..index);
        }
    }
    items
}

pub fn build_stateless_history_items_with_output_cap<F>(
    leading_prefixed_input_items: &[Value],
    trailing_prefixed_input_items: &[Value],
    summary_text: Option<&str>,
    history: &[StatelessHistoryMessage],
    current_input_items: &[Value],
    include_tool_items: bool,
    force_text: bool,
    cap_tool_output: F,
) -> Vec<Value>
where
    F: Fn(&str) -> String,
{
    let mut items = Vec::new();
    let mut tool_call_ids: HashSet<String> = HashSet::new();
    let mut tool_output_ids: HashSet<String> = HashSet::new();

    items.extend(leading_prefixed_input_items.iter().cloned());

    if let Some(summary_text) = summary_text
        .map(str::trim)
        .filter(|value| !value.is_empty())
    {
        items.push(to_message_item(
            "system",
            &Value::String(summary_text.to_string()),
            force_text,
        ));
    }

    if include_tool_items {
        for msg in history {
            if msg.role == "tool" {
                if let Some(call_id) = msg
                    .tool_call_id
                    .as_deref()
                    .map(str::trim)
                    .filter(|value| !value.is_empty())
                {
                    tool_output_ids.insert(call_id.to_string());
                }
            }
        }
    }

    for msg in history {
        if msg.skip_in_input {
            continue;
        }

        if matches!(
            msg.role.as_str(),
            "user" | "assistant" | "system" | "developer"
        ) {
            let content = Value::String(msg.content.clone());
            let message_item = if msg.role == "assistant" {
                to_message_item_with_reasoning(
                    msg.role.as_str(),
                    &content,
                    msg.reasoning.as_deref(),
                    force_text,
                )
            } else {
                to_message_item(msg.role.as_str(), &content, force_text)
            };
            items.push(message_item);

            if include_tool_items && msg.role == "assistant" {
                for tc in extract_message_tool_calls(msg.tool_calls.as_ref(), msg.metadata.as_ref())
                {
                    let call_id = extract_tool_call_id(&tc).unwrap_or("").to_string();
                    if call_id.is_empty() || !tool_output_ids.contains(&call_id) {
                        continue;
                    }
                    let name = extract_tool_call_name(&tc).unwrap_or("").to_string();
                    let args_str = tool_call_arguments_text(&tc);
                    tool_call_ids.insert(call_id.clone());
                    items.push(build_function_call_item(
                        call_id.as_str(),
                        name.as_str(),
                        args_str.as_str(),
                    ));
                }
            }
            continue;
        }

        if msg.role == "tool" && include_tool_items {
            if let Some(call_id) = msg
                .tool_call_id
                .as_deref()
                .map(str::trim)
                .filter(|value| !value.is_empty())
            {
                if tool_call_ids.contains(call_id) {
                    let output = cap_tool_output(msg.content.as_str());
                    items.push(build_function_call_output_item(call_id, output.as_str()));
                }
            }
        }
    }

    splice_current_input_items(&mut items, current_input_items);
    items.extend(trailing_prefixed_input_items.iter().cloned());
    items
}

pub fn splice_current_input_items(items: &mut Vec<Value>, current_input_items: &[Value]) {
    if current_input_items.is_empty() {
        return;
    }

    if let Some(index) = items.iter().rposition(|item| {
        item.get("type").and_then(|value| value.as_str()) == Some("message")
            && item.get("role").and_then(|value| value.as_str()) == Some("user")
    }) {
        items.splice(index..=index, current_input_items.iter().cloned());
        return;
    }

    items.extend_from_slice(current_input_items);
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::{
        append_responses_history_items, build_stateless_history_items_with_output_cap,
        splice_current_input_items, StatelessHistoryMessage,
    };

    #[test]
    fn appending_a_tool_turn_moves_the_existing_image_without_copying_it() {
        let input = json!([{"role":"user","content":[{"type":"input_image","image_url":"a".repeat(512 * 1024)}]}]);
        let pixels = input[0]["content"][0]["image_url"]
            .as_str()
            .unwrap()
            .as_ptr();
        let history =
            append_responses_history_items(input, &[json!({"type":"function_call"})], &[]);
        let image = history[0]["content"][0]["image_url"].as_str().unwrap();
        assert_eq!(image.len(), 512 * 1024);
        assert_eq!(pixels, image.as_ptr());
    }

    #[test]
    fn stateless_responses_history_keeps_complete_output_and_prunes_compacted_prefix() {
        let history = append_responses_history_items(
            json!([{"type":"message","role":"user","content":"old"}]),
            &[
                json!({"type":"compaction","id":"cmp_1","encrypted_content":"opaque"}),
                json!({"type":"reasoning","encrypted_content":"encrypted"}),
                json!({"type":"function_call","call_id":"call_1","name":"read","arguments":"{}"}),
            ],
            &[json!({"type":"function_call_output","call_id":"call_1","output":"ok"})],
        );

        let items = history.as_array().expect("history array");
        assert_eq!(items.len(), 4);
        assert_eq!(items[0]["type"], "compaction");
        assert_eq!(items[1]["type"], "reasoning");
        assert_eq!(items[2]["type"], "function_call");
        assert_eq!(items[3]["type"], "function_call_output");
    }

    #[test]
    fn splice_current_input_items_replaces_latest_user_in_place() {
        let mut items = vec![
            json!({
                "type": "message",
                "role": "system",
                "content": [{"type": "input_text", "text": "[summary]"}]
            }),
            json!({
                "type": "message",
                "role": "user",
                "content": [{"type": "input_text", "text": "old user"}]
            }),
            json!({
                "type": "message",
                "role": "assistant",
                "content": [{"type": "output_text", "text": "calling tool"}]
            }),
            json!({
                "type": "function_call",
                "call_id": "call_1"
            }),
            json!({
                "type": "function_call_output",
                "call_id": "call_1"
            }),
        ];

        splice_current_input_items(
            &mut items,
            &[json!({
                "type": "message",
                "role": "user",
                "content": [{"type": "input_text", "text": "new user"}]
            })],
        );

        assert_eq!(
            items,
            vec![
                json!({
                    "type": "message",
                    "role": "system",
                    "content": [{"type": "input_text", "text": "[summary]"}]
                }),
                json!({
                    "type": "message",
                    "role": "user",
                    "content": [{"type": "input_text", "text": "new user"}]
                }),
                json!({
                    "type": "message",
                    "role": "assistant",
                    "content": [{"type": "output_text", "text": "calling tool"}]
                }),
                json!({
                    "type": "function_call",
                    "call_id": "call_1"
                }),
                json!({
                    "type": "function_call_output",
                    "call_id": "call_1"
                }),
            ]
        );
    }

    #[test]
    fn splice_current_input_items_appends_when_history_has_no_user() {
        let mut items = vec![json!({
            "type": "message",
            "role": "system",
            "content": [{"type": "input_text", "text": "[summary]"}]
        })];

        splice_current_input_items(
            &mut items,
            &[json!({
                "type": "message",
                "role": "user",
                "content": [{"type": "input_text", "text": "hello"}]
            })],
        );

        assert_eq!(items.len(), 2);
        assert_eq!(
            items[1].get("role").and_then(|value| value.as_str()),
            Some("user")
        );
    }

    #[test]
    fn build_stateless_history_items_reconstructs_tool_exchange() {
        let history = vec![
            StatelessHistoryMessage {
                role: "assistant".to_string(),
                content: "calling tool".to_string(),
                tool_calls: Some(json!([{
                    "id": "call_1",
                    "type": "function",
                    "function": {"name": "demo.search", "arguments": "{\"q\":\"rust\"}"}
                }])),
                ..StatelessHistoryMessage::default()
            },
            StatelessHistoryMessage {
                role: "tool".to_string(),
                content: "tool result long".to_string(),
                tool_call_id: Some("call_1".to_string()),
                ..StatelessHistoryMessage::default()
            },
        ];

        let items = build_stateless_history_items_with_output_cap(
            &[],
            &[],
            Some("summary"),
            &history,
            &[json!({
                "type":"message",
                "role":"user",
                "content":[{"type":"input_text","text":"hello"}]
            })],
            true,
            false,
            |_| "trimmed".to_string(),
        );

        assert!(items.iter().any(|item| {
            item.get("type").and_then(|value| value.as_str()) == Some("function_call")
                && item.get("call_id").and_then(|value| value.as_str()) == Some("call_1")
        }));
        assert!(items.iter().any(|item| {
            item.get("type").and_then(|value| value.as_str()) == Some("function_call_output")
                && item.get("output").and_then(|value| value.as_str()) == Some("trimmed")
        }));
    }
}
