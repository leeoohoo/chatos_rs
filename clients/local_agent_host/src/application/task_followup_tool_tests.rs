// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use chatos_local_agent_protocol::{GetConversationCommand, GuideConversationTurnCommand};

#[tokio::test]
async fn invalid_review_tool_result_resumes_the_model_and_delivers_a_normal_reply() {
    use super::super::{
        LocalAgentScheduler, LocalToolRegistry, LocalToolScheduler, ToolSchedulerTick,
    };
    use chatos_local_agent_protocol::{
        LocalAgentRunClaim, LocalAgentRunStatus, LocalAgentStepOutcome, LocalAgentToolCall,
    };
    use chatos_local_agent_runtime::{LocalAgentProfile, LocalAgentProfileRegistry};

    struct StatusQuestionProfile;
    #[async_trait::async_trait]
    impl LocalAgentProfile for StatusQuestionProfile {
        async fn execute_step(
            &self,
            claim: &LocalAgentRunClaim,
        ) -> Result<LocalAgentStepOutcome, String> {
            if let Some(results) = &claim.run.continuation_input {
                assert_eq!(results["invocations"][0]["status"], "failed");
                assert!(results["invocations"][0]["error"]
                    .as_str()
                    .unwrap()
                    .contains("no pending task_followup_review"));
                return Ok(LocalAgentStepOutcome::Succeed {
                    output: json!({"content": "No task review is pending. Here is the current status."}),
                });
            }
            Ok(LocalAgentStepOutcome::WaitForTool {
                batch_id: "invalid-review-batch".into(),
                tool_calls: vec![LocalAgentToolCall {
                    call_id: "invalid-review-call".into(),
                    tool_name: "resolve_task_followup".into(),
                    arguments: json!({"review_message_id": "invented-message", "decisions": [
                        {"task_id": "historical-task", "action": "continue", "reason": "Status inquiry"}
                    ]}),
                    side_effecting: true,
                    requires_approval: false,
                }],
                checkpoint: json!({"step": "status inquiry"}),
            })
        }
    }

    let storage = Arc::new(PostgresClientStorage::connect_isolated().await.unwrap());
    let runtime = Arc::new(LocalAgentRuntime::new(storage));
    runtime.initialize("user-1").await.unwrap();
    add_project_conversation(
        &runtime,
        "conversation-1",
        "project-1",
        "turn-1",
        "parent-run",
    )
    .await;
    let mut profiles = LocalAgentProfileRegistry::new();
    profiles
        .register("main_chat", StatusQuestionProfile)
        .unwrap();
    let model =
        LocalAgentScheduler::new(Arc::clone(&runtime), profiles, "user-1", "model-worker").unwrap();
    let mut tools = LocalToolRegistry::new();
    tools
        .register(
            "resolve_task_followup",
            LocalTaskToolExecutor::new(Arc::clone(&runtime), "user-1").unwrap(),
        )
        .unwrap();
    let tool =
        LocalToolScheduler::new(Arc::clone(&runtime), tools, "user-1", "tool-worker").unwrap();

    model.run_once().await.unwrap();
    let ToolSchedulerTick::Committed(result) = tool.run_once().await.unwrap() else {
        panic!("expected tool result");
    };
    assert_eq!(result.invocation.status, LocalAgentToolStatus::Failed);
    assert_eq!(result.run.status, LocalAgentRunStatus::ContinuationReady);
    model.run_once().await.unwrap();
    let run = runtime
        .get_run_for_host_worker("parent-run")
        .await
        .unwrap()
        .unwrap();
    assert_eq!(run.status, LocalAgentRunStatus::Succeeded);
    let HostResult::Conversation { conversation } = runtime
        .try_handle(envelope(
            "final-conversation",
            HostCommand::GetConversation(GetConversationCommand {
                owner_user_id: "user-1".into(),
                conversation_id: "conversation-1".into(),
            }),
        ))
        .await
        .unwrap()
    else {
        panic!("conversation result")
    };
    assert_eq!(
        conversation.messages.last().unwrap().content["content"],
        "No task review is pending. Here is the current status."
    );
}

