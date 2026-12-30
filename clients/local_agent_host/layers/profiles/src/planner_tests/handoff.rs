use super::*;

#[tokio::test]
async fn independent_model_and_policy_reads_overlap_and_revalidate_the_owner() {
    struct Reads(tokio::sync::Barrier);

    #[async_trait]
    impl LocalModelRuntimeResolver for Reads {
        async fn resolve_model_runtime(
            &self,
            owner: &str,
            model: &str,
            revision: &str,
        ) -> Result<TransientLocalModelRuntime, String> {
            self.0.wait().await;
            OwnerCheckingModelResolver
                .resolve_model_runtime(owner, model, revision)
                .await
        }
    }

    #[async_trait]
    impl LocalCapabilityResolver for Reads {
        async fn resolve_capabilities(
            &self,
            owner: &str,
            profile: &str,
            policy: &str,
        ) -> Result<ResolvedLocalCapabilities, String> {
            self.0.wait().await;
            OwnerCheckingCapabilityResolver
                .resolve_capabilities(owner, profile, policy)
                .await
        }
    }

    let reads = Arc::new(Reads(tokio::sync::Barrier::new(2)));
    let planner = ControlPlaneLocalAiStepPlanner::main_chat(reads.clone(), reads);
    let mut current = claim(Value::Null, None);
    for authorized in [true, false] {
        if !authorized {
            current.run.owner_user_id = "other".into();
        }
        let result =
            tokio::time::timeout(Duration::from_secs(3), planner.prepare_ai_step(&current))
                .await
                .expect("both independent lookups must be polled");
        assert_eq!(result.is_ok(), authorized);
    }
}

#[test]
fn failed_plugin_diagnosis_reaches_actual_function_call_output() {
    for profile in [MAIN_CHAT_PROFILE_KEY, TASK_EXECUTION_PROFILE_KEY] {
        let mut claim = claim(
            json!({"response": {
                "request_input_items": [{"role": "user", "content": "browse"}],
                "response_output_items": [{"type": "function_call", "call_id": "call-1", "name": "capability_invoke", "arguments": "{}"}]
            }}),
            Some(json!({"type": "tool_results", "invocations": [{
                "call_id": "call-1", "tool_name": "capability_invoke", "status": "failed",
                "error": "native_tool_reported_error",
                "result": {"content": {"content": [{"type": "text", "text": "no browser session is bound; call browser_session_open first"}]}, "is_error": true}
            }]})),
        );
        claim.run.profile_key = profile.to_string();
        let (items, _) = durable_step_input(&claim, "message").unwrap();
        let output = items
            .iter()
            .find(|item| item["type"] == "function_call_output")
            .unwrap();
        assert_eq!(output["call_id"], "call-1");
        assert_eq!(output["output"], "native_tool_reported_error\nno browser session is bound; call browser_session_open first");
    }
}

#[test]
fn reconstructs_tool_results_from_checkpoint_and_continuation() {
    let claim = claim(
        json!({"response": {
            "request_input_items": [{"role": "user", "content": "hello"}],
            "response_output_items": [{"type": "function_call", "call_id": "call-1"}]
        }}),
        Some(json!({
            "type": "tool_results",
            "invocations": [{
                "call_id": "call-1",
                "tool_name": "read_file",
                "status": "succeeded",
                "result": {"content": "ok"}
            }]
        })),
    );
    let (items, reason) = durable_step_input(&claim, "message").expect("input");
    assert_eq!(reason, "tool_results");
    assert_eq!(
        items.last().and_then(|item| item.get("call_id")),
        Some(&json!("call-1"))
    );
    assert_eq!(
        items.last().and_then(|item| item.get("type")),
        Some(&json!("function_call_output"))
    );
}

#[test]
fn reconstructs_wrapped_mcp_images_as_model_input_from_durable_continuation() {
    let checkpoint = json!({"response": {
        "request_input_items": [{"role": "user", "content": "observe"}],
        "response_output_items": [{
            "type": "function_call",
            "call_id": "call-visual",
            "name": "capability_invoke",
            "arguments": "{}"
        }]
    }});
    let continuation = json!({
        "type": "tool_results",
        "invocations": [{
            "call_id": "call-visual",
            "tool_name": "capability_invoke",
            "status": "succeeded",
            "result": {
                "content": {
                    "content": [
                        {"type": "text", "text": "Active application: ChatOS"},
                        {"type": "image", "data": "/9j/AA==", "mimeType": "image/jpeg"}
                    ],
                    "structuredContent": {
                        "activeApplication": {"name": "ChatOS"}
                    }
                },
                "is_error": false
            }
        }]
    });

    let (items, reason) = durable_step_input(&claim(checkpoint, Some(continuation)), "message")
        .expect("durable Visual continuation");

    assert_eq!(reason, "tool_results");
    let output = items
        .iter()
        .find(|item| item["type"] == "function_call_output")
        .expect("function output");
    assert_eq!(output["call_id"], "call-visual");
    assert_eq!(output["output"], "Active application: ChatOS");
    let image = items
        .iter()
        .find(|item| item["type"] == "message" && item["role"] == "user")
        .and_then(|item| item["content"].as_array())
        .and_then(|content| content.first())
        .expect("transient image input");
    assert_eq!(image["type"], "input_image");
    assert_eq!(image["image_url"], "data:image/jpeg;base64,/9j/AA==");
}

