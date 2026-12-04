use super::*;
use axum::extract::State;
use axum::routing::post;
use axum::{Json, Router};
use chatos_ai_runtime::{build_contextual_input, AiRuntime, MemoryContextComposer};
use chatos_local_agent_protocol::{LocalAgentRunRecord, LocalAgentRunStatus};
use std::time::Duration;

#[path = "planner_attachment_tests.rs"]
mod attachment_tests;
#[path = "planner_tests/continuation.rs"]
mod continuation_tests;

struct OwnerCheckingModelResolver;

struct RouteCapabilityResolver;

fn route_tool_definition() -> Value {
    json!({
        "name":"decide_task_route",
        "parameters":{
            "type":"object",
            "properties":{
                "route":{"type":"string"},
                "reason":{"type":"string"},
                "workflow":{
                    "type":"object",
                    "properties":{
                        "relation":{"type":"string"},
                        "plan_id":{"type":"string"},
                        "revision":{"type":"integer"},
                        "markdown_sha256":{"type":"string"},
                        "binding_version":{"type":"integer"},
                        "current_user_quote":{"type":"string"}
                    },
                    "required":[
                        "relation",
                        "plan_id",
                        "revision",
                        "markdown_sha256",
                        "binding_version",
                        "current_user_quote"
                    ]
                }
            },
            "required":["route","reason"]
        }
    })
}

#[async_trait]
impl LocalCapabilityResolver for RouteCapabilityResolver {
    async fn resolve_capabilities(
        &self,
        _owner_user_id: &str,
        _profile_key: &str,
        _capability_policy_revision: &str,
    ) -> Result<ResolvedLocalCapabilities, String> {
        Ok(ResolvedLocalCapabilities {
            tools: vec![
                route_tool_definition(),
                json!({"name":"create_task","parameters":{"type":"object"}}),
            ],
            ..ResolvedLocalCapabilities::default()
        })
    }
}

struct RouteHookProvider {
    decided: bool,
}

async fn route_memory_composer(
    memory_text: &str,
) -> (MemoryContextComposer, tokio::task::JoinHandle<()>) {
    let response = json!({
        "thread_id": "conversation-1",
        "blocks": [serde_json::to_value(memory_engine_sdk::ComposeContextBlock {
            block_type: "agent_memory_recent".into(),
            text: memory_text.into(),
            ..Default::default()
        }).expect("serialize memory block")],
        "recent_records": [],
        "meta": serde_json::to_value(memory_engine_sdk::ComposeContextMeta {
            summary_count: 1,
            ..Default::default()
        }).expect("serialize memory meta")
    });
    async fn compose(State(response): State<Value>) -> Json<Value> {
        Json(response)
    }
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
        .await
        .expect("bind route memory mock");
    let address = listener.local_addr().expect("route memory mock address");
    let server = tokio::spawn(async move {
        let _ = axum::serve(
            listener,
            Router::new()
                .route("/api/memory-engine/v1/context/compose", post(compose))
                .with_state(response),
        )
        .await;
    });
    let issuer = memory_engine_sdk::RuntimeContextAssertionIssuer::new(
        "test-assertion-secret",
        "test-key",
        "test-issuer",
        "test-identity",
        60,
    )
    .expect("route memory assertion issuer");
    let composer = MemoryContextComposer::new_direct(
        format!("http://{address}"),
        Duration::from_secs(1),
        "chatos",
    )
    .expect("route memory composer")
    .with_runtime_context_assertion_provider(issuer);
    (composer, server)
}

#[async_trait]
impl LocalHookContextProvider for RouteHookProvider {
    async fn prefixed_context(&self, _claim: &LocalAgentRunClaim) -> Result<Vec<Value>, String> {
        Ok(Vec::new())
    }

    async fn main_chat_task_route_state(
        &self,
        _claim: &LocalAgentRunClaim,
    ) -> Result<LocalMainChatTaskRouteState, String> {
        Ok(LocalMainChatTaskRouteState {
            required: true,
            decided: self.decided,
        })
    }
}

#[test]
fn plugin_installer_main_chat_exposes_installer_and_attachment_tools() {
    let tools = vec![
        json!({"name": "create_task"}),
        json!({"name": "agent_skill_activate"}),
        json!({"name": "execute_command"}),
        json!({"name": "local_attachment_read"}),
        json!({"name": "plugin_installer_search_npm"}),
        json!({"name": "plugin_installer_install_npm"}),
    ];
    let scoped = main_chat_scoped_tools(tools, &json!({"conversation_id": "installer"}));
    let names = scoped.iter().filter_map(tool_name).collect::<Vec<_>>();
    assert_eq!(
        names,
        vec![
            "local_attachment_read",
            "plugin_installer_search_npm",
            "plugin_installer_install_npm"
        ]
    );
}

