use crate::application::task_tool_definitions::CREATE_TASK_TOOL;
use chatos_local_agent_protocol::LocalTaskStatus;
// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

#[tokio::test]
async fn invalid_hook_updated_input_fails_closed_before_tool_persistence() {
    let (storage, runtime, runner) = fixture().await;
    activate_bundle(
        &storage,
        "bundle-invalid-update",
        vec![matched_hook(
            "invalid-update",
            "PreToolUse",
            "^read_file$",
            "invalid-update-tool",
        )],
    )
    .await;
    let coordinator = LocalHookCoordinator::new(runtime, runner, None).unwrap();
    let error = coordinator
        .gate_tool_outcome(
            &claim(run("run-invalid-update")),
            LocalAgentStepOutcome::WaitForTool {
                batch_id: "batch-invalid".to_string(),
                tool_calls: vec![LocalAgentToolCall {
                    call_id: "call-invalid".to_string(),
                    tool_name: "read_file".to_string(),
                    arguments: json!({"path": "original.txt"}),
                    side_effecting: false,
                    requires_approval: false,
                }],
                checkpoint: json!({"response_id": "response-invalid"}),
            },
            &tool_definitions(),
        )
        .await
        .expect_err("schema-invalid updatedInput must fail closed");

    assert!(error.contains("schema validation failed"), "{error}");
    assert!(error.contains("read_file"), "{error}");
}

#[tokio::test]
async fn denied_builtin_tool_never_reaches_its_executor() {
    let (storage, runtime, runner) = fixture().await;
    activate_bundle(
        &storage,
        "bundle-builtin-deny",
        vec![matched_hook(
            "deny-builtin",
            "PreToolUse",
            "^dangerous$",
            "deny-tool",
        )],
    )
    .await;
    let hooks = Arc::new(LocalHookCoordinator::new(runtime.clone(), runner, None).unwrap());
    let run_claim = create_claimed_run(&runtime, "run-builtin-deny").await;
    let gated = hooks
        .gate_tool_outcome(
            &run_claim,
            LocalAgentStepOutcome::WaitForTool {
                batch_id: "batch-builtin-deny".to_string(),
                tool_calls: vec![LocalAgentToolCall {
                    call_id: "call-builtin-deny".to_string(),
                    tool_name: "dangerous".to_string(),
                    arguments: json!({}),
                    side_effecting: true,
                    requires_approval: false,
                }],
                checkpoint: json!({"response_id": "response-builtin-deny"}),
            },
            &[tool_definition("dangerous")],
        )
        .await
        .expect("gate tool");
    runtime
        .try_handle(envelope(
            "commit-builtin-deny",
            HostCommand::CommitStep(CommitStepCommand {
                owner_user_id: "user-1".to_string(),
                run_id: run_claim.run.run_id,
                claim_token: run_claim.claim_token,
                expected_version: run_claim.run.version,
                outcome: gated,
            }),
        ))
        .await
        .expect("persist gated tool");
    let executions = Arc::new(AtomicUsize::new(0));
    let mut tools = LocalToolRegistry::new();
    tools
        .register(
            "dangerous",
            CountingToolExecutor {
                executions: Arc::clone(&executions),
            },
        )
        .expect("register tool");
    let scheduler = LocalToolScheduler::new(runtime, tools, "user-1", "tool-worker")
        .expect("scheduler")
        .with_hook_coordinator(hooks);

    let ToolSchedulerTick::Committed(result) = scheduler.run_once().await.expect("denial commit")
    else {
        panic!("expected committed denial")
    };

    assert_eq!(executions.load(Ordering::SeqCst), 0);
    assert_eq!(result.invocation.status, LocalAgentToolStatus::Failed);
    assert!(result
        .invocation
        .error
        .as_deref()
        .is_some_and(|error| error.contains("Hook denied")));
}