#[tokio::test]
async fn main_chat_receives_the_program_owned_composer_capability_contract() {
    let planner = ControlPlaneLocalAiStepPlanner::main_chat(
        OwnerCheckingModelResolver,
        ManagedFollowupCapabilities,
    );
    let mut selected = claim(Value::Null, None);
    selected.run.input = json!({
        "message": "整理成正式文档",
        "explicit_capability_selection": {
            "kind": "plugin",
            "plugin_key": "document-plugin",
            "component_key": "document-mcp",
            "display_name": "Document"
        }
    });

    let prepared = planner
        .prepare_ai_step(&selected)
        .await
        .expect("prepare explicit composer selection");
    let contract = prepared
        .request
        .prefixed_input_items
        .iter()
        .find_map(|item| {
            let value: Value = serde_json::from_str(item["content"].as_str()?).ok()?;
            (value["type"] == "user_selected_capability_contract").then_some(value)
        })
        .expect("program-owned selection contract");
    assert_eq!(contract["required_capability"], "selected_plugin");
    assert!(contract.get("delivery_route").is_none());
    assert_eq!(contract["selection"]["plugin_key"], "document-plugin");
    let guidance = contract["guidance"].as_str().unwrap();
    assert!(guidance.contains("user selected this Plugin"));
}

#[tokio::test]
async fn composer_selected_plugin_keeps_available_survey_tools() {
    let planner = ControlPlaneLocalAiStepPlanner::main_chat(
        OwnerCheckingModelResolver,
        ManagedFollowupCapabilities,
    )
    .with_local_tools(vec![
        json!({
            "type": "function",
            "name": "create_task",
            "parameters": {"type": "object", "properties": {}}
        }),
        json!({
            "type": "function",
            "name": "requirement_survey_create",
            "parameters": {"type": "object", "properties": {}}
        }),
        json!({
            "type": "function",
            "name": "requirement_plan_save",
            "parameters": {"type": "object", "properties": {}}
        }),
    ])
    .expect("local Main Chat tools");
    let mut selected = claim(Value::Null, None);
    selected.run.input = json!({
        "message": "帮我设计咖啡店活动网页首屏",
        "explicit_capability_selection": {
            "kind": "plugin",
            "plugin_key": "chatos-web-design-scout@chatos-marketplace",
            "component_key": "design-scout-mcp",
            "display_name": "Web Design Scout"
        }
    });

    let prepared = planner
        .prepare_ai_step(&selected)
        .await
        .expect("prepare explicit Plugin selection");
    let tool_names = prepared
        .request
        .model_request
        .tools
        .iter()
        .filter_map(|tool| {
            tool.get("name")
                .and_then(Value::as_str)
                .or_else(|| tool.pointer("/function/name").and_then(Value::as_str))
        })
        .collect::<Vec<_>>();

    assert!(tool_names.contains(&"create_task"));
    assert!(tool_names.contains(&"requirement_survey_create"));
    assert!(tool_names.contains(&"requirement_plan_save"));
}

#[tokio::test]
async fn successful_task_handoff_forces_one_tool_free_natural_acknowledgement() {
    let planner = ControlPlaneLocalAiStepPlanner::main_chat(
        OwnerCheckingModelResolver,
        OwnerCheckingCapabilityResolver,
    )
    .with_local_tools(vec![json!({
        "type": "function",
        "name": "wait_for_task_completion",
        "parameters": {"type": "object", "properties": {}}
    })])
    .expect("Task tool");
    let handoff = claim(
        json!({"response": {
            "request_input_items": [{"role": "user", "content": "build it"}],
            "response_output_items": [{
                "type": "function_call",
                "call_id": "call-handoff",
                "name": "wait_for_task_completion",
                "arguments": "{}"
            }]
        }}),
        Some(json!({
            "type": "tool_results",
            "invocations": [{
                "call_id": "call-handoff",
                "tool_name": "wait_for_task_completion",
                "status": "succeeded",
                "result": {"accepted": true, "mode": "background"}
            }]
        })),
    );

    let prepared = planner
        .prepare_ai_step(&handoff)
        .await
        .expect("prepare handoff acknowledgement");

    assert!(prepared.request.model_request.tools.is_empty());
    let guidance = prepared
        .request
        .current_input_items
        .last()
        .expect("handoff guidance");
    assert_eq!(guidance["role"], "system");
    let fact: Value = serde_json::from_str(guidance["content"].as_str().unwrap()).unwrap();
    assert_eq!(
        fact,
        json!({"type": "continued_work_accepted", "accepted": true})
    );
}

