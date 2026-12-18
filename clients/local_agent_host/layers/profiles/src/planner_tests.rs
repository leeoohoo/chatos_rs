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
fn pending_draft_keeps_survey_and_task_tools_for_independent_requests() {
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
    assert_eq!(
        names,
        vec![
            "requirement_survey_create",
            "requirement_plan_save",
            "create_task"
        ]
    );
}

#[test]
fn task_tools_only_offer_plan_selection_when_the_host_needs_it() {
    let tools = ["create_task", "create_tasks_with_prerequisites"]
        .into_iter()
        .map(|name| {
            json!({
                "name": name,
                "parameters": {"properties": {"use_confirmed_plan": {"type": "boolean"}}}
            })
        })
        .collect::<Vec<_>>();
    for (input, selectable) in [
        (json!({}), false),
        (
            json!({"requirement_plan": {"confirmed_at_unix_ms": 42}}),
            true,
        ),
        (
            json!({
                "requirement_plan": {"confirmed_at_unix_ms": 42},
                "requirement_plan_binding": {"confirmed_for_this_run": true}
            }),
            false,
        ),
    ] {
        let scoped = main_chat_scoped_tools(tools.clone(), &input);
        for tool in scoped {
            assert_eq!(
                tool.pointer("/parameters/properties/use_confirmed_plan")
                    .is_some(),
                selectable
            );
        }
    }
}

#[test]
fn pending_followup_candidates_keep_task_tools_available() {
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
            "create_task",
            "create_tasks_with_prerequisites",
            "cancel_task",
            "resolve_task_followup",
            "agent_skill_read_resource"
        ]
    );
}

#[test]
fn review_candidates_keep_the_retry_task_tool_in_scope() {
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
        vec!["list_tasks", "retry_task"]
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
        memory_context_deadline_unix_ms: None,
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
async fn main_chat_exposes_task_tools_and_current_draft_state_in_the_first_step() {
    let planner = ControlPlaneLocalAiStepPlanner::main_chat(
        OwnerCheckingModelResolver,
        RouteCapabilityResolver,
    );
    let mut current = claim(Value::Null, None);
    current.run.input["requirement_plan_binding"] = json!({
        "plan_id":"plan-current",
        "revision":7,
        "state":"pending_draft"
    });
    let prepared = planner.prepare_ai_step(&current).await.unwrap();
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
    let state = prepared
        .request
        .prefixed_input_items
        .iter()
        .filter_map(|item| item["content"].as_str())
        .filter_map(|item| serde_json::from_str::<Value>(item).ok())
        .find(|item| item["type"] == "requirement_workflow_state")
        .unwrap();
    assert_eq!(state["binding"]["plan_id"], "plan-current");
    assert_eq!(state["binding"]["state"], "pending_draft");
}

#[tokio::test]
async fn legacy_route_checkpoint_restores_normal_memory_and_tools() {
    let planner = ControlPlaneLocalAiStepPlanner::main_chat(
        OwnerCheckingModelResolver,
        RouteCapabilityResolver,
    )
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
    assert!(!final_text.contains("create_exactly_one_planning_task"));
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
async fn managed_prompt_is_authoritative_and_pending_replacement_prevents_handoff_closure() {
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
    let review = json!({"type": "task_followup_review", "review_message_id": "latest", "pending": false, "replacement_pending": true, "tasks": [{"task_id": "old"}]});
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
        .current_input_items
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

#[tokio::test]
async fn review_tool_resume_sends_fresh_review_with_the_actual_task_tools() {
    let planner = ControlPlaneLocalAiStepPlanner::main_chat(
        OwnerCheckingModelResolver,
        OwnerCheckingCapabilityResolver,
    )
    .with_local_tools(
        [
            "resolve_task_followup",
            "create_task",
            "create_tasks_with_prerequisites",
        ]
        .map(|name| json!({"type":"function", "name":name, "parameters":{}}))
        .to_vec(),
    )
    .unwrap();
    let pending = json!({
        "type": "task_followup_review", "context_authority": "current_run",
        "review_message_id": "follow-up", "pending": true, "replacement_pending": false,
        "tasks": [{"task_id":"registration", "review_state":"pending"}],
    });
    let old_snapshot = message_item("system", Value::String(pending.to_string()));
    let call = json!({
        "type":"function_call", "id":"fc-review", "call_id":"review-call",
        "name":"resolve_task_followup", "arguments":"{}",
    });
    let checkpoint = json!({"response": {
        "request_input_items": [old_snapshot, message_item("user", json!("Finish the remaining repairs."))],
        "response_output_items": [call],
    }});
    for applied in [true, false] {
        let result = if applied {
            json!({"reviewed":true,"tasks":[{"task_id":"registration","state":"released"}]})
        } else {
            json!(null)
        };
        let mut resumed = claim(
            checkpoint.clone(),
            Some(json!({
                "type":"tool_results", "invocations":[{
                    "call_id":"review-call", "tool_name":"resolve_task_followup",
                    "status": if applied {"succeeded"} else {"failed"},
                    "result": result, "error": if applied {None} else {Some("stale review message")},
                }],
            })),
        );
        let mut state = pending.clone();
        state["pending"] = json!(!applied);
        if applied {
            state["tasks"][0]["review_state"] = json!("released");
            state["tasks"][0]["decision_action"] = json!("continue");
        }
        resumed.run.input["task_followup_review"] = state;
        let prepared = planner.prepare_ai_step(&resumed).await.unwrap();
        let request = prepared.request;
        let tools = request
            .model_request
            .tools
            .iter()
            .filter_map(tool_name)
            .collect::<Vec<_>>();
        assert!(tools.contains(&"create_task"));
        assert!(tools.contains(&"create_tasks_with_prerequisites"));

        let input = build_contextual_input(
            None,
            None,
            &request.prefixed_input_items,
            &request.current_input_items,
            request.model_request.input,
            None,
        )
        .await
        .unwrap();
        let items = input.as_array().unwrap();
        let snapshots = items
            .iter()
            .filter(|item| item["role"] == "system")
            .filter_map(|item| item["content"].as_str())
            .filter_map(|content| serde_json::from_str::<Value>(content).ok())
            .filter(|content| content["type"] == "task_followup_review")
            .collect::<Vec<_>>();
        assert_eq!(snapshots.len(), 1);
        assert_eq!(snapshots[0]["pending"], !applied);
        assert_eq!(
            snapshots[0]["tasks"][0]["review_state"],
            if applied { "released" } else { "pending" }
        );
        assert_eq!(items[items.len() - 3], call);
        assert_eq!(items[items.len() - 2]["type"], "function_call_output");
        assert_eq!(items[items.len() - 2]["call_id"], "review-call");
    }
}

#[path = "planner_tests/context.rs"]
mod context;
#[path = "planner_tests/handoff.rs"]
mod handoff;
#[path = "planner_tests/model_request.rs"]
mod model_request;
#[path = "planner_tests/tool_visibility.rs"]
mod tool_visibility;