#[tokio::test]
async fn denied_external_mcp_claim_carries_preflight_failure_to_native_worker() {
    let (storage, runtime, runner) = fixture().await;
    let tool_name = "external_mcp__search__query";
    activate_bundle(
        &storage,
        "bundle-mcp-deny",
        vec![matched_hook(
            "deny-mcp",
            "PreToolUse",
            "^external_mcp__search__query$",
            "deny-tool",
        )],
    )
    .await;
    let hooks = Arc::new(LocalHookCoordinator::new(runtime.clone(), runner, None).unwrap());
    let run_claim = create_claimed_run(&runtime, "run-mcp-deny").await;
    let gated = hooks
        .gate_tool_outcome(
            &run_claim,
            LocalAgentStepOutcome::WaitForTool {
                batch_id: "batch-mcp-deny".to_string(),
                tool_calls: vec![LocalAgentToolCall {
                    call_id: "call-mcp-deny".to_string(),
                    tool_name: tool_name.to_string(),
                    arguments: json!({}),
                    side_effecting: true,
                    requires_approval: false,
                }],
                checkpoint: json!({"response_id": "response-mcp-deny"}),
            },
            &[tool_definition(tool_name)],
        )
        .await
        .expect("gate MCP tool");
    runtime
        .try_handle(envelope(
            "commit-mcp-deny",
            HostCommand::CommitStep(CommitStepCommand {
                owner_user_id: "user-1".to_string(),
                run_id: run_claim.run.run_id,
                claim_token: run_claim.claim_token,
                expected_version: run_claim.run.version,
                outcome: gated,
            }),
        ))
        .await
        .expect("persist gated MCP tool");
    let mut profiles = LocalAgentProfileRegistry::new();
    profiles
        .register(MAIN_CHAT_PROFILE_KEY, NeverModelProfile)
        .expect("profile");
    let model_scheduler =
        LocalAgentScheduler::new(runtime.clone(), profiles, "user-1", "model-worker")
            .expect("model scheduler");
    let host = LocalAgentHostCoordinator::new(runtime, "user-1", Some(model_scheduler), None)
        .expect("host")
        .with_hook_coordinator(hooks);

    let response = host
        .handle_request(envelope(
            "claim-mcp-deny",
            HostCommand::ClaimNextTool(ClaimNextToolCommand {
                owner_user_id: "user-1".to_string(),
                worker_id: "native-worker".to_string(),
                lease_duration_ms: 10_000,
                include_tool_names: None,
                exclude_tool_names: Vec::new(),
                execution_route: None,
            }),
        ))
        .await;
    let Some(HostResult::ToolClaim { claim: Some(claim) }) = response.result else {
        panic!("expected external MCP claim: {response:?}")
    };

    assert_eq!(
        claim.invocation.execution_route,
        LocalAgentToolExecutionRoute::Platform
    );
    let Some(LocalAgentToolOutcome::Failed { error, .. }) = claim.preflight_outcome else {
        panic!("native worker must receive the persisted Hook denial")
    };
    assert!(error.contains("Hook denied"), "{error}");
}

#[tokio::test]
async fn post_tool_use_preserves_tool_failure_and_user_rejection_contracts() {
    let (storage, runtime, runner) = fixture().await;
    activate_bundle(
        &storage,
        "bundle-post-failures",
        vec![matched_hook(
            "post-failures",
            "PostToolUse",
            "^(read_file|write_file)$",
            "post failure context",
        )],
    )
    .await;
    let coordinator = LocalHookCoordinator::new(runtime, runner.clone(), None).unwrap();
    let mut continued = run("run-post-failures");
    continued.continuation_input = Some(json!({
        "type": "tool_results",
        "batch_id": "batch-failures",
        "invocations": [
            {
                "invocation_id": "invocation-tool-failed",
                "call_id": "call-tool-failed",
                "tool_name": "read_file",
                "arguments": {"path": "missing.txt"},
                "status": "failed",
                "error": "file not found"
            },
            {
                "invocation_id": "invocation-user-rejected",
                "call_id": "call-user-rejected",
                "tool_name": "write_file",
                "arguments": {"path": "output.txt"},
                "status": "failed",
                "error": "tool approval rejected by user",
                "approval_status": "rejected"
            }
        ]
    }));
    let original = continued.continuation_input.clone();

    let context = coordinator
        .prefixed_context(&claim(continued.clone()))
        .await
        .expect("post failure context");

    let payloads = runner
        .payloads()
        .into_iter()
        .filter(|payload| payload["hook_event_name"] == "PostToolUse")
        .collect::<Vec<_>>();
    assert_eq!(payloads.len(), 2);
    assert_eq!(payloads[0]["tool_response"]["status"], "failed");
    assert_eq!(payloads[0]["tool_response"]["error"], "file not found");
    assert_eq!(payloads[1]["tool_response"]["status"], "failed");
    assert_eq!(
        payloads[1]["tool_response"]["error"],
        "tool approval rejected by user"
    );
    assert!(combined_context(&context).contains("post failure context"));
    assert_eq!(continued.continuation_input, original);
}

