use super::*;

#[test]
fn main_chat_plugin_schema_size_is_constant_for_single_and_batch_dispatch() {
    let search = chatos_local_agent_protocol::SEARCH_TASK_PLUGINS_TOOL_NAME;
    let project = |count: usize| {
        let catalog: Vec<_> = (0..count).map(|i| json!({
            "title": format!("Private plugin {i}"),
            "properties": {"plugin_key":{"const":format!("plugin-{i}")}, "component_key":{"const":"mcp"}}
        })).collect();
        let hints =
            json!({"type":"array", "maxItems":16, "uniqueItems":true, "items":{"oneOf":catalog}});
        let tools = |schema: Value| {
            vec![
                json!({"name":"create_task","parameters":{"properties":{"plugin_hints":schema}}}),
                json!({"name":"create_tasks_with_prerequisites","parameters":{"properties":{
                    "tasks":{"items":{"properties":{"plugin_hints":schema}}}
                }}}),
            ]
        };
        let mut local = tools(
            json!({"type":"array","items":{"type":"object","required":["plugin_key","component_key"]}}),
        );
        local.push(json!({"name":search}));
        merge_local_tools(tools(hints), &local, &[]).unwrap()
    };
    let single = project(1);
    assert_eq!(single, project(101));
    assert_eq!(single.len(), 3);
    assert_eq!(single[2]["name"], search);
    assert_eq!(
        single[0]["parameters"]["properties"]["plugin_hints"]["maxItems"],
        16
    );
    assert_eq!(
        single[0]["parameters"]["properties"]["plugin_hints"],
        single[1]["parameters"]["properties"]["tasks"]["items"]["properties"]["plugin_hints"]
    );
    assert!(!json!(single).to_string().contains("Private plugin"));
    assert!(!project(0).iter().any(|tool| tool["name"] == search));
}

#[tokio::test]
async fn selected_plugin_scope_does_not_invent_deliverables_after_history_truncation() {
    let planner = ControlPlaneLocalAiStepPlanner::task_execution(
        OwnerCheckingModelResolver,
        OwnerCheckingCapabilityResolver,
    );
    for checkpoint in [
        Value::Null,
        json!({"request_input_items": [], "conversation_memory": []}),
    ] {
        let mut task_claim = claim(checkpoint, None);
        task_claim.run.profile_key = TASK_EXECUTION_PROFILE_KEY.to_string();
        task_claim.run.owner_entity_type = "task".to_string();
        task_claim.run.owner_entity_id = "task-1".to_string();
        task_claim.run.input = json!({
            "prompt": "create the solution plan",
            "tool_options": {
                "requires_execution": true,
                "enabled_builtin_kinds": ["Notepad"],
                "plugin_hints": [{
                    "plugin_key": "chatos-solution-studio@chatos-marketplace",
                    "component_key": "solution-authoring-mcp",
                    "reason": "persist the traceable requirements and execution plan"
                }]
            }
        });

        let prepared = planner.prepare_ai_step(&task_claim).await.unwrap();
        let contract = prepared
            .request
            .prefixed_input_items
            .iter()
            .filter_map(|item| item["content"].as_str())
            .filter_map(|content| serde_json::from_str::<Value>(content).ok())
            .find(|content| content["type"] == "task_selected_plugin_contract")
            .expect("program-owned selected Plugin contract");
        assert_eq!(
            contract["completion_basis"],
            "task_objective_and_acceptance_criteria"
        );
        assert!(contract.get("delivery_route").is_none());
        assert_eq!(
            contract["selected_plugins"][0]["plugin_key"],
            "chatos-solution-studio@chatos-marketplace"
        );
        let guidance = contract["guidance"].as_str().unwrap();
        assert!(guidance.contains("does not make a persisted screenshot mandatory"));
        assert!(guidance.contains("fallback actually satisfies the criteria"));
        assert!(guidance.contains("create and verify that deliverable there"));
        assert!(guidance.contains("an unrelated successful tool call"));
    }
}

