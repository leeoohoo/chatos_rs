// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

async fn task_resume_progress(
    runtime: &LocalAgentRuntime,
    claim: &LocalAgentRunClaim,
) -> Result<Option<Value>, chatos_local_agent_runtime::LocalAgentRuntimeError> {
    let owner = &claim.run.owner_user_id;
    let run = &claim.run.run_id;
    let (descriptions, process_records) = tokio::try_join!(
        runtime.successful_tool_invocations_for_run_for_host_worker(
            owner,
            run,
            "capability_describe"
        ),
        runtime.successful_tool_invocations_for_run_for_host_worker(
            owner,
            run,
            "task_run_process_record_process"
        ),
    )?;
    Ok(resume_progress_item(
        descriptions.iter().rev().filter_map(|invocation| {
            Some((invocation.call_id.as_str(), invocation.result.as_ref()?))
        }),
        process_records.iter().filter_map(|invocation| {
            Some((invocation.call_id.as_str(), invocation.result.as_ref()?))
        }),
    ))
}

fn resume_progress_item<'a>(
    descriptions: impl Iterator<Item = (&'a str, &'a Value)>,
    process_records: impl Iterator<Item = (&'a str, &'a Value)>,
) -> Option<Value> {
    let mut known_tools = Vec::new();
    let mut seen = std::collections::HashSet::new();
    let mut schema_budget = 8_000usize;
    for (call_id, result) in descriptions {
        let response = result.get("content").unwrap_or(result);
        let (Some(plugin), Some(provider), Some(tools)) = (
            response["plugin_option"].as_str(),
            response["provider_id"].as_str(),
            response["tools"].as_array(),
        ) else {
            continue;
        };
        if response["disclosure_version"].as_u64() != Some(2)
            || !matches!(response["view"].as_str(), Some("tool" | "catalog"))
            || !provider.starts_with("plugin:")
        {
            continue;
        }
        for tool in tools {
            let (Some(option), Some(schema_hash)) =
                (tool["tool_option"].as_str(), tool["schema_sha256"].as_str())
            else {
                continue;
            };
            if tool["invocation_mode"].as_str() != Some("capability_invoke")
                || schema_hash.len() != 64
                || !schema_hash.bytes().all(|byte| byte.is_ascii_hexdigit())
                || !tool["input_schema"].is_object()
                || !seen.insert((plugin, option))
            {
                continue;
            }
            let entry = json!({
                "plugin_option": plugin,
                "tool_option": option,
                "name": tool["name"],
                "schema_sha256": schema_hash,
                "required_skill_refs": tool["required_skill_refs"],
                "skill_gate": tool["skill_gate"],
                "input_schema": tool["input_schema"],
                "source_call_id": call_id,
            });
            let bytes = entry.to_string().len();
            if bytes <= schema_budget {
                schema_budget -= bytes;
                known_tools.push(entry);
            }
        }
    }

    let mut acceptance = std::collections::BTreeMap::new();
    for (call_id, result) in process_records {
        if result["recorded"].as_bool() != Some(true) {
            continue;
        }
        if result["operation"].as_str() == Some("clear") {
            acceptance.clear();
            continue;
        }
        let Some(checks) = result["acceptance_checks"].as_array() else {
            continue;
        };
        for check in checks {
            if let (Some(index), Some(status)) =
                (check["criterion_index"].as_u64(), check["status"].as_str())
            {
                let evidence = check["evidence"]
                    .as_str()
                    .map(|text| text.chars().take(300).collect::<String>());
                acceptance.insert(
                    index,
                    json!({
                        "criterion_index": index, "status": status, "evidence": evidence,
                        "source_call_id": call_id
                    }),
                );
            }
        }
    }
    if known_tools.is_empty() && acceptance.is_empty() {
        return None;
    }
    Some(message_item("system", Value::String(json!({
        "type": "task_resume_progress",
        "previously_disclosed_plugin_tools": known_tools,
        "worker_recorded_acceptance": acceptance.into_values().take(24).collect::<Vec<_>>(),
        "guidance": "Continue the next unfinished acceptance check. These are records from this Run. Use previously disclosed tool definitions directly if applicable, subject to the current Skill and approval gates. Rediscover an option if the provider reports that it changed. Recorded check statuses are the worker's prior progress, with source references for verification."
    }).to_string())))
}

#[cfg(test)]
#[test]
fn resume_progress_uses_latest_check_and_only_appears_once_after_compaction() {
    let old =
        json!({"recorded":true,"acceptance_checks":[{"criterion_index":0,"status":"pending"}]});
    let latest = json!({"recorded":true,"acceptance_checks":[{"criterion_index":0,"status":"passed","evidence":"Screenshot abc"}]});
    let disclosed = json!({"content":{
        "provider_id":"plugin:browser:cdp", "plugin_option":"plugin_1",
        "disclosure_version":2, "view":"catalog",
        "tools":[
            {"name":"browser_screenshot","tool_option":"tool_1","invocation_mode":"capability_invoke",
             "schema_sha256":"a".repeat(64),"input_schema":{"type":"object"},"required_skill_refs":["plugin-skill:plugin_1:browser"]},
            {"name":"browser_click","tool_option":"tool_2","invocation_mode":"capability_invoke"},
        ]
    }});
    let item = resume_progress_item(
        [("describe-1", &disclosed)].into_iter(),
        [("old", &old), ("new", &latest)].into_iter(),
    )
    .unwrap();
    let progress: Value = serde_json::from_str(item["content"].as_str().unwrap()).unwrap();
    assert_eq!(
        progress["worker_recorded_acceptance"][0]["source_call_id"],
        "new"
    );
    let tools = progress["previously_disclosed_plugin_tools"].as_array().unwrap();
    assert_eq!(tools.len(), 1);
    assert_eq!(tools[0]["name"], "browser_screenshot");
    assert_eq!(tools[0]["input_schema"]["type"], "object");
    let mut items = vec![json!({"type":"compaction"})];
    reassert_after_latest_compaction(&mut items, &item, "task_resume_progress");
    reassert_after_latest_compaction(&mut items, &item, "task_resume_progress");
    assert_eq!(items.len(), 2);
    items.push(json!({"type":"compaction"}));
    assert!(needs_context_after_compaction(
        &items,
        "task_resume_progress"
    ));
}
