// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! Main Chat discovery is scoped to a Run. A generated summary must never
//! decide whether a skill is authorized. The actual gate stays in the Host.
use chatos_local_agent_protocol::LocalAgentRunClaim;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};

const STATE: &str = "main_chat_discovery";

#[derive(Default, Serialize, Deserialize)]
struct Discovery {
    // Fingerprints live only in the private request checkpoint, not in the prompt.
    sources: BTreeMap<String, String>,
    empty_queries: BTreeMap<String, String>,
    active: BTreeMap<String, String>,
    repeated: BTreeSet<String>,
}

fn fingerprint(input: &Value) -> String {
    format!("{:x}", Sha256::digest(input.to_string().as_bytes()))
}

impl Discovery {
    // Only deterministic disclosures and empty task searches count. A poll of a
    // live Task, an approval, a write or a new page must never trip this guard.
    fn observe(&mut self, call: &Value, items: &mut [Value]) -> bool {
        if call["status"] != "succeeded" || call["side_effecting"] == true {
            return false;
        }
        let Some(id) = call["call_id"].as_str() else {
            return false;
        };
        let Some(item) = items
            .iter_mut()
            .rev()
            .find(|i| i["type"] == "function_call_output" && i["call_id"] == id)
        else {
            return false;
        };
        let result = &call["result"];
        let args = &call["arguments"];
        let name = &call["tool_name"];
        let (table, signature) = match name.as_str() {
            Some("agent_skill_activate") if result["activated"] == true => {
                let Some(skill) = result["skill_ref"].as_str() else {
                    return false;
                };
                if args["skill_ref"] != skill || !result["instructions_sha256"].is_string() {
                    return false;
                }
                let signature = fingerprint(&json!([
                    name,
                    args,
                    result["bundle_revision"],
                    result["instructions_sha256"]
                ]));
                if !self.sources.contains_key(&signature) {
                    self.active.insert(skill.to_owned(), id.to_owned());
                }
                (&mut self.sources, signature)
            }
            Some("agent_skill_read_resource") if result["sha256"].is_string() => {
                let Some(path) = result["relative_path"].as_str() else {
                    return false;
                };
                if args["relative_path"] != path || args["skill_ref"] != result["skill_ref"] {
                    return false;
                }
                let signature = fingerprint(&json!([
                    name,
                    args,
                    result["bundle_revision"],
                    result["sha256"],
                    result["offset"],
                    result["returned_chars"]
                ]));
                (&mut self.sources, signature)
            }
            Some("list_tasks") if result.as_array().is_some_and(Vec::is_empty) => {
                (&mut self.empty_queries, fingerprint(args))
            }
            _ => return false,
        };
        if let Some(source) = table.get(&signature) {
            if name != "list_tasks" {
                item["output"] = json!({
                    "type":"already_disclosed", "source_call_id":source, "source_tool_name":name,
                    "skill_ref":result["skill_ref"], "relative_path":result["relative_path"],
                    "guidance":"Already loaded in this Run. Continue the task. Query the original call for exact details if needed."
                }).to_string().into();
            }
            return true;
        }
        table.insert(signature, id.to_owned());
        false
    }
}

pub(super) fn prepare(claim: &LocalAgentRunClaim, items: &mut Vec<Value>, tools: &mut Vec<Value>) {
    let marker = |v: &Value| v["role"] == "system" && v["_meta"][STATE].is_object();
    // A wire retry already has this batch's projected input. Don't count it twice.
    let retry = claim.run.model_attempt > 1 && claim.run.checkpoint["retry_input_items"].is_array();
    let previous = if retry {
        items.iter().find(|i| marker(i))
    } else {
        claim.run.checkpoint["response"]["request_input_items"]
            .as_array()
            .and_then(|history| history.iter().find(|i| marker(i)))
    };
    let mut state: Discovery = previous
        .and_then(|v| serde_json::from_value(v["_meta"][STATE].clone()).ok())
        .unwrap_or_default();
    if retry {
        tools.retain(|t| !super::tool_name(t).is_some_and(|n| state.repeated.contains(n)));
        return;
    }
    let continuation = claim
        .run
        .continuation_input
        .as_ref()
        .unwrap_or(&Value::Null);
    let calls = continuation["invocations"]
        .as_array()
        .map(Vec::as_slice)
        .unwrap_or_default();
    let mut repeated = !calls.is_empty()
        && continuation["type"] == "tool_results"
        && !continuation["guidance"]
            .as_array()
            .is_some_and(|v| !v.is_empty());
    let mut reset_queries = !repeated;
    for call in calls {
        repeated &= state.observe(call, items);
        reset_queries |= match call["tool_name"].as_str() {
            Some("agent_skill_activate" | "agent_skill_read_resource") => false,
            Some("list_tasks") => !call["result"].as_array().is_some_and(Vec::is_empty),
            _ => true,
        };
    }
    if reset_queries {
        state.empty_queries.clear();
    }
    if repeated {
        // Pause just the repeated discovery tools until another action or
        // user message. Keep execution and original-result queries available.
        state.repeated.extend(
            calls
                .iter()
                .filter_map(|v| v["tool_name"].as_str().map(str::to_owned)),
        );
        tools.retain(|t| !super::tool_name(t).is_some_and(|n| state.repeated.contains(n)));
    } else {
        state.repeated.clear();
    }
    items.retain(|v| !marker(v));
    if state.sources.is_empty() && state.empty_queries.is_empty() {
        return;
    }
    let guidance = if repeated {
        "These discoveries repeated unchanged results. Continue with a different operation or explain the blocker. Query the original call for missing details."
    } else {
        "Skills listed here remain active for this Run. Use tool_result_query on the original call ID for missing details. This record grants no permissions."
    };
    let content = json!({
        "type":"run_discovery", "active_skills_by_ref":state.active, "guidance":guidance
    });
    // Keep the latest live user request and its tool call/output pairs intact.
    let index = items
        .iter()
        .rposition(|v| v["type"] == "compaction")
        .map_or(0, |i| i + 1);
    items.insert(
        index,
        json!({"type":"message","role":"system","content":content.to_string(),
        "_meta":{(STATE):state}}),
    );
}