#[test]
fn pending_draft_removes_duplicate_survey_creation_from_main_chat() {
    let tools = vec![
        json!({"name": "requirement_survey_create"}),
        json!({"name": "requirement_plan_save"}),
        json!({"name": "create_task"}),
    ];
    let scoped = main_chat_scoped_tools(
        tools,
        &json!({
            "requirement_plan_binding": {
                "source_survey_id": "survey-current",
                "state": "pending_draft"
            }
        }),
    );
    let names = scoped.iter().filter_map(tool_name).collect::<Vec<_>>();
    assert_eq!(names, vec!["requirement_plan_save", "create_task"]);
}

#[test]
fn pending_followup_review_hides_conflicting_task_mutations() {
    let tools = vec![
        json!({"name": "list_tasks"}),
        json!({"name": "get_task"}),
        json!({"name": "create_task"}),
        json!({"name": "create_tasks_with_prerequisites"}),
        json!({"name": "cancel_task"}),
        json!({"name": "resolve_task_followup"}),
        json!({"name": "agent_skill_read_resource"}),
    ];
    let scoped = main_chat_scoped_tools(tools, &json!({"task_followup_review": {"pending": true}}));
    let names = scoped.iter().filter_map(tool_name).collect::<Vec<_>>();
    assert_eq!(
        names,
        vec![
            "list_tasks",
            "get_task",
            "resolve_task_followup",
            "agent_skill_read_resource"
        ]
    );
}

#[test]
fn retry_task_keeps_the_main_chat_tool_prefix_stable_but_is_hidden_during_review() {
    let tools = vec![json!({"name": "list_tasks"}), json!({"name": "retry_task"})];
    assert_eq!(
        main_chat_scoped_tools(tools.clone(), &json!({}))
            .iter()
            .filter_map(tool_name)
            .collect::<Vec<_>>(),
        vec!["list_tasks", "retry_task"]
    );
    assert_eq!(
        main_chat_scoped_tools(
            tools.clone(),
            &json!({"task_graph_recovery":{"graph_id":"graph-1"}}),
        )
        .iter()
        .filter_map(tool_name)
        .collect::<Vec<_>>(),
        vec!["list_tasks", "retry_task"]
    );
    assert_eq!(
        main_chat_scoped_tools(
            tools,
            &json!({
                "task_graph_recovery":{"graph_id":"graph-1"},
                "task_followup_review":{"pending":true}
            }),
        )
        .iter()
        .filter_map(tool_name)
        .collect::<Vec<_>>(),
        vec!["list_tasks"]
    );
}

#[async_trait]
impl LocalModelRuntimeResolver for OwnerCheckingModelResolver {
    async fn resolve_model_runtime(
        &self,
        owner_user_id: &str,
        _model_config_ref: &str,
        _model_config_revision: &str,
    ) -> Result<TransientLocalModelRuntime, String> {
        if owner_user_id != "user-1" {
            return Err("wrong model owner".to_string());
        }
        Ok(TransientLocalModelRuntime {
            runner: Arc::new(ContextualTurnRunner::new(AiRuntime::default(), None)),
            model_config: ModelRuntimeConfig {
                model_capability_revision: "test-capability-v1".to_string(),
                context_window_tokens: 200_000,
                output_reserve_tokens: 16_000,
                protocol_overhead_estimator_id: "responses-json-v1".to_string(),
                tokenizer_id: Some("o200k_base".to_string()),
                model: "test-model".to_string(),
                ..ModelRuntimeConfig::default()
            },
        })
    }
}

struct OwnerCheckingCapabilityResolver;

#[async_trait]
impl LocalCapabilityResolver for OwnerCheckingCapabilityResolver {
    async fn resolve_capabilities(
        &self,
        owner_user_id: &str,
        _profile_key: &str,
        _capability_policy_revision: &str,
    ) -> Result<ResolvedLocalCapabilities, String> {
        if owner_user_id != "user-1" {
            return Err("wrong capability owner".to_string());
        }
        Ok(ResolvedLocalCapabilities::default())
    }
}

fn claim(checkpoint: Value, continuation_input: Option<Value>) -> LocalAgentRunClaim {
    LocalAgentRunClaim {
        worker_id: "worker".to_string(),
        claim_token: "token".to_string(),
        run: LocalAgentRunRecord {
            run_id: "run-1".to_string(),
            owner_user_id: "user-1".to_string(),
            owner_entity_type: "conversation".to_string(),
            owner_entity_id: "conversation-1".to_string(),
            profile_key: MAIN_CHAT_PROFILE_KEY.to_string(),
            model_config_ref: "model-1".to_string(),
            model_config_revision: "revision-1".to_string(),
            capability_policy_revision: "policy-1".to_string(),
            input: json!({"message": "hello"}),
            status: LocalAgentRunStatus::ModelRunning,
            iteration: 2,
            model_attempt: 1,
            max_iterations: 8,
            version: 4,
            claim_token: Some("token".to_string()),
            claim_until_unix_ms: Some(20_000),
            next_attempt_at_unix_ms: None,
            pending_tool_batch: None,
            checkpoint,
            continuation_input,
            terminal_outcome: None,
            created_at_unix_ms: 1,
            updated_at_unix_ms: 2,
        },
    }
}