#[tokio::test]
async fn task_retry_instructions_are_sent_as_fresh_program_owned_context() {
    let planner = ControlPlaneLocalAiStepPlanner::task_execution(
        OwnerCheckingModelResolver,
        OwnerCheckingCapabilityResolver,
    );
    let mut task_claim = claim(Value::Null, None);
    task_claim.run.profile_key = TASK_EXECUTION_PROFILE_KEY.to_string();
    task_claim.run.owner_entity_type = "task".to_string();
    task_claim.run.owner_entity_id = "task-1".to_string();
    task_claim.run.input = json!({
        "prompt": "review the solution",
        "retry_instructions": ["重新读取完整方案，不要复用上一次的截断结论"],
        "tool_options": {
            "requires_execution": false,
            "enabled_builtin_kinds": [],
            "plugin_hints": []
        }
    });

    let prepared = planner
        .prepare_ai_step(&task_claim)
        .await
        .expect("prepare retried Task step");

    let retry_context = prepared
        .request
        .prefixed_input_items
        .iter()
        .filter_map(|item| item["content"].as_str())
        .filter_map(|content| serde_json::from_str::<Value>(content).ok())
        .find(|content| content["type"] == "task_retry_context")
        .expect("program-owned retry context");
    assert_eq!(
        retry_context["instructions"],
        json!(["重新读取完整方案，不要复用上一次的截断结论"])
    );
    assert_eq!(retry_context["fresh_evidence_required"], true);
    assert!(retry_context.get("prior_attempts").is_none());

    task_claim.run.input["agent_direct_room_id"] = json!("room");
    task_claim.run.input["retry_instructions"] =
        json!(["Keep the service. Plan A", "Try method B"]);
    let prepared = planner.prepare_ai_step(&task_claim).await.unwrap();
    let retry = prepared
        .request
        .prefixed_input_items
        .iter()
        .filter_map(|item| item["content"].as_str())
        .filter_map(|content| serde_json::from_str::<Value>(content).ok())
        .find(|content| content["type"] == "task_retry_context")
        .unwrap();
    assert_eq!(retry["instructions"], json!(["Try method B"]));
    assert_eq!(retry["prior_attempts"], json!(["Keep the service. Plan A"]));
    assert_eq!(retry["fresh_evidence_required"], true);
}

#[test]
fn conversation_runtime_settings_override_the_snapshot_thinking_level_per_run() {
    let mut config = ModelRuntimeConfig {
        provider: "openai".to_string(),
        thinking_level: Some("medium".to_string()),
        ..ModelRuntimeConfig::default()
    };
    apply_run_thinking_level(
        &mut config,
        &json!({"runtime_settings": {
            "reasoning_enabled": true,
            "selected_thinking_level": "high"
        }}),
    )
    .expect("enabled override");
    assert_eq!(config.thinking_level.as_deref(), Some("high"));
    apply_run_thinking_level(
        &mut config,
        &json!({"runtime_settings": {
            "reasoning_enabled": false,
            "selected_thinking_level": "high"
        }}),
    )
    .expect("disabled override");
    assert_eq!(config.thinking_level.as_deref(), Some("none"));
    config.thinking_level = None;
    apply_run_thinking_level(
        &mut config,
        &json!({"runtime_settings":{
            "reasoning_enabled":false, "selected_thinking_level":"none"
        }}),
    )
    .unwrap();
    assert!(config.thinking_level.is_none());
}

#[test]
fn local_tool_definitions_replace_control_plane_copies() {
    let controlled = vec![
        json!({"name": "notepad_read_note", "description": "server"}),
        json!({"name": "notepad_delete_note"}),
        json!({"name": "read_file"}),
    ];
    let local = vec![json!({"name": "notepad_read_note", "description": "local"})];
    let merged =
        merge_local_tools(controlled, &local, &["notepad_".to_string()]).expect("merge tools");
    assert_eq!(merged.len(), 2);
    assert_eq!(merged[0]["name"], "read_file");
    assert_eq!(merged[1]["description"], "local");
}