async fn guide_review(runtime: &LocalAgentRuntime, message_id: &str) {
    let HostResult::Conversation { conversation } = runtime
        .try_handle(envelope(
            &format!("detail-{message_id}"),
            HostCommand::GetConversation(GetConversationCommand {
                owner_user_id: "user-1".into(),
                conversation_id: "conversation-1".into(),
            }),
        ))
        .await
        .unwrap()
    else {
        panic!("conversation result");
    };
    runtime
        .try_handle(envelope(
            &format!("guide-{message_id}"),
            HostCommand::GuideConversationTurn(GuideConversationTurnCommand {
                owner_user_id: "user-1".into(),
                conversation_id: "conversation-1".into(),
                expected_conversation_version: conversation.conversation.version,
                turn_id: "turn-1".into(),
                expected_run_version: None,
                message_id: message_id.into(),
                message: "Is the work finished?".into(),
                message_metadata: json!({}),
                attachments: vec![],
            }),
        ))
        .await
        .unwrap();
}

fn review_invocation(
    id: &str,
    message: &str,
    task_ids: &[Value],
) -> LocalAgentToolInvocationRecord {
    let mut call = invocation(
        id,
        "parent-run",
        "resolve_task_followup",
        json!({
            "review_message_id": message,
            "decisions": task_ids.iter().map(|task_id| json!({
                "task_id": task_id, "action": "cancel", "reason": "Changed requirements"
            })).collect::<Vec<_>>()
        }),
    );
    call.side_effecting = true;
    call
}

#[tokio::test]
async fn invented_followup_without_pending_review_is_a_known_failure_and_status_remains_readable() {
    let runtime = runtime_with_project_conversations().await;
    let executor = LocalTaskToolExecutor::new(Arc::clone(&runtime), "user-1").unwrap();
    let outcome = executor
        .execute_tool(&review_invocation(
            "invented",
            "historical-message",
            &[json!("old-task")],
        ))
        .await
        .expect("invalid follow-up is recoverable, not an unknown side effect");
    let LocalAgentToolOutcome::Failed { error, detail } = outcome else {
        panic!("expected known failure: {outcome:?}");
    };
    assert!(error.contains("no pending task_followup_review"));
    assert_eq!(detail["phase"], "task_followup_review");
    assert_eq!(detail["side_effects_started"], false);
    let tasks = succeeded_output(
        &executor,
        invocation("read-status", "parent-run", LIST_TASKS_TOOL, json!({})),
    )
    .await;
    assert_eq!(tasks, json!([]));
}

#[tokio::test]
async fn invalid_pending_reviews_do_not_cancel_tasks_and_can_be_corrected() {
    let runtime = runtime_with_project_conversations().await;
    let executor = LocalTaskToolExecutor::new(Arc::clone(&runtime), "user-1").unwrap();
    let graph = succeeded_output(
        &executor,
        invocation(
            "batch",
            "parent-run",
            CREATE_TASKS_TOOL,
            json!({"tasks": [
                {"client_ref": "one", "title": "One", "objective": "First output",
                 "requires_execution": false, "enabled_builtin_kinds": []},
                {"client_ref": "two", "title": "Two", "objective": "Second output",
                 "requires_execution": false, "enabled_builtin_kinds": []}
            ]}),
        ),
    )
    .await;
    let ids = vec![
        graph["created_tasks"][0]["task_id"].clone(),
        graph["created_tasks"][1]["task_id"].clone(),
    ];
    guide_review(&runtime, "current").await;
    for (index, call) in [
        review_invocation("stale", "old-message", &ids),
        review_invocation(
            "foreign",
            "current",
            &[ids[0].clone(), json!("foreign-task")],
        ),
        review_invocation("duplicate", "current", &[ids[0].clone(), ids[0].clone()]),
    ]
    .into_iter()
    .enumerate()
    {
        let error = preparation_error(executor.execute_tool(&call).await.unwrap());
        assert!(!error.is_empty());
        if index < 2 {
            assert!(error.contains("Current review"));
            assert!(error.contains("current"));
        }
        let parent = runtime
            .get_run_for_host_worker("parent-run")
            .await
            .unwrap()
            .unwrap();
        let review = &parent.input["task_followup_review"];
        assert_eq!(review["pending"], true);
        assert!(review["tasks"]
            .as_array()
            .unwrap()
            .iter()
            .all(|task| task["review_state"] == "pending" && task["status"] != "cancelled"));
    }
    let reviewed =
        succeeded_output(&executor, review_invocation("corrected", "current", &ids)).await;
    assert_eq!(reviewed["reviewed"], true);
    let error = preparation_error(
        executor
            .execute_tool(&review_invocation("already-resolved", "current", &ids))
            .await
            .unwrap(),
    );
    assert!(error.contains("no pending task_followup_review"));
}

