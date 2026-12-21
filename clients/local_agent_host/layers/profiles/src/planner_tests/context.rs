use super::*;

#[tokio::test]
async fn main_chat_receives_the_task_context_compilation_contract() {
    let prepared = ControlPlaneLocalAiStepPlanner::main_chat(
        OwnerCheckingModelResolver,
        OwnerCheckingCapabilityResolver,
    )
    .prepare_ai_step(&claim(Value::Null, None))
    .await
    .expect("prepare Main Chat context contract");
    let contract = prepared
        .request
        .prefixed_input_items
        .iter()
        .filter_map(|item| item["content"].as_str())
        .filter_map(|content| serde_json::from_str::<Value>(content).ok())
        .find(|content| content["type"] == "task_context_compilation_contract")
        .expect("program-owned Task context compilation contract");

    assert_eq!(contract["available_attachments"], json!([]));
    let guidance = contract["guidance"].as_str().expect("contract guidance");
    assert!(guidance.contains("self-contained objective"));
    assert!(guidance.contains("authorized references"));
    assert!(guidance.contains("explicitly requested checks"));
}

#[tokio::test]
async fn selected_remote_target_is_sent_on_initial_and_resumed_steps() {
    for task in [false, true] {
        let planner = if task {
            ControlPlaneLocalAiStepPlanner::task_execution(
                OwnerCheckingModelResolver,
                OwnerCheckingCapabilityResolver,
            )
        } else {
            ControlPlaneLocalAiStepPlanner::main_chat(
                OwnerCheckingModelResolver,
                OwnerCheckingCapabilityResolver,
            )
        };
        for checkpoint in [
            Value::Null,
            json!({"request_input_items": [], "conversation_memory": []}),
        ] {
            let mut current = claim(checkpoint, None);
            if task {
                current.run.profile_key = TASK_EXECUTION_PROFILE_KEY.into();
                current.run.input = json!({"prompt":"Inspect two services", "remote_connection_id":"selected-server", "tool_options":{"requires_execution":true,"enabled_builtin_kinds":["RemoteConnectionController"],"plugin_hints":[],"external_mcp_config_ids":[]}});
            } else {
                current.run.input = json!({"message":"Inspect two services", "runtime_settings":{"reasoning_enabled":false,"remote_connection_id":"selected-server"}, "remote_connection_id":"stale-server"});
            }
            let prepared = planner.prepare_ai_step(&current).await.unwrap();
            let context = prepared
                .request
                .prefixed_input_items
                .iter()
                .filter_map(|item| {
                    item["content"]
                        .as_str()
                        .and_then(|text| serde_json::from_str::<Value>(text).ok())
                })
                .find(|item| item["type"] == "bound_remote_connection_context")
                .unwrap();
            assert_eq!(context["remote_connection_id"], "selected-server");
            assert_eq!(context["target_selected"], true);
            assert!(context["guidance"].as_str().unwrap().contains("Do not ask"));
            assert!(context["guidance"]
                .as_str()
                .unwrap()
                .contains("does not replace, relocate, or invalidate the current ChatOS project"));
        }
    }
}

#[tokio::test]
async fn bound_project_is_authoritative_even_when_a_remote_server_is_selected() {
    let planner = ControlPlaneLocalAiStepPlanner::main_chat(
        OwnerCheckingModelResolver,
        OwnerCheckingCapabilityResolver,
    );
    let mut current = claim(Value::Null, None);
    current.run.input = json!({
        "message": "Inspect this project's recent commits",
        "agent_id": "jiguli",
        "project_id": "project-1",
        "project_name": "wms",
        "runtime_settings": {
            "reasoning_enabled": false,
            "remote_connection_id": "selected-server"
        }
    });

    let prepared = planner.prepare_ai_step(&current).await.unwrap();
    let context = prepared
        .request
        .prefixed_input_items
        .iter()
        .filter_map(|item| item["content"].as_str())
        .filter_map(|text| serde_json::from_str::<Value>(text).ok())
        .find(|item| item["type"] == "bound_project_context")
        .expect("program-owned bound project context");

    assert_eq!(context["project_id"], "project-1");
    assert_eq!(context["project_name"], "wms");
    assert_eq!(context["project_bound"], true);
    let guidance = context["guidance"].as_str().unwrap();
    assert!(guidance.contains("path `.` is that root"));
    assert!(guidance.contains("do not scan unrelated directories"));
    assert!(guidance.contains("remote server does not change this project binding"));
}

#[test]
fn clearing_remote_selection_does_not_restore_a_historical_target() {
    let context = bound_remote_connection_context(
        &json!({
            "runtime_settings":{"remote_connection_id":null},
            "remote_connection_id":"stale-server"
        }),
        true,
    );
    let context: Value = serde_json::from_str(context["content"].as_str().unwrap()).unwrap();
    assert_eq!(context["target_selected"], false);
    assert_eq!(context["remote_connection_id"], Value::Null);
}