#[tokio::test]
async fn planner_resolves_control_plane_state_for_the_run_owner() {
    let planner = ControlPlaneLocalAiStepPlanner::main_chat(
        OwnerCheckingModelResolver,
        OwnerCheckingCapabilityResolver,
    );
    let mut current = claim(Value::Null, None);
    current.run.input["agent_id"] = json!("jiguli");
    let prepared = planner
        .prepare_ai_step(&current)
        .await
        .expect("prepare owner-scoped step");
    assert_eq!(prepared.request.model_request.model, "test-model");
}

#[tokio::test]
async fn required_task_route_uses_memory_as_non_authoritative_context() {
    let planner = ControlPlaneLocalAiStepPlanner::main_chat(
        OwnerCheckingModelResolver,
        RouteCapabilityResolver,
    )
    .with_hook_context_provider(RouteHookProvider { decided: false })
    .with_memory_source_id("chatos")
    .unwrap();

    let mut current = claim(Value::Null, None);
    current.run.input["agent_id"] = json!("jiguli");
    let prepared = planner
        .prepare_ai_step(&current)
        .await
        .expect("prepare contextual route decision");

    assert_eq!(prepared.reason, "authoritative_task_route_decision");
    assert!(prepared.request.memory_scope.is_some());
    assert_eq!(
        prepared
            .request
            .model_request
            .tools
            .iter()
            .filter_map(tool_name)
            .collect::<Vec<_>>(),
        vec!["decide_task_route"]
    );
    assert!(prepared
        .request
        .current_input_items
        .iter()
        .any(|item| { item.to_string().contains("hello") }));
    assert!(prepared.request.prefixed_input_items.iter().any(|item| {
        item.to_string()
            .contains("authoritative_current_task_route_request")
    }));
    let route_contract = prepared
        .request
        .prefixed_input_items
        .iter()
        .find(|item| {
            item.to_string()
                .contains("authoritative_current_task_route_request")
        })
        .expect("route authority contract");
    let contract = route_contract.to_string();
    assert!(contract.contains("only source of new authorization"));
    assert!(contract.contains("historical assistant suggestions"));
    let workflow_state = prepared
        .request
        .prefixed_input_items
        .iter()
        .filter_map(|item| item["content"].as_str())
        .filter_map(|content| serde_json::from_str::<Value>(content).ok())
        .find(|content| content["type"] == "authoritative_requirement_workflow_state")
        .expect("authoritative workflow state");
    assert_eq!(workflow_state["state"], "none");
    assert!(
        prepared.request.model_request.tools[0]["parameters"]["properties"]
            .get("workflow")
            .is_none()
    );
}

#[tokio::test]
async fn consumed_workflow_is_visible_and_cannot_be_submitted_to_route() {
    let planner = ControlPlaneLocalAiStepPlanner::main_chat(
        OwnerCheckingModelResolver,
        RouteCapabilityResolver,
    )
    .with_hook_context_provider(RouteHookProvider { decided: false });
    let mut current = claim(Value::Null, None);
    current.run.input["requirement_plan_binding"] = json!({
        "state":"consumed",
        "plan_id":"old-plan",
        "revision":1,
        "markdown_sha256":"a".repeat(64),
        "binding_version":1
    });

    let prepared = planner
        .prepare_ai_step(&current)
        .await
        .expect("prepare consumed workflow route");
    let workflow_state = prepared
        .request
        .prefixed_input_items
        .iter()
        .filter_map(|item| item["content"].as_str())
        .filter_map(|content| serde_json::from_str::<Value>(content).ok())
        .find(|content| content["type"] == "authoritative_requirement_workflow_state")
        .expect("authoritative workflow state");
    assert_eq!(workflow_state["state"], "consumed");
    assert_eq!(workflow_state["workflow_relation_allowed"], false);
    assert!(
        prepared.request.model_request.tools[0]["parameters"]["properties"]
            .get("workflow")
            .is_none()
    );
}