#[tokio::test]
async fn review_replaced_after_preflight_is_a_known_transaction_rejection() {
    let runtime = runtime_with_project_conversations().await;
    let executor = LocalTaskToolExecutor::new(Arc::clone(&runtime), "user-1").unwrap();
    let original = succeeded_output(
        &executor,
        invocation(
            "original",
            "parent-run",
            CREATE_TASK_TOOL,
            json!({"title": "Inspect", "objective": "Inspect", "requires_execution": false,
            "enabled_builtin_kinds": []}),
        ),
    )
    .await;
    guide_review(&runtime, "old-review").await;
    let stale_parent = runtime
        .get_run_for_host_worker("parent-run")
        .await
        .unwrap()
        .unwrap();
    guide_review(&runtime, "new-review").await;
    let mut side_effects_started = false;
    let error = super::super::task_followup_tool::resolve(
        &executor,
        &review_invocation("stale-snapshot", "old-review", &[original["id"].clone()]),
        &stale_parent,
        &mut side_effects_started,
    )
    .await
    .unwrap_err();
    assert!(error.contains("storage conflict"));
    assert!(
        !side_effects_started,
        "rolled-back conflict must not become NeedsReview"
    );
    let current = runtime
        .get_run_for_host_worker("parent-run")
        .await
        .unwrap()
        .unwrap();
    assert_eq!(
        current.input["task_followup_review"]["review_message_id"],
        "new-review"
    );
    assert_eq!(current.input["task_followup_review"]["pending"], true);
    assert_ne!(
        current.input["task_followup_review"]["tasks"][0]["status"],
        "cancelled"
    );
    let corrected = succeeded_output(
        &executor,
        review_invocation("current-review", "new-review", &[original["id"].clone()]),
    )
    .await;
    assert_eq!(corrected["reviewed"], true);
}

#[tokio::test]
async fn independent_tasks_dispatch_before_and_after_review_without_reusing_different_work() {
    let runtime = runtime_with_project_conversations().await;
    let executor = LocalTaskToolExecutor::new(Arc::clone(&runtime), "user-1").unwrap();
    let args = json!({"title": "Publish", "objective": "Publish", "requires_execution": false, "enabled_builtin_kinds": []});
    let original = succeeded_output(
        &executor,
        invocation("original", "parent-run", CREATE_TASK_TOOL, args.clone()),
    )
    .await;
    let detail = runtime
        .try_handle(envelope(
            "detail",
            HostCommand::GetConversation(GetConversationCommand {
                owner_user_id: "user-1".into(),
                conversation_id: "conversation-1".into(),
            }),
        ))
        .await
        .unwrap();
    let HostResult::Conversation { conversation } = detail else {
        panic!("conversation result");
    };
    runtime
        .try_handle(envelope(
            "guidance",
            HostCommand::GuideConversationTurn(GuideConversationTurnCommand {
                owner_user_id: "user-1".into(),
                conversation_id: "conversation-1".into(),
                expected_conversation_version: conversation.conversation.version,
                turn_id: "turn-1".into(),
                expected_run_version: None,
                message_id: "latest".into(),
                message: "Continue publishing and inspect the documentation and tests".into(),
                message_metadata: json!({}),
                attachments: vec![],
            }),
        ))
        .await
        .unwrap();
    let inspection = json!({
        "title": "Inspect docs", "objective": "Check the project documentation",
        "requires_execution": false, "enabled_builtin_kinds": ["CodeMaintainerRead"],
    });
    let first = succeeded_output(
        &executor,
        invocation("docs", "parent-run", CREATE_TASK_TOOL, inspection.clone()),
    )
    .await;
    assert_ne!(first["id"], original["id"]);

    let review = succeeded_output(&executor, invocation("review", "parent-run", "resolve_task_followup", json!({
        "review_message_id": "latest", "decisions": [{"task_id": original["id"], "action": "continue", "reason": "Keep the existing publishing work."}]
    }))).await;
    assert_eq!(review["tasks"][0]["state"], "released");
    let verification = json!({
        "title": "Inspect tests", "objective": "Check existing test coverage",
        "requires_execution": false, "enabled_builtin_kinds": ["CodeMaintainerRead"],
    });
    let second = succeeded_output(
        &executor,
        invocation("tests", "parent-run", CREATE_TASK_TOOL, verification),
    )
    .await;
    assert_ne!(second["id"], first["id"]);
    let retry = succeeded_output(
        &executor,
        invocation("retry-docs", "parent-run", CREATE_TASK_TOOL, inspection),
    )
    .await;
    assert_eq!(retry["id"], first["id"]);
    let original = runtime
        .get_task_for_conversation("user-1", "conversation-1", original["id"].as_str().unwrap())
        .await
        .unwrap()
        .unwrap();
    assert_ne!(
        original.status,
        chatos_local_agent_protocol::LocalTaskStatus::Cancelled
    );
}