#[tokio::test]
async fn requirement_plan_is_sent_each_step_outside_truncated_memory_for_main_and_task() {
    for task in [false, true] {
        let planner = if task {
            ControlPlaneLocalAiStepPlanner::task_execution(
                OwnerCheckingModelResolver,
                OwnerCheckingCapabilityResolver,
            )
        } else {
            ControlPlaneLocalAiStepPlanner::main_chat(
                OwnerCheckingModelResolver,
                OwnerCheckingCapabilityResolver,
            )
        };
        let plan = if task {
            json!({"snapshot": {"revision": 1, "markdown": "frozen v1"}, "task_scope": {"title": "review"}})
        } else {
            json!({"revision": 2, "markdown": "current v2", "confirmed_at_unix_ms": 10})
        };
        for checkpoint in [
            Value::Null,
            json!({"request_input_items": [], "conversation_memory": []}),
        ] {
            let mut current = claim(checkpoint, None);
            if task {
                current.run.profile_key = TASK_EXECUTION_PROFILE_KEY.into();
                current.run.input = json!({"prompt": "review", "acceptance_report_version":1,"acceptance_criteria":["Compare evidence"],"expected_outputs":["Review"],"final_response_max_chars":400,"source_user_message":"Review the original three checklist items verbatim.","tool_options": {"requires_execution": false, "enabled_builtin_kinds": [], "plugin_hints": []}});
            }
            current.run.input["requirement_plan"] = plan.clone();
            let prepared = planner.prepare_ai_step(&current).await.unwrap();
            if task {
                let contract = prepared
                    .request
                    .prefixed_input_items
                    .iter()
                    .filter_map(|item| item["content"].as_str())
                    .filter_map(|text| serde_json::from_str::<Value>(text).ok())
                    .find(|item| item["type"] == "task_acceptance_contract")
                    .expect("task acceptance contract");
                assert_eq!(contract["acceptance_criteria"], json!(["Compare evidence"]));
                assert_eq!(
                    contract["source_user_message"],
                    "Review the original three checklist items verbatim."
                );
            }
            assert!(prepared
                .request
                .prefixed_input_items
                .iter()
                .any(|item| item["role"] == "user"
                    && item["content"]
                        .as_str()
                        .and_then(|text| serde_json::from_str::<Value>(text).ok())
                        == Some(json!({"type": "requirement_plan_context", "plan": plan}))));
        }
    }
}

#[tokio::test]
async fn task_acceptance_contract_is_reasserted_once_after_provider_compaction() {
    let planner = ControlPlaneLocalAiStepPlanner::task_execution(
        OwnerCheckingModelResolver,
        OwnerCheckingCapabilityResolver,
    );
    let contract_input = json!({
        "prompt": "verify",
        "acceptance_report_version": 1,
        "acceptance_criteria": ["Saved", "Verified"],
        "expected_outputs": ["Result"],
        "source_user_message": "Save and verify it",
        "tool_options": {
            "requires_execution": false,
            "enabled_builtin_kinds": [],
            "plugin_hints": []
        }
    });
    let compacted_prefix = json!({"type":"compaction", "encrypted_content":"compact-v1"});
    let mut task_claim = claim(
        json!({
            "response": {
                "request_input_items": [
                    compacted_prefix.clone()
                ],
                "response_output_items": []
            }
        }),
        None,
    );
    task_claim.run.profile_key = TASK_EXECUTION_PROFILE_KEY.to_string();
    task_claim.run.owner_entity_type = "task".to_string();
    task_claim.run.input = contract_input.clone();

    let prepared = planner
        .prepare_ai_step(&task_claim)
        .await
        .expect("prepare compacted Task step");
    let reasserted = prepared
        .request
        .current_input_items
        .iter()
        .filter(|item| {
            item["content"]
                .as_str()
                .and_then(|content| serde_json::from_str::<Value>(content).ok())
                .is_some_and(|content| content["type"] == "task_acceptance_contract")
        })
        .count();
    assert_eq!(reasserted, 1);
    assert_eq!(prepared.request.current_input_items.len(), 3);
    assert_eq!(prepared.request.current_input_items[0], compacted_prefix);
    let guidance = prepared.request.current_input_items[1].clone();
    assert_eq!(guidance["role"], "system");
    assert!(message_has_json_type(&guidance, "work_guidance"));

    let contract = task_acceptance_contract_item(&contract_input, TASK_EXECUTION_PROFILE_KEY)
        .expect("frozen contract");
    task_claim.run.checkpoint = json!({
        "response": {
            "request_input_items": [
                compacted_prefix.clone(),
                guidance.clone(),
                contract.clone()
            ],
            "response_output_items": []
        }
    });
    let prepared = planner
        .prepare_ai_step(&task_claim)
        .await
        .expect("prepare already reasserted Task step");
    let retained = prepared
        .request
        .current_input_items
        .iter()
        .filter(|item| {
            item["content"]
                .as_str()
                .and_then(|content| serde_json::from_str::<Value>(content).ok())
                .is_some_and(|content| content["type"] == "task_acceptance_contract")
        })
        .count();
    assert_eq!(
        retained, 1,
        "the contract must not grow on every continuation"
    );
    assert_eq!(
        prepared.request.current_input_items,
        vec![compacted_prefix, guidance, contract],
        "the immutable cache prefix must remain byte-for-byte unchanged"
    );
}