#[tokio::test]
async fn pending_workflow_is_optional_and_its_identity_is_schema_constrained() {
    let planner = ControlPlaneLocalAiStepPlanner::main_chat(
        OwnerCheckingModelResolver,
        RouteCapabilityResolver,
    )
    .with_hook_context_provider(RouteHookProvider { decided: false });
    let mut current = claim(Value::Null, None);
    current.run.input["requirement_plan_binding"] = json!({
        "state":"pending_draft",
        "plan_id":"plan-current",
        "revision":3,
        "markdown_sha256":"b".repeat(64),
        "binding_version":7
    });

    let prepared = planner
        .prepare_ai_step(&current)
        .await
        .expect("prepare pending workflow route");
    let parameters = &prepared.request.model_request.tools[0]["parameters"];
    assert_eq!(parameters["required"], json!(["route", "reason"]));
    let workflow_state = prepared
        .request
        .prefixed_input_items
        .iter()
        .filter_map(|item| item["content"].as_str())
        .filter_map(|content| serde_json::from_str::<Value>(content).ok())
        .find(|content| content["type"] == "authoritative_requirement_workflow_state")
        .expect("pending workflow state");
    assert_eq!(workflow_state["workflow_relation_allowed"], true);
    assert_eq!(workflow_state["workflow_relation_required"], false);
    let workflow = &parameters["properties"]["workflow"]["properties"];
    assert_eq!(workflow["plan_id"]["const"], "plan-current");
    assert_eq!(workflow["revision"]["const"], 3);
    assert_eq!(workflow["markdown_sha256"]["const"], "b".repeat(64));
    assert_eq!(workflow["binding_version"]["const"], 7);
}

#[tokio::test]
async fn decided_task_route_restores_normal_memory_and_tools() {
    let planner = ControlPlaneLocalAiStepPlanner::main_chat(
        OwnerCheckingModelResolver,
        RouteCapabilityResolver,
    )
    .with_hook_context_provider(RouteHookProvider { decided: true })
    .with_memory_source_id("chatos")
    .unwrap();

    let mut current = claim(
        json!({
            "response": {
                "request_input_items": [
                    {"role":"user", "content":"hello"},
                    {"role":"system", "content":"[memory_engine_context] stale route snapshot"}
                ],
                "response_output_items": [{
                    "type": "function_call",
                    "call_id": "route-call-1",
                    "name": "decide_task_route",
                    "arguments": "{\"route\":\"durable_task\",\"reason\":\"test\"}"
                }]
            }
        }),
        Some(json!({
            "type": "tool_results",
            "invocations": [{
                "call_id": "route-call-1",
                "tool_name": "decide_task_route",
                "status": "succeeded",
                "result": {"creation_mode": "planning", "next_action": "create_exactly_one_planning_task"}
            }]
        })),
    );
    current.run.input = json!({"message": "hello", "agent_id": "jiguli"});
    let prepared = planner
        .prepare_ai_step(&current)
        .await
        .expect("prepare normal Main Chat step");

    assert!(prepared.request.memory_scope.is_some());
    assert_eq!(prepared.reason, "main_chat_after_task_route");
    assert_eq!(prepared.request.current_input_items.len(), 1);
    let current_input = prepared.request.current_input_items[0].to_string();
    assert!(current_input.contains("hello"));
    assert!(!current_input.contains("decide_task_route"));
    assert!(!current_input.contains("route-call-1"));
    assert!(!current_input.contains("stale route snapshot"));
    let (composer, server) = route_memory_composer("fresh verified callback evidence").await;
    let final_input = build_contextual_input(
        Some(&composer),
        prepared.request.memory_scope.as_ref(),
        &prepared.request.prefixed_input_items,
        &prepared.request.current_input_items,
        prepared.request.model_request.input.clone(),
        prepared
            .request
            .runtime_options
            .conversation_turn_id
            .as_deref(),
    )
    .await
    .expect("compose final Main Chat model input after route");
    server.abort();
    let final_text = final_input.to_string();
    assert!(final_text.contains("[memory_engine_context]"));
    assert!(final_text.contains("fresh verified callback evidence"));
    assert!(final_text.contains("create_exactly_one_planning_task"));
    assert!(!final_text.contains("stale route snapshot"));
    assert!(!final_text.contains("route-call-1"));
    assert_eq!(
        prepared
            .request
            .model_request
            .tools
            .iter()
            .filter_map(tool_name)
            .collect::<Vec<_>>(),
        vec!["create_task"]
    );
}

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
    assert!(guidance.contains("context curator"));
    assert!(guidance.contains("user-facing description for each Task"));
    assert!(guidance.contains("scope and boundaries"));
    assert!(guidance.contains("exact source_quote"));
    assert!(guidance.contains("Host binds source message identity programmatically"));
    assert!(guidance.contains("read-only verification Task cannot be its only owner"));
    assert!(guidance.contains("business default"));
    assert!(guidance.contains("Do not dump the conversation or all retained Memory"));
    assert!(guidance.contains("opaque authorized_local_ref"));
    assert!(guidance.contains("Never copy attachment bytes, base64"));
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
                assert!(contract["guidance"]
                    .as_str()
                    .unwrap()
                    .contains("exact source_quote"));
                let guidance = contract["guidance"].as_str().unwrap();
                assert!(guidance.contains("current Task's objective"));
                assert!(guidance.contains("does not require this Task to implement"));
                assert!(guidance.contains("not a contract_conflict"));
                assert!(guidance.contains("must not trigger Ask User"));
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
    assert_eq!(prepared.request.current_input_items.len(), 2);
    assert_eq!(prepared.request.current_input_items[0], compacted_prefix);

    let contract = task_acceptance_contract_item(&contract_input, TASK_EXECUTION_PROFILE_KEY)
        .expect("frozen contract");
    task_claim.run.checkpoint = json!({
        "response": {
            "request_input_items": [
                compacted_prefix.clone(),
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
        vec![compacted_prefix, contract],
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
    let controlled = vec![json!({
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
                "plugin_hints": {"type": "array", "maxItems": 0},
                "external_mcp_config_ids": {"type": "array", "maxItems": 0}
            },
            "additionalProperties": false
        }
    })];

    let merged = merge_local_tools(controlled, &local, &[]).expect("merge Task schema");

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
}

#[tokio::test]
async fn main_chat_model_request_preserves_task_model_catalog_and_reasoning_policy() {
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
    let model_schema = json!({
        "type": "string",
        "enum": ["model-simple", "model-complex"],
        "oneOf": [
            {"const": "model-simple", "title": "Luna - simple tasks"},
            {"const": "model-complex", "title": "Sol - complex tasks"}
        ],
        "x-enum-labels": ["Luna - simple tasks", "Sol - complex tasks"]
    });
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
        properties.insert("default_model_config_id".into(), model_schema.clone());
        properties.insert("thinking_level".into(), thinking_schema.clone());
        controlled.push(tool.clone());
        let properties = tool.pointer_mut(pointer).unwrap().as_object_mut().unwrap();
        properties.insert("default_model_config_id".into(), json!({"type": "string"}));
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
        assert_eq!(properties["default_model_config_id"], model_schema);
        assert_eq!(properties["thinking_level"], thinking_schema);
        assert_eq!(properties["objective"]["minLength"], 1);
    }
    // Legacy snapshots without choices must retain the local tool definitions.
    assert_eq!(merge_local_tools(vec![], &local, &[]).unwrap(), local);
}