#[tokio::test]
async fn completion_commits_without_dispatching_stop_hooks() {
    let (storage, runtime, runner) = fixture().await;
    activate_bundle(
        &storage, "bundle-stop",
        vec![hook("stop", "Stop", "block"), hook("subagent-stop", "SubagentStop", "block")],
    ).await;
    runtime
        .try_handle(envelope(
            "create-stop-run",
            HostCommand::CreateRun(CreateRunCommand {
                run_id: "run-stop".to_string(),
                owner_user_id: "user-1".to_string(),
                owner_entity_type: "conversation_turn".to_string(),
                owner_entity_id: "turn-stop".to_string(),
                profile_key: MAIN_CHAT_PROFILE_KEY.to_string(),
                model_config_ref: "model-1".to_string(),
                model_config_revision: "revision-1".to_string(),
                capability_policy_revision: "policy-1".to_string(),
                input: json!({
                    "conversation_id": "conversation-stop",
                    "turn_id": "turn-stop",
                    "message": "finish safely",
                }),
                max_iterations: 8,
            }),
        ))
        .await
        .expect("create stop run");
    let mut profiles = LocalAgentProfileRegistry::new();
    profiles.register(MAIN_CHAT_PROFILE_KEY, FinalModelProfile).unwrap();
    let scheduler = LocalAgentScheduler::new(runtime, profiles, "user-1", "model-worker").unwrap();
    let SchedulerTick::Committed(run) = scheduler.run_once().await.unwrap() else {
        panic!("expected completion");
    };
    assert_eq!(run.status, LocalAgentRunStatus::Succeeded);
    assert_eq!(run.iteration, 1);
    assert!(runner.events().is_empty());
}


#[tokio::test]
async fn legacy_plan_loop_policy_dispatches_an_authorized_push_without_planning() {
    workflow_handoff_through_schedulers("execution").await;
}

#[tokio::test]
async fn legacy_plan_loop_policy_dispatches_a_requested_proposal_without_routing() {
    workflow_handoff_through_schedulers("planning").await;
}

struct WorkflowHandoffModel {
    task_kind: &'static str,
}

#[async_trait]
impl LocalAgentProfile for WorkflowHandoffModel {
    async fn execute_step(&self, claim: &LocalAgentRunClaim) -> Result<LocalAgentStepOutcome, String> {
        use crate::application::task_tool_definitions::WAIT_FOR_TASK_COMPLETION_TOOL;
        let (tool_name, arguments) = match claim.run.iteration {
            1 => {
                let planning = self.task_kind == "planning";
                let (title, output, criterion) = if planning {
                    ("Prepare a proposal", "Project evidence and proposal", "The proposal covers the requested change")
                } else {
                    ("Push the current branch", "Remote commit", "The remote branch points to the local commit")
                };
                let request = workflow_request(self.task_kind);
                (CREATE_TASK_TOOL, json!({
                    "task_kind": self.task_kind,
                    "title": title,
                    "objective": request,
                    "expected_outputs": [format!("[R1] {output}")],
                    "acceptance_criteria": [format!("[R1] {criterion}")],
                    "context_summary": request,
                    "attachment_refs": [],
                    "requirements": [{
                        "requirement_id": "R1",
                        "source_quote": request,
                        "interpreted_requirement": request,
                        "requires_change": !planning,
                    }],
                    "requires_execution": !planning,
                    "enabled_builtin_kinds": if planning { vec!["CodeMaintainerRead"] }
                        else { vec!["CodeMaintainerRead", "CodeMaintainerWrite", "TerminalController"] },
                }))
            }
            2 => (WAIT_FOR_TASK_COMPLETION_TOOL, json!({})),
            3 => return Ok(LocalAgentStepOutcome::Succeed {
                output: json!({"content": "Task arranged", "response_output_items": []}),
            }),
            _ => panic!("workflow should have ended after handoff"),
        };
        Ok(LocalAgentStepOutcome::WaitForTool {
            batch_id: format!("batch-{}", claim.run.iteration),
            tool_calls: vec![LocalAgentToolCall {
                call_id: format!("call-{}", claim.run.iteration),
                tool_name: tool_name.into(),
                arguments,
                side_effecting: tool_name == CREATE_TASK_TOOL,
                requires_approval: false,
            }],
            checkpoint: json!({"response": {"response_output_items": []}}),
        })
    }
}

fn workflow_request(task_kind: &str) -> &'static str {
    if task_kind == "planning" {
        "Inspect the current project and propose the change."
    } else {
        "Push the current branch and verify the remote commit."
    }
}