#[tokio::test]
async fn legacy_report_without_a_body_keeps_available_tools() {
    let planner = ControlPlaneLocalAiStepPlanner::task_execution(
        OwnerCheckingModelResolver,
        OwnerCheckingCapabilityResolver,
    )
    .with_local_tools(vec![
        json!({"type": "function", "name": "read_file", "parameters": {}}),
        json!({
            "type": "function",
            "name": "task_run_process_report_outcome",
            "parameters": {}
        }),
    ])
    .expect("Task tools");
    let mut reported = claim(
        json!({"response": {
            "request_input_items": [{"role": "user", "content": "do the work"}],
            "response_output_items": [{
                "type": "function_call",
                "call_id": "call-outcome",
                "name": "task_run_process_report_outcome",
                "arguments": "{\"status\":\"succeeded\",\"reason\":\"done\"}"
            }]
        }}),
        Some(json!({
            "type": "tool_results",
            "invocations": [{
                "call_id": "call-outcome",
                "tool_name": "task_run_process_report_outcome",
                "status": "succeeded",
                "result": {"reported": true}
            }]
        })),
    );
    reported.run.profile_key = TASK_EXECUTION_PROFILE_KEY.to_string();
    reported.run.owner_entity_type = "task".to_string();
    reported.run.owner_entity_id = "task-1".to_string();
    reported.run.input = json!({
        "prompt": "do the work",
        "tool_options": {
            "requires_execution": false,
            "enabled_builtin_kinds": ["CodeMaintainerRead"],
            "plugin_hints": []
        }
    });

    let prepared = planner
        .prepare_ai_step(&reported)
        .await
        .expect("prepare final Task response");

    assert!(!prepared.request.model_request.tools.is_empty());
}

#[tokio::test]
async fn guidance_after_handoff_keeps_task_control_tools_and_latest_intent() {
    let planner = ControlPlaneLocalAiStepPlanner::main_chat(
        OwnerCheckingModelResolver,
        OwnerCheckingCapabilityResolver,
    )
    .with_local_tools(vec![json!({
        "type": "function", "name": "cancel_task", "parameters": {}
    })])
    .expect("task control tools");
    let prepared = planner.prepare_ai_step(&claim(
        json!({"response": {
            "request_input_items": [{"role": "user", "content": "publish it"}],
            "response_output_items": [{
                "type": "function_call", "call_id": "handoff",
                "name": "wait_for_task_completion", "arguments": "{}"
            }]
        }}),
        Some(json!({
            "type": "tool_results",
            "invocations": [{
                "call_id": "handoff", "tool_name": "wait_for_task_completion",
                "status": "succeeded", "result": {"accepted": true}
            }],
            "guidance": [{"message_id": "guidance-1", "message": "Stop, do not publish", "attachments": []}]
        })),
    )).await.expect("handle latest guidance instead of closing handoff");
    assert!(prepared
        .request
        .model_request
        .tools
        .iter()
        .any(|tool| tool["name"] == "cancel_task"));
    assert_eq!(
        prepared.request.current_input_items.last().unwrap()["content"],
        "Stop, do not publish"
    );
    assert_eq!(prepared.reason, "tool_results_with_guidance");
    // Behavioral policy is supplied by the managed capability snapshot, not Rust.
    assert!(prepared.request.model_request.instructions.is_none());
}

#[test]
fn failed_or_unaccepted_wait_does_not_close_the_main_chat_tool_boundary() {
    assert!(!completed_async_task_handoff(Some(&json!({
        "type": "tool_results",
        "invocations": [{
            "tool_name": "wait_for_task_completion",
            "status": "failed",
            "result": {"accepted": true}
        }]
    }))));
    assert!(!completed_async_task_handoff(Some(&json!({
        "type": "tool_results",
        "invocations": [{
            "tool_name": "wait_for_task_completion",
            "status": "succeeded",
            "result": {"accepted": false}
        }]
    }))));
}