#[tokio::test]
async fn review_tool_result_feeds_fresh_context_then_dispatches_remaining_work() {
    use super::super::{
        LocalAgentScheduler, LocalToolRegistry, LocalToolScheduler, ToolSchedulerTick,
    };
    use chatos_agent_profiles::{
        ControlPlaneLocalAiStepPlanner, LocalAiStepPlanner, LocalCapabilityResolver,
        LocalModelRuntimeResolver, ResolvedLocalCapabilities, TransientLocalModelRuntime,
    };
    use chatos_ai_runtime::{
        build_contextual_input, AiRuntime, ContextualTurnRunner, ModelRuntimeConfig,
    };
    use chatos_local_agent_protocol::{
        LocalAgentRunClaim, LocalAgentRunStatus, LocalAgentStepOutcome, LocalAgentToolCall,
    };
    use chatos_local_agent_runtime::{LocalAgentProfile, LocalAgentProfileRegistry};

    struct ModelFixture;

    #[async_trait::async_trait]
    impl LocalModelRuntimeResolver for ModelFixture {
        async fn resolve_model_runtime(
            &self,
            _: &str,
            _: &str,
            _: &str,
        ) -> Result<TransientLocalModelRuntime, String> {
            Ok(TransientLocalModelRuntime {
                runner: Arc::new(ContextualTurnRunner::new(AiRuntime::default(), None)),
                model_config: ModelRuntimeConfig {
                    model_capability_revision: "local-test".into(),
                    context_window_tokens: 128_000,
                    output_reserve_tokens: 8_000,
                    protocol_overhead_estimator_id: "responses-json-v1".into(),
                    tokenizer_id: Some("o200k_base".into()),
                    model: "test-model".into(),
                    ..Default::default()
                },
            })
        }
    }

    #[async_trait::async_trait]
    impl LocalCapabilityResolver for ModelFixture {
        async fn resolve_capabilities(
            &self,
            _: &str,
            _: &str,
            _: &str,
        ) -> Result<ResolvedLocalCapabilities, String> {
            Ok(ResolvedLocalCapabilities::default())
        }
    }

    struct ReviewThenDispatch {
        planner: ControlPlaneLocalAiStepPlanner,
        registration_task_id: String,
    }

    #[async_trait::async_trait]
    impl LocalAgentProfile for ReviewThenDispatch {
        async fn execute_step(
            &self,
            claim: &LocalAgentRunClaim,
        ) -> Result<LocalAgentStepOutcome, String> {
            let request = self.planner.prepare_ai_step(claim).await?.request;
            let input = build_contextual_input(
                None,
                None,
                &request.prefixed_input_items,
                &request.current_input_items,
                request.model_request.input,
                None,
            )
            .await?;
            let snapshots = input
                .as_array()
                .unwrap()
                .iter()
                .filter(|item| item["role"] == "system")
                .filter_map(|item| item["content"].as_str())
                .filter_map(|text| serde_json::from_str::<Value>(text).ok())
                .filter(|value| value["type"] == "task_followup_review")
                .collect::<Vec<_>>();
            assert_eq!(snapshots.len(), 1);
            let snapshot = &snapshots[0];
            let completed = claim
                .run
                .continuation_input
                .as_ref()
                .and_then(|continuation| continuation.pointer("/invocations/0"));
            let (id, tool, args) = match completed {
                Some(result) if result["tool_name"] == "resolve_task_followup" => {
                    assert_eq!(result["status"], "succeeded");
                    assert_eq!(snapshot["pending"], false);
                    assert_eq!(snapshot["tasks"][0]["review_state"], "released");
                    for tool in [CREATE_TASK_TOOL, CREATE_TASKS_TOOL] {
                        assert!(request
                            .model_request
                            .tools
                            .iter()
                            .any(|item| item["name"] == tool));
                    }
                    let create = invocation(
                        "remaining",
                        "parent-run",
                        CREATE_TASK_TOOL,
                        json!({
                            "title":"Repair the remaining issues", "objective":"Fix the documented issues",
                            "requires_execution":true, "enabled_builtin_kinds":["CodeMaintainerWrite"],
                        }),
                    );
                    ("remaining", CREATE_TASK_TOOL, create.arguments)
                }
                Some(result) if result["tool_name"] == CREATE_TASK_TOOL => {
                    assert_eq!(result["status"], "succeeded");
                    return Ok(LocalAgentStepOutcome::Succeed {
                        output: json!({"content":"Registration continues and the remaining work was dispatched."}),
                    });
                }
                _ => {
                    assert_eq!(snapshot["pending"], true);
                    (
                        "review",
                        "resolve_task_followup",
                        json!({
                            "review_message_id": snapshot["review_message_id"],
                            "decisions":[{
                                "task_id":self.registration_task_id, "action":"continue",
                                "reason":"The registration task keeps its existing scope.",
                            }],
                        }),
                    )
                }
            };
            let call_id = format!("call-{id}");
            let checkpoint = json!({"response":{
                "request_input_items": input,
                "response_output_items":[{
                    "type":"function_call", "call_id":call_id, "id":format!("fc-{id}"),
                    "name":tool, "arguments":args.to_string(),
                }],
            }});
            Ok(LocalAgentStepOutcome::WaitForTool {
                batch_id: format!("batch-{id}"),
                tool_calls: vec![LocalAgentToolCall {
                    call_id,
                    tool_name: tool.into(),
                    arguments: args,
                    side_effecting: true,
                    requires_approval: false,
                }],
                checkpoint,
            })
        }
    }

    let storage = Arc::new(PostgresClientStorage::connect_isolated().await.unwrap());
    let runtime = Arc::new(LocalAgentRuntime::new(storage));
    runtime.initialize("user-1").await.unwrap();
    add_project_conversation(
        &runtime,
        "conversation-1",
        "project-1",
        "turn-1",
        "parent-run",
    )
    .await;
    let executor = Arc::new(LocalTaskToolExecutor::new(Arc::clone(&runtime), "user-1").unwrap());
    let original = succeeded_output(
        &executor,
        invocation(
            "registration",
            "parent-run",
            CREATE_TASK_TOOL,
            json!({"title":"Registration", "objective":"Finish registration",
               "requires_execution":false, "enabled_builtin_kinds":[]}),
        ),
    )
    .await;
    let registration_task_id = original["id"].as_str().unwrap().to_string();
    guide_review(&runtime, "follow-up").await;

    let planner = ControlPlaneLocalAiStepPlanner::main_chat(ModelFixture, ModelFixture)
        .with_local_tools(super::super::task_tool_definitions::task_model_tools())
        .unwrap();
    let mut profiles = LocalAgentProfileRegistry::new();
    profiles
        .register(
            "main_chat",
            ReviewThenDispatch {
                planner,
                registration_task_id: registration_task_id.clone(),
            },
        )
        .unwrap();
    let model =
        LocalAgentScheduler::new(Arc::clone(&runtime), profiles, "user-1", "model-worker").unwrap();
    let mut registry = LocalToolRegistry::new();
    for tool in ["resolve_task_followup", CREATE_TASK_TOOL] {
        registry.register_shared(tool, executor.clone()).unwrap();
    }
    let tools =
        LocalToolScheduler::new(Arc::clone(&runtime), registry, "user-1", "tool-worker").unwrap();
    for name in ["resolve_task_followup", CREATE_TASK_TOOL] {
        model.run_once().await.unwrap();
        let ToolSchedulerTick::Committed(result) = tools.run_once().await.unwrap() else {
            panic!("expected {name} dispatch");
        };
        assert_eq!(result.invocation.tool_name, name);
        assert_eq!(
            result.invocation.status,
            LocalAgentToolStatus::Succeeded,
            "{:?}",
            result.invocation.error
        );
    }
    model.run_once().await.unwrap();
    let completed = runtime
        .get_run_for_host_worker("parent-run")
        .await
        .unwrap()
        .unwrap();
    assert_eq!(completed.status, LocalAgentRunStatus::Succeeded);
    let tasks = runtime
        .list_tasks_for_conversation(
            "user-1",
            "conversation-1",
            None,
            None,
            None,
            None,
            None,
            Some("parent-run"),
            10,
            0,
        )
        .await
        .unwrap();
    assert_eq!(tasks.len(), 2);
    assert!(tasks
        .iter()
        .any(|task| task.title == "Repair the remaining issues"));
    let registration = tasks
        .iter()
        .find(|task| task.task_id == registration_task_id)
        .unwrap();
    assert_ne!(
        registration.status,
        chatos_local_agent_protocol::LocalTaskStatus::Cancelled
    );
    assert!(registration.input.get("followup_review_state").is_none());
}