#[test]
fn task_tools_are_filtered_to_the_declared_minimum_capabilities() {
    let tools = vec![
        json!({"name": "read_file"}),
        json!({"name": "project_read"}),
        json!({"name": "project_git_snapshot"}),
        json!({"name": "project_git_diff"}),
        json!({"name": "commit_edit_session"}),
        json!({"name": "project_write"}),
        json!({"name": "execute_command"}),
        json!({"name": "terminal_exec"}),
        json!({"name": "requirement_survey_create"}),
        json!({"name": "notepad_read_note"}),
        json!({"name": "capability_search"}),
        json!({"name": "task_run_process_record_process"}),
    ];
    let input = json!({"tool_options": {
        "requires_execution": false,
        "enabled_builtin_kinds": ["CodeMaintainerRead"],
        "plugin_hints": []
    }});
    let filtered = task_scoped_tools(tools, &input).expect("filter Task tools");
    let names = filtered.iter().filter_map(tool_name).collect::<Vec<_>>();
    assert_eq!(
        names,
        vec![
            "read_file",
            "project_read",
            "project_git_snapshot",
            "project_git_diff",
            "capability_search",
            "task_run_process_record_process"
        ]
    );
}

#[test]
fn team_executor_tools_require_the_normalized_team_execution_context() {
    let tools = [
        "todo_get_context",
        "todo_progress_append",
        "todo_acceptance_update",
        "todo_complete",
        "todo_block",
        "team_asset_list",
        "team_asset_get",
        "task_run_process_record_process",
    ]
    .map(|name| json!({"name": name}))
    .to_vec();
    let base = json!({
        "tool_options": {
            "requires_execution": true,
            "enabled_builtin_kinds": ["CodeMaintainerRead"],
            "plugin_hints": []
        },
        "agent_execution_context": {"schema_version": 2}
    });
    assert_eq!(
        task_scoped_tools(tools.clone(), &base)
            .expect("filter ordinary Task")
            .iter()
            .filter_map(tool_name)
            .collect::<Vec<_>>(),
        vec!["task_run_process_record_process"]
    );

    let mut executor = base;
    executor["team_executor_context"] = json!({"delivery_id": "delivery-1"});
    assert_eq!(
        task_scoped_tools(tools, &executor)
            .expect("filter team Executor")
            .iter()
            .filter_map(tool_name)
            .collect::<Vec<_>>(),
        vec![
            "todo_get_context",
            "todo_progress_append",
            "todo_acceptance_update",
            "todo_complete",
            "todo_block",
            "team_asset_list",
            "team_asset_get",
        ]
    );
}