#[test]
fn local_task_tools_keep_request_scoped_plugin_and_external_mcp_choices() {
    let mut controlled = vec![json!({
        "type": "function",
        "name": "create_task",
        "parameters": {
            "type": "object",
            "properties": {
                "plugin_hints": {
                    "type": "array",
                    "items": {"type": "object", "properties": {
                        "plugin_key": {"type": "string", "enum": ["plugin-1"]},
                        "component_key": {"type": "string", "enum": ["plugin-1-mcp"]}
                    }, "required": ["plugin_key", "component_key"]}
                },
                "external_mcp_config_ids": {
                    "type": "array",
                    "items": {"type": "string", "enum": ["mcp-1"]}
                }
            }
        }
    })];
    let local = vec![json!({
        "type": "function",
        "name": "create_task",
        "parameters": {
            "type": "object",
            "properties": {
                "title": {"type": "string"},
                "plugin_hints": {"type": "array", "maxItems": 0}
            },
            "additionalProperties": false
        }
    })];

    let merged = merge_local_tools(controlled.clone(), &local, &[]).expect("merge Task schema");

    assert_eq!(merged.len(), 1);
    assert_eq!(
        merged[0].pointer("/parameters/properties/plugin_hints/items/properties/plugin_key/enum/0"),
        Some(&json!("plugin-1"))
    );
    assert_eq!(
        merged[0].pointer("/parameters/properties/external_mcp_config_ids/items/enum/0"),
        Some(&json!("mcp-1"))
    );
    assert_eq!(
        merged[0].pointer("/parameters/additionalProperties"),
        Some(&json!(false))
    );

    controlled[0]["parameters"]["properties"]["external_mcp_config_ids"]["maxItems"] = json!(0);
    let merged =
        merge_local_tools(controlled, &local, &[]).expect("merge Task schema without MCP choices");
    assert!(merged[0]
        .pointer("/parameters/properties/external_mcp_config_ids")
        .is_none());
}

#[tokio::test]
async fn main_chat_model_request_omits_legacy_task_model_choice_and_preserves_reasoning_policy() {
    struct TaskChoiceResolver(Vec<Value>);
    #[async_trait]
    impl LocalCapabilityResolver for TaskChoiceResolver {
        async fn resolve_capabilities(
            &self,
            _owner_user_id: &str,
            _profile_key: &str,
            _capability_policy_revision: &str,
        ) -> Result<ResolvedLocalCapabilities, String> {
            Ok(ResolvedLocalCapabilities {
                tools: self.0.clone(),
                ..ResolvedLocalCapabilities::default()
            })
        }
    }
    let thinking_schema = json!({
        "type": "string", "enum": ["low", "medium", "high"]
    });
    let mut controlled = Vec::new();
    let mut local = Vec::new();
    for (name, pointer) in [
        ("create_task", "/parameters/properties"),
        (
            "create_tasks_with_prerequisites",
            "/parameters/properties/tasks/items/properties",
        ),
    ] {
        let mut tool = json!({
            "name": name,
            "parameters": {"properties": {
                "tasks": {"items": {"properties": {}}}
            }}
        });
        let properties = tool.pointer_mut(pointer).unwrap().as_object_mut().unwrap();
        properties.insert("default_model_config_id".into(), json!({"type": "string"}));
        properties.insert("thinking_level".into(), thinking_schema.clone());
        controlled.push(tool.clone());
        let properties = tool.pointer_mut(pointer).unwrap().as_object_mut().unwrap();
        properties.remove("default_model_config_id");
        properties.insert("thinking_level".into(), json!({"type": "string"}));
        properties.insert(
            "objective".into(),
            json!({"type": "string", "minLength": 1}),
        );
        local.push(tool);
    }
    let prepared = ControlPlaneLocalAiStepPlanner::main_chat(
        OwnerCheckingModelResolver,
        TaskChoiceResolver(controlled),
    )
    .with_local_tools(local.clone())
    .unwrap()
    .prepare_ai_step(&claim(Value::Null, None))
    .await
    .expect("prepare Main Chat model request");
    let merged = prepared.request.model_request.tools;
    assert_eq!(merged.len(), 2);
    for (tool, pointer) in merged.iter().zip([
        "/parameters/properties",
        "/parameters/properties/tasks/items/properties",
    ]) {
        let properties = tool.pointer(pointer).unwrap();
        assert!(properties.get("default_model_config_id").is_none());
        assert_eq!(properties["thinking_level"], thinking_schema);
        assert_eq!(properties["objective"]["minLength"], 1);
    }
    // Legacy snapshots without choices must retain the local tool definitions.
    assert_eq!(merge_local_tools(vec![], &local, &[]).unwrap(), local);
}