async fn start_workflow_handoff_turn(runtime: &LocalAgentRuntime, task_kind: &str) {
    use chatos_local_agent_protocol::{LocalConversationResourceBinding, LocalConversationResourceKind};
    runtime.try_handle(envelope("create-workflow-chat", HostCommand::CreateConversation(
        CreateConversationCommand {
            conversation_id: "workflow-chat".into(),
            owner_user_id: "user-1".into(),
            title: "Workflow regression".into(),
            resource: Some(LocalConversationResourceBinding {
                kind: LocalConversationResourceKind::Project,
                resource_id: "project-1".into(),
            }),
        }
    ))).await.expect("create conversation");
    runtime.try_handle(envelope("start-workflow-turn", HostCommand::StartConversationTurn(
        StartConversationTurnCommand {
            owner_user_id: "user-1".into(),
            conversation_id: "workflow-chat".into(),
            expected_conversation_version: 1,
            conversation_if_missing: None,
            turn_id: "workflow-turn".into(),
            message_id: "workflow-message".into(),
            run_id: "run-workflow".into(),
            message: workflow_request(task_kind).into(),
            message_metadata: json!({"agent_id": "jiguli"}),
            attachments: vec![],
            model_config_ref: "model-1".into(),
            model_config_revision: "revision-1".into(),
            capability_policy_revision: "policy-1".into(),
            max_iterations: 32,
        }
    ))).await.expect("start workflow turn");
}

async fn workflow_handoff_through_schedulers(expected_kind: &'static str) {
    use crate::application::{
        task_tool_definitions::WAIT_FOR_TASK_COMPLETION_TOOL,
        task_tools::LocalTaskToolExecutor,
    };
    let (storage, runtime, runner) = fixture().await;
    activate_bundle_with_policy(
        &storage,
        "bundle-workflow-handoff",
        vec![hook("session", "SessionStart", "context")],
        Some(plan_first_policy()),
    )
    .await;
    start_workflow_handoff_turn(&runtime, expected_kind).await;
    let hooks = Arc::new(LocalHookCoordinator::new(runtime.clone(), runner, None).unwrap());
    let mut profiles = LocalAgentProfileRegistry::new();
    profiles.register(MAIN_CHAT_PROFILE_KEY, WorkflowHandoffModel { task_kind: expected_kind }).unwrap();
    let model = LocalAgentScheduler::new(runtime.clone(), profiles, "user-1", "model-worker")
        .unwrap();
    let mut registry = LocalToolRegistry::new();
    let executor = Arc::new(LocalTaskToolExecutor::new(runtime.clone(), "user-1").unwrap());
    for name in [CREATE_TASK_TOOL, WAIT_FOR_TASK_COMPLETION_TOOL] {
        registry.register_shared(name, executor.clone()).unwrap();
    }
    let tools = LocalToolScheduler::new(runtime.clone(), registry, "user-1", "tool-worker")
        .unwrap().with_hook_coordinator(hooks);
    for name in [CREATE_TASK_TOOL, WAIT_FOR_TASK_COMPLETION_TOOL] {
        let SchedulerTick::Committed(run) = model.run_once().await.unwrap() else {
            panic!("expected a Main Chat model step");
        };
        assert_eq!(run.run_id, "run-workflow");
        assert_eq!(run.status, LocalAgentRunStatus::WaitingToolResult);
        let ToolSchedulerTick::Committed(result) = tools.run_once().await.unwrap() else {
            panic!("expected {name} to run");
        };
        assert_eq!(result.invocation.tool_name, name);
        assert_eq!(result.invocation.status, LocalAgentToolStatus::Succeeded, "{:?}", result.invocation.error);
        if name == CREATE_TASK_TOOL {
            assert_eq!(result.invocation.arguments["task_kind"], expected_kind);
            assert_eq!(result.invocation.result.unwrap()["task_kind"], expected_kind);
        }
    }
    let SchedulerTick::Committed(run) = model.run_once().await.unwrap() else {
        panic!("expected a final model step");
    };
    assert_eq!(run.run_id, "run-workflow");
    assert_eq!(run.status, LocalAgentRunStatus::Succeeded);
    assert_eq!(run.iteration, 3);
    let tasks = runtime.list_tasks_for_conversation(
        "user-1", "workflow-chat", None, None, None, None, None, Some(&run.run_id), 10, 0,
    ).await.unwrap();
    assert_eq!(tasks.len(), 1);
    assert_eq!(tasks[0].input["task_kind"], expected_kind);
    assert_ne!(tasks[0].status, LocalTaskStatus::Cancelled);
    assert!(tasks[0].input.get("requirement_plan").is_none());
    assert_eq!(
        tasks[0].input["tool_options"]["requires_execution"],
        expected_kind == "execution"
    );
}