#[test]
fn plugin_tasks_cannot_use_notepad_as_a_writable_fallback() {
    let tools = [
        "notepad_list_folders",
        "notepad_list_notes",
        "notepad_read_note",
        "notepad_create_note",
        "notepad_update_note",
        "capability_invoke",
    ]
    .map(|name| json!({"name": name}))
    .to_vec();
    let input = json!({"tool_options": {
        "requires_execution": true,
        "enabled_builtin_kinds": ["Notepad"],
        "plugin_hints": [{"plugin_key": "solution-studio", "component_key": "solution-authoring-mcp"}]
    }});

    let filtered = task_scoped_tools(tools, &input).expect("filter Plugin Task tools");
    assert_eq!(
        filtered.iter().filter_map(tool_name).collect::<Vec<_>>(),
        vec![
            "notepad_list_folders",
            "notepad_list_notes",
            "notepad_read_note",
            "capability_invoke",
        ]
    );
}

#[test]
fn unified_skill_controls_follow_effective_task_capabilities() {
    let tools = [
        "capability_search",
        "capability_describe",
        "capability_invoke",
        "agent_skill_activate",
        "agent_skill_read_resource",
    ]
    .map(|name| json!({"name": name}))
    .to_vec();
    for (execution, kinds, plugins, external, expected) in [
        (false, json!([]), json!([]), json!([]), false),
        (false, json!(["Notepad"]), json!([]), json!([]), false),
        (
            false,
            json!(["CodeMaintainerRead"]),
            json!([]),
            json!([]),
            true,
        ),
        (
            false,
            json!(["CodeMaintainerWrite", "TerminalController"]),
            json!([]),
            json!([]),
            false,
        ),
        (
            true,
            json!(["CodeMaintainerWrite"]),
            json!([]),
            json!([]),
            true,
        ),
        (
            true,
            json!(["TerminalController"]),
            json!([]),
            json!([]),
            true,
        ),
        (
            false,
            json!([]),
            json!([{"plugin_key": "plugin-1", "component_key": "plugin-1-mcp"}]),
            json!([]),
            true,
        ),
        (false, json!([]), json!([]), json!(["mcp-1"]), true),
    ] {
        let filtered = task_scoped_tools(
            tools.clone(),
            &json!({"tool_options": {
                "requires_execution": execution, "enabled_builtin_kinds": kinds,
                "plugin_hints": plugins, "external_mcp_config_ids": external
            }}),
        )
        .expect("filter unified controls");
        assert_eq!(filtered, if expected { tools.clone() } else { vec![] });
    }
}

#[test]
fn ask_user_tools_are_available_only_when_the_required_capability_is_frozen() {
    let tools = vec![
        json!({"name": "ask_user_prompt_key_values"}),
        json!({"name": "ask_user_prompt_choices"}),
        json!({"name": "ask_user_prompt_mixed_form"}),
    ];
    let disabled = json!({"tool_options": {
        "requires_execution": false,
        "enabled_builtin_kinds": [],
        "plugin_hints": []
    }});
    assert!(task_scoped_tools(tools.clone(), &disabled)
        .expect("filter disabled Ask User")
        .is_empty());
    let enabled = json!({"tool_options": {
        "requires_execution": false,
        "enabled_builtin_kinds": ["AskUser"],
        "plugin_hints": []
    }});
    assert_eq!(
        task_scoped_tools(tools.clone(), &enabled).expect("filter enabled Ask User"),
        tools
    );
}

#[test]
fn windows_task_tools_follow_the_same_declared_capability_scope() {
    let tools = vec![
        json!({"name": "project_list"}),
        json!({"name": "project_read"}),
        json!({"name": "project_search"}),
        json!({"name": "project_write"}),
        json!({"name": "terminal_exec"}),
        json!({"name": "capability_search"}),
    ];
    let input = json!({"tool_options": {
        "requires_execution": true,
        "enabled_builtin_kinds": ["CodeMaintainerWrite", "CodeMaintainerRead"],
        "plugin_hints": []
    }});
    let filtered = task_scoped_tools(tools, &input).expect("filter Windows Task tools");
    assert_eq!(
        filtered.iter().filter_map(tool_name).collect::<Vec<_>>(),
        vec![
            "project_list",
            "project_read",
            "project_search",
            "project_write",
            "capability_search"
        ]
    );
}