#[tokio::test]
async fn task_execution_keeps_the_bound_workspace_root_authoritative() {
    let planner = ControlPlaneLocalAiStepPlanner::task_execution(
        OwnerCheckingModelResolver,
        OwnerCheckingCapabilityResolver,
    );
    let mut task_claim = claim(Value::Null, None);
    task_claim.run.profile_key = TASK_EXECUTION_PROFILE_KEY.to_string();
    task_claim.run.owner_entity_type = "task".to_string();
    task_claim.run.owner_entity_id = "task-1".to_string();
    task_claim.run.input = json!({
        "prompt": "list the project root",
        "tool_options": {
            "requires_execution": false,
            "enabled_builtin_kinds": [],
            "plugin_hints": []
        }
    });

    let prepared = planner
        .prepare_ai_step(&task_claim)
        .await
        .expect("prepare Task execution step");
    let instructions = prepared
        .request
        .model_request
        .instructions
        .as_deref()
        .expect("Task workspace instructions");

    assert!(instructions.contains("path `.` is the authoritative root"));
    assert!(instructions.contains("Never replace that root with a child directory"));
}

#[tokio::test]
async fn task_graph_context_is_system_owned_and_kept_after_the_cache_stable_prefix() {
    let planner = ControlPlaneLocalAiStepPlanner::task_execution(
        OwnerCheckingModelResolver,
        OwnerCheckingCapabilityResolver,
    );
    let mut task_claim = claim(Value::Null, None);
    task_claim.run.profile_key = TASK_EXECUTION_PROFILE_KEY.to_string();
    task_claim.run.owner_entity_type = "task".to_string();
    task_claim.run.owner_entity_id = "task-b".to_string();
    task_claim.run.input = json!({
        "prompt": "Implement task-b",
        "task_graph_context": {
            "graph_id": "graph-1",
            "graph_goal": "Ship the feature",
            "tasks": [
                {"task_id":"task-a","status":"running","current_task":false},
                {"task_id":"task-b","status":"ready","current_task":true}
            ]
        },
        "tool_options": {
            "requires_execution": false,
            "enabled_builtin_kinds": [],
            "plugin_hints": []
        }
    });

    let prepared = planner.prepare_ai_step(&task_claim).await.unwrap();
    let parsed = prepared
        .request
        .prefixed_input_items
        .iter()
        .enumerate()
        .filter_map(|(index, item)| {
            item["content"]
                .as_str()
                .and_then(|text| serde_json::from_str::<Value>(text).ok())
                .map(|content| (index, item, content))
        })
        .collect::<Vec<_>>();
    let clock_index = parsed
        .iter()
        .find(|(_, _, content)| content["type"] == "runtime_clock_context")
        .map(|(index, _, _)| *index)
        .unwrap();
    let (context_index, context_item, context) = parsed
        .iter()
        .find(|(_, _, content)| content["type"] == "task_graph_context")
        .unwrap();

    assert!(clock_index < *context_index);
    assert_eq!(context_item["role"], "system");
    assert_eq!(context["context"]["graph_id"], "graph-1");
    let guidance = context["guidance"].as_str().unwrap();
    assert!(guidance.contains("does not expand the current Task's objective"));
    assert!(guidance.contains("not verified delivery evidence"));
    assert!(guidance.contains("only resolved_prerequisites"));
}

#[tokio::test]
async fn multi_check_task_receives_verification_and_run_convergence_contracts() {
    let planner = ControlPlaneLocalAiStepPlanner::task_execution(
        OwnerCheckingModelResolver,
        OwnerCheckingCapabilityResolver,
    );
    let mut task_claim = claim(Value::Null, None);
    task_claim.run.profile_key = TASK_EXECUTION_PROFILE_KEY.to_string();
    task_claim.run.owner_entity_type = "task".to_string();
    task_claim.run.input = json!({
        "prompt":"verify",
        "acceptance_report_version":1,
        "acceptance_criteria":["[R1] Complete project checks"],
        "expected_outputs":["[R1] Verification report"],
        "verification_contract":{
            "subject_identity":"artifact:abc123",
            "workflow_entry":"./verify",
            "checks":[{"check_id":"compile","depends_on":[]}],
            "require_full_rerun":true
        },
        "tool_options":{"requires_execution":true,"enabled_builtin_kinds":["TerminalController"],"plugin_hints":[],"external_mcp_config_ids":[]}
    });
    let prepared = planner.prepare_ai_step(&task_claim).await.unwrap();
    let contracts = prepared
        .request
        .prefixed_input_items
        .iter()
        .filter_map(|item| item["content"].as_str())
        .filter_map(|text| serde_json::from_str::<Value>(text).ok())
        .map(|item| item["type"].as_str().unwrap_or_default().to_string())
        .collect::<Vec<_>>();
    assert!(contracts.contains(&"task_run_convergence_contract".to_string()));
    assert!(contracts.contains(&"task_verification_contract".to_string()));
}