#[test]
fn remote_connection_tools_require_both_selection_and_a_program_bound_connection() {
    let tools = vec![json!({"name": "remote_connection_controller_run_command"})];
    let input = json!({"tool_options": {
        "requires_execution": true,
        "enabled_builtin_kinds": ["RemoteConnectionController"],
        "plugin_hints": []
    }});
    assert!(task_scoped_tools(tools.clone(), &input)
        .expect("filter unbound remote tools")
        .is_empty());

    let mut bound = input;
    bound["remote_connection_id"] = json!("connection-1");
    assert_eq!(
        task_scoped_tools(tools.clone(), &bound).expect("filter bound remote tools"),
        tools
    );
}

#[test]
fn task_attachment_tool_is_available_only_when_the_source_task_carries_attachments() {
    let tools = vec![
        json!({"name": "local_attachment_read"}),
        json!({"name": "task_run_process_record_process"}),
    ];
    let base = json!({"tool_options": {
        "requires_execution": false,
        "enabled_builtin_kinds": [],
        "plugin_hints": []
    }});
    assert_eq!(
        task_scoped_tools(tools.clone(), &base)
            .expect("filter Task tools without attachments")
            .iter()
            .filter_map(tool_name)
            .collect::<Vec<_>>(),
        vec!["task_run_process_record_process"]
    );

    let mut with_attachment = base;
    with_attachment["attachments"] = json!([{
        "attachment_id": "attachment-1",
        "authorized_local_ref": "local-attachment:brief-1"
    }]);
    assert_eq!(
        task_scoped_tools(tools, &with_attachment)
            .expect("filter Task tools with attachments")
            .iter()
            .filter_map(tool_name)
            .collect::<Vec<_>>(),
        vec!["local_attachment_read", "task_run_process_record_process"]
    );
}

#[test]
fn task_without_tool_options_is_rejected() {
    let tools = vec![
        json!({"name": "read_file"}),
        json!({"name": "execute_command"}),
    ];
    assert!(task_scoped_tools(tools, &json!({"prompt": "missing scope"})).is_err());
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
    assert!(guidance.contains("required, not exclusive"));
    assert!(guidance.contains("complementary Plugins may be added"));
    assert!(guidance.contains("must not replace the user's selected Plugin"));
    assert!(guidance.contains("Tool selection alone does not require a persisted artifact"));
    assert!(guidance.contains("must be created and verified there"));
}

#[tokio::test]
async fn composer_selected_plugin_cannot_be_rerouted_into_requirement_survey() {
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
            "plugin_key": "web-design-plugin",
            "component_key": "web-design-mcp",
            "display_name": "Web Design Studio"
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
    assert!(!tool_names.contains(&"requirement_survey_create"));
    assert!(!tool_names.contains(&"requirement_plan_save"));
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
async fn successful_task_outcome_report_forces_a_tool_free_final_response() {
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

    assert!(prepared.request.model_request.tools.is_empty());
    let guidance = prepared
        .request
        .current_input_items
        .last()
        .expect("Task outcome guidance");
    assert_eq!(guidance["role"], "system");
    assert!(guidance["content"]
        .as_str()
        .is_some_and(|text| text.contains("[Task Outcome Reported]")));
}

#[tokio::test]
async fn blocked_task_outcome_disables_tools_only_after_other_checks_pass() {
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
            "response_output_items": []
        }}),
        Some(json!({
            "type": "tool_results",
            "invocations": [{
                "call_id": "call-outcome",
                "tool_name": "task_run_process_report_outcome",
                "status": "succeeded",
                "result": {
                    "reported": true,
                    "result_status": "blocked",
                    "reason": "Waiting for credentials",
                    "final_response": "Blocked pending credentials.",
                    "acceptance_checks": [
                        {"criterion_index":0,"status":"blocked","evidence":"User must provide credentials"},
                        {"criterion_index":1,"status":"not_verified","evidence":"Local verification is still pending"}
                    ]
                }
            }]
        })),
    );
    reported.run.profile_key = TASK_EXECUTION_PROFILE_KEY.to_string();
    reported.run.owner_entity_type = "task".to_string();
    reported.run.owner_entity_id = "task-1".to_string();
    reported.run.input = json!({
        "prompt": "do the work",
        "acceptance_report_version": 1,
        "acceptance_criteria": ["Credentials available", "Local verification complete"],
        "tool_options": {
            "requires_execution": false,
            "enabled_builtin_kinds": ["CodeMaintainerRead"],
            "plugin_hints": []
        }
    });

    let actionable = planner
        .prepare_ai_step(&reported)
        .await
        .expect("prepare continued Task work");
    assert!(!actionable.request.model_request.tools.is_empty());

    reported.run.continuation_input.as_mut().unwrap()["invocations"][0]["result"]
        ["acceptance_checks"][1]["status"] = json!("passed");
    reported.run.continuation_input.as_mut().unwrap()["invocations"][0]["result"]
        ["acceptance_checks"][1]["evidence"] = json!("Local verification passed");
    let terminal = planner
        .prepare_ai_step(&reported)
        .await
        .expect("prepare blocked Task final response");
    assert!(terminal.request.model_request.tools.is_empty());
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

struct ManagedFollowupCapabilities;

#[tokio::test]
async fn runtime_clock_is_present_on_main_and_task_steps() {
    for is_task in [false, true] {
        let planner = if is_task {
            ControlPlaneLocalAiStepPlanner::task_execution(
                OwnerCheckingModelResolver,
                ManagedFollowupCapabilities,
            )
        } else {
            ControlPlaneLocalAiStepPlanner::main_chat(
                OwnerCheckingModelResolver,
                ManagedFollowupCapabilities,
            )
        };
        let mut run_claim = claim(Value::Null, None);
        run_claim.run.profile_key = if is_task {
            TASK_EXECUTION_PROFILE_KEY
        } else {
            MAIN_CHAT_PROFILE_KEY
        }
        .into();
        run_claim.run.input = json!({"message":"Check publication dates", "prompt":"Check publication dates", "current_date":"1999-01-01"});
        if is_task {
            run_claim.run.input["tool_options"] = json!({
                "requires_execution": false,
                "enabled_builtin_kinds": [],
                "plugin_hints": []
            });
        }
        let prepared = planner.prepare_ai_step(&run_claim).await.unwrap();
        let clock = prepared
            .request
            .prefixed_input_items
            .iter()
            .find_map(|item| {
                let data: Value = serde_json::from_str(item["content"].as_str()?).ok()?;
                (data["type"] == "runtime_clock_context").then_some(data)
            })
            .expect("runtime-owned date context");
        let instant =
            chrono::DateTime::parse_from_rfc3339(clock["current_time"].as_str().unwrap()).unwrap();
        assert!(
            (chrono::Utc::now() - instant.with_timezone(&chrono::Utc))
                .num_seconds()
                .abs()
                < 5
        );
        assert_eq!(
            clock["current_date"],
            instant.format("%Y-%m-%d").to_string()
        );
        assert_eq!(clock["utc_offset"], instant.format("%:z").to_string());
        assert_ne!(clock["current_date"], "1999-01-01");
    }
}

#[async_trait]
impl LocalCapabilityResolver for ManagedFollowupCapabilities {
    async fn resolve_capabilities(
        &self,
        _: &str,
        _: &str,
        _: &str,
    ) -> Result<ResolvedLocalCapabilities, String> {
        Ok(ResolvedLocalCapabilities {
            instructions: Some("Published managed follow-up policy, revision 7".into()),
            ..ResolvedLocalCapabilities::default()
        })
    }
}

#[tokio::test]
async fn managed_prompt_is_authoritative_and_pending_review_prevents_handoff_closure() {
    let planner = ControlPlaneLocalAiStepPlanner::main_chat(
        OwnerCheckingModelResolver,
        ManagedFollowupCapabilities,
    )
    .with_local_tools(vec![
        json!({"type": "function", "name": "resolve_task_followup", "parameters": {}}),
    ])
    .unwrap();
    let mut pending = claim(
        Value::Null,
        Some(json!({"type": "tool_results", "invocations": [{
            "tool_name": "wait_for_task_completion", "status": "succeeded", "result": {"accepted": true}
        }]})),
    );
    let review = json!({"type": "task_followup_review", "review_message_id": "latest", "pending": true, "tasks": [{"task_id": "old"}]});
    pending.run.input["task_followup_review"] = review.clone();
    let prepared = planner.prepare_ai_step(&pending).await.unwrap();
    assert_eq!(
        prepared.request.model_request.instructions.as_deref(),
        Some("Published managed follow-up policy, revision 7")
    );
    assert_eq!(
        prepared.request.model_request.tools[0]["name"],
        "resolve_task_followup"
    );
    let authoritative = prepared
        .request
        .prefixed_input_items
        .iter()
        .filter_map(|item| item["content"].as_str())
        .filter_map(|text| serde_json::from_str::<Value>(text).ok())
        .find(|item| item["type"] == "task_followup_review")
        .expect("current follow-up review context");
    assert_eq!(
        authoritative["review_message_id"],
        review["review_message_id"]
    );
    assert_eq!(authoritative["tasks"], review["tasks"]);
    assert_eq!(authoritative["context_authority"], "current_run");
    assert_eq!(
        authoritative["supersedes_all_prior_task_followup_reviews"],
        true
    );
}
