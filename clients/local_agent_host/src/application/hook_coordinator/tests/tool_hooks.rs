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
async fn stop_hook_blocks_before_success_commit_and_repeated_reason_needs_review() {
    let (storage, runtime, runner) = fixture().await;
    activate_bundle(&storage, "bundle-stop", vec![hook("stop", "Stop", "block")]).await;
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
    let hooks =
        Arc::new(LocalHookCoordinator::new(runtime.clone(), runner.clone(), None).expect("hooks"));
    let mut profiles = LocalAgentProfileRegistry::new();
    profiles
        .register(MAIN_CHAT_PROFILE_KEY, FinalModelProfile)
        .expect("profile");
    let scheduler = LocalAgentScheduler::new(runtime, profiles, "user-1", "model-worker")
        .expect("scheduler")
        .with_hook_coordinator(hooks);

    let SchedulerTick::Committed(first) = scheduler.run_once().await.expect("first block") else {
        panic!("expected first block commit")
    };
    assert_eq!(first.status, LocalAgentRunStatus::ContinuationReady);
    assert!(first.terminal_outcome.is_none());
    assert_eq!(
        first.checkpoint["continuation"]["stop_hook_block"]["count"],
        1
    );

    let SchedulerTick::Committed(second) = scheduler.run_once().await.expect("repeat block") else {
        panic!("expected repeat block commit")
    };
    assert_eq!(second.status, LocalAgentRunStatus::NeedsReview);
    assert_eq!(
        second.terminal_outcome.as_ref().expect("review diagnostic")["error"],
        "trusted plugin Hook repeatedly blocked successful completion"
    );
    assert_eq!(runner.events(), vec!["Stop", "Stop"]);
}

#[tokio::test]
async fn plan_first_policy_rejects_unrouted_main_chat_completion() {
    let (storage, runtime, runner) = fixture().await;
    activate_bundle_with_policy(
        &storage,
        "bundle-plan-first",
        vec![hook("session", "SessionStart", "context")],
        Some(plan_first_policy()),
    )
    .await;
    let coordinator = LocalHookCoordinator::new(runtime, runner, None).expect("hooks");
    let output = json!({"content": "reply here", "response_output_items": []});

    let gated = coordinator
        .gate_success_outcome(
            &claim(run("run-unrouted")),
            LocalAgentStepOutcome::Succeed { output },
        )
        .await
        .expect("workflow gate");

    let LocalAgentStepOutcome::Continue { checkpoint } = gated else {
        panic!("unrouted completion must continue")
    };
    assert_eq!(
        checkpoint["continuation"]["reason"],
        "task_route_decision_required"
    );
    assert!(checkpoint["continuation"]["input_items"][0]["content"]
        .as_str()
        .expect("gate guidance")
        .contains("decide_task_route"));
}

#[tokio::test]
async fn repeated_workflow_gate_fails_internal_instead_of_spinning_to_iteration_limit() {
    let (storage, runtime, runner) = fixture().await;
    activate_bundle_with_policy(
        &storage,
        "bundle-plan-repeat",
        vec![hook("session", "SessionStart", "context")],
        Some(plan_first_policy()),
    )
    .await;
    let coordinator = LocalHookCoordinator::new(runtime, runner, None).expect("hooks");
    let output = json!({"content": "reply", "response_output_items": []});
    let first = coordinator
        .gate_success_outcome(
            &claim(run("run-repeat-gate")),
            LocalAgentStepOutcome::Succeed {
                output: output.clone(),
            },
        )
        .await
        .expect("first gate");
    let LocalAgentStepOutcome::Continue { checkpoint } = first else {
        panic!("first gate must provide one recovery continuation")
    };
    let mut repeated = run("run-repeat-gate");
    repeated.checkpoint = checkpoint;

    let second = coordinator
        .gate_success_outcome(
            &claim(repeated),
            LocalAgentStepOutcome::Succeed { output },
        )
        .await
        .expect("repeated gate");
    let LocalAgentStepOutcome::NeedsReview { detail, .. } = second else {
        panic!("repeated deterministic gate must stop")
    };
    assert_eq!(detail["classification"], "failed_internal");
    assert_eq!(detail["reason_code"], "repeated_deterministic_gate");
}

#[tokio::test]
async fn plan_first_policy_allows_an_audited_direct_response() {
    let (storage, runtime, runner) = fixture().await;
    activate_bundle_with_policy(
        &storage,
        "bundle-plan-direct",
        vec![hook("session", "SessionStart", "context")],
        Some(plan_first_policy()),
    )
    .await;
    let routed = run_with_successful_tool(
        &runtime,
        "run-direct-route",
        DECIDE_TASK_ROUTE_TOOL,
        json!({"route": "direct_response", "reason": "ordinary factual answer"}),
    )
    .await;
    let coordinator =
        LocalHookCoordinator::new(runtime, runner, None).expect("workflow coordinator");
    let output = json!({"content": "direct answer", "response_output_items": []});

    let gated = coordinator
        .gate_success_outcome(
            &claim(routed),
            LocalAgentStepOutcome::Succeed {
                output: output.clone(),
            },
        )
        .await
        .expect("direct route gate");

    assert_eq!(gated, LocalAgentStepOutcome::Succeed { output });
}

#[tokio::test]
async fn read_only_investigation_task_satisfies_the_workflow_gate_without_a_plan() {
    workflow_handoff_through_schedulers("durable_investigation", "execution").await;
}

#[tokio::test]
async fn model_selected_planning_satisfies_the_workflow_gate() {
    workflow_handoff_through_schedulers("durable_planning", "planning").await;
}

#[tokio::test]
async fn model_selected_execution_schedules_without_a_requirement_plan() {
    workflow_handoff_through_schedulers("durable_execution", "execution").await;
}

#[tokio::test]
async fn repeated_workflow_tool_failures_stop_before_the_third_model_call() {
    struct RepeatingModel(&'static str);
    #[async_trait]
    impl LocalAgentProfile for RepeatingModel {
        async fn execute_step(&self, claim: &LocalAgentRunClaim) -> Result<LocalAgentStepOutcome, String> {
            assert!(claim.run.iteration <= 2, "the Host must stop before calling the model again");
            Ok(LocalAgentStepOutcome::WaitForTool {
                batch_id: format!("batch-{}", claim.run.iteration),
                tool_calls: vec![LocalAgentToolCall {
                    call_id: format!("call-{}", claim.run.iteration),
                    tool_name: self.0.into(),
                    arguments: json!({"reason": format!("different attempt {}", claim.run.iteration)}),
                    side_effecting: false,
                    requires_approval: false,
                }],
                checkpoint: Value::Null,
            })
        }
    }
    struct RejectedTool(&'static str);
    #[async_trait]
    impl LocalToolExecutor for RejectedTool {
        async fn execute_tool(&self, _: &LocalAgentToolInvocationRecord) -> Result<LocalAgentToolOutcome, String> {
            Ok(LocalAgentToolOutcome::Failed { error: self.0.into(), detail: Value::Null })
        }
    }
    for (name, error) in [
        (DECIDE_TASK_ROUTE_TOOL, "workflow relation identity does not match the current Host-bound draft"),
        (CREATE_TASK_TOOL, "storage conflict: an active requirement workflow already owns planning for this conversation"),
    ] {
        let (_, runtime, runner) = fixture().await;
        start_workflow_handoff_turn(&runtime).await;
        let hooks = Arc::new(LocalHookCoordinator::new(runtime.clone(), runner, None).unwrap());
        let mut profiles = LocalAgentProfileRegistry::new();
        profiles.register(MAIN_CHAT_PROFILE_KEY, RepeatingModel(name)).unwrap();
        let model = LocalAgentScheduler::new(runtime.clone(), profiles, "user-1", "model-worker")
            .unwrap().with_hook_coordinator(hooks);
        let mut registry = LocalToolRegistry::new();
        registry.register(name, RejectedTool(error)).unwrap();
        let tools = LocalToolScheduler::new(runtime, registry, "user-1", "tool-worker").unwrap();
        for _ in 0..2 {
            let SchedulerTick::Committed(run) = model.run_once().await.unwrap() else {
                panic!("expected a model step");
            };
            assert_eq!(run.status, LocalAgentRunStatus::WaitingToolResult);
            let ToolSchedulerTick::Committed(result) = tools.run_once().await.unwrap() else {
                panic!("expected a failed tool");
            };
            assert_eq!(result.invocation.status, LocalAgentToolStatus::Failed);
        }
        let SchedulerTick::Committed(run) = model.run_once().await.unwrap() else {
            panic!("expected the retry limit to close the Run");
        };
        assert_eq!(run.status, LocalAgentRunStatus::NeedsReview);
        let detail = &run.terminal_outcome.unwrap()["detail"];
        assert_eq!(detail["reason_code"], "workflow_tool_retry_limit");
        assert_eq!(detail["failed_attempts"], 2);
    }
}

struct WorkflowHandoffModel {
    route: &'static str,
}

#[async_trait]
impl LocalAgentProfile for WorkflowHandoffModel {
    async fn execute_step(&self, claim: &LocalAgentRunClaim) -> Result<LocalAgentStepOutcome, String> {
        use crate::application::task_tool_definitions::WAIT_FOR_TASK_COMPLETION_TOOL;
        let (tool_name, arguments) = match claim.run.iteration {
            1 => (
                DECIDE_TASK_ROUTE_TOOL,
                json!({"route": self.route, "reason": "workflow fixture"}),
            ),
            2 => (CREATE_TASK_TOOL, json!({
                "title": "Inspect project evidence",
                "objective": "Inspect the current project evidence and deliver the requested report",
                "expected_outputs": ["[R1] Evidence report"],
                "acceptance_criteria": ["[R1] Report cites inspected evidence without modifying code or Git"],
                "context_summary": "The user requested inspection of the current project.",
                "requirements": [{
                    "requirement_id": "R1",
                    "source_quote": "Inspect the current project.",
                    "interpreted_requirement": "Inspect project evidence and report the findings",
                    "requires_change": false,
                }],
                "requires_execution": false,
                "enabled_builtin_kinds": ["CodeMaintainerRead"],
            })),
            3 => (WAIT_FOR_TASK_COMPLETION_TOOL, json!({})),
            4 => return Ok(LocalAgentStepOutcome::Succeed {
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

async fn start_workflow_handoff_turn(runtime: &LocalAgentRuntime) {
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
            message: "Inspect the current project.".into(),
            message_metadata: json!({"agent_id": "jiguli"}),
            attachments: vec![],
            model_config_ref: "model-1".into(),
            model_config_revision: "revision-1".into(),
            capability_policy_revision: "policy-1".into(),
            max_iterations: 32,
        }
    ))).await.expect("start workflow turn");
}

async fn workflow_handoff_through_schedulers(
    route: &'static str,
    expected_kind: &str,
) {
    use crate::application::{
        task_process_tools::{LocalTaskProcessToolExecutor, TASK_OUTCOME_REPORT_TOOL},
        task_tool_definitions::WAIT_FOR_TASK_COMPLETION_TOOL, task_tools::LocalTaskToolExecutor,
    };
    let (storage, runtime, runner) = fixture().await;
    activate_bundle_with_policy(
        &storage,
        "bundle-workflow-handoff",
        vec![hook("session", "SessionStart", "context")],
        Some(plan_first_policy()),
    )
    .await;
    start_workflow_handoff_turn(&runtime).await;
    let hooks = Arc::new(LocalHookCoordinator::new(runtime.clone(), runner, None).unwrap());
    let mut profiles = LocalAgentProfileRegistry::new();
    profiles.register(MAIN_CHAT_PROFILE_KEY, WorkflowHandoffModel { route }).unwrap();
    let model = LocalAgentScheduler::new(runtime.clone(), profiles, "user-1", "model-worker")
        .unwrap().with_hook_coordinator(hooks.clone());
    let mut registry = LocalToolRegistry::new();
    let executor = Arc::new(LocalTaskToolExecutor::new(runtime.clone(), "user-1").unwrap());
    for name in [DECIDE_TASK_ROUTE_TOOL, CREATE_TASK_TOOL, WAIT_FOR_TASK_COMPLETION_TOOL] {
        registry.register_shared(name, executor.clone()).unwrap();
    }
    let tools = LocalToolScheduler::new(runtime.clone(), registry, "user-1", "tool-worker")
        .unwrap().with_hook_coordinator(hooks);
    for name in [DECIDE_TASK_ROUTE_TOOL, CREATE_TASK_TOOL, WAIT_FOR_TASK_COMPLETION_TOOL] {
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
            assert!(result.invocation.arguments.get("task_kind").is_none());
            assert_eq!(result.invocation.result.unwrap()["task_kind"], expected_kind);
        }
    }
    let SchedulerTick::Committed(run) = model.run_once().await.unwrap() else {
        panic!("expected a final model step");
    };
    assert_eq!(run.run_id, "run-workflow");
    assert_eq!(run.status, LocalAgentRunStatus::Succeeded);
    assert_eq!(run.iteration, 4);
    let tasks = runtime.list_tasks_for_conversation(
        "user-1", "workflow-chat", None, None, None, None, None, Some(&run.run_id), 10, 0,
    ).await.unwrap();
    assert_eq!(tasks.len(), 1);
    assert_eq!(tasks[0].input["task_kind"], expected_kind);
    assert_ne!(tasks[0].status, LocalTaskStatus::Cancelled);
    if route == "durable_investigation" {
        let task_run = runtime.get_run_for_host_worker(
            tasks[0].active_run_id.as_deref().expect("scheduled investigation"),
        ).await.unwrap().unwrap();
        assert!(task_run.input.get("required_evidence").is_none());
        assert!(task_run.input["git_evidence"].is_null());
        let report = LocalTaskProcessToolExecutor::new(runtime.clone(), "user-1").unwrap()
            .execute_tool(&LocalAgentToolInvocationRecord {
                invocation_id: "report-invocation".into(),
                run_id: task_run.run_id,
                batch_id: "report-batch".into(),
                call_id: "report-call".into(),
                tool_name: TASK_OUTCOME_REPORT_TOOL.into(),
                execution_route: LocalAgentToolExecutionRoute::Shared,
                arguments: json!({
                    "result_status": "succeeded",
                    "reason": "Source investigation complete",
                    "final_response": "Reported the source trace",
                    "acceptance_checks": [{
                        "criterion_index": 0,
                        "status": "passed",
                        "evidence": "Source reading traced price.go through tiered_settle.go."
                    }],
                }),
                status: LocalAgentToolStatus::Running,
                version: 1,
                result: None,
                error: None,
                side_effecting: false,
                requires_approval: false,
                approval_status: LocalAgentToolApprovalStatus::NotRequired,
                approval_decided_by: None,
                approval_reason: None,
                approval_decided_at_unix_ms: None,
                claim_token: None,
                claim_until_unix_ms: None,
                created_at_unix_ms: 0,
                updated_at_unix_ms: 0,
            }).await.unwrap();
        let LocalAgentToolOutcome::Succeeded { output } = report else {
            panic!("source investigation must pass without any Git calls: {report:?}");
        };
        assert_eq!(output["reported"], true);
        assert_eq!(output["result_status"], "succeeded");
    }
}

#[test]
fn workflow_replay_omits_oversized_tool_outputs() {
    let output = json!({
        "content":"continue",
        "request_input_items":[{
            "type":"function_call_output",
            "call_id":"call-large",
            "output":"x".repeat(OUTPUT_SPILL_THRESHOLD_BYTES + 1)
        }],
        "response_output_items":[]
    });

    let LocalAgentStepOutcome::Continue { checkpoint } = workflow_completion_outcome(
        &run("run-large-workflow-output"),
        &output,
        "task_route_decision_required",
        "choose a route",
    ) else {
        panic!("workflow gate must continue")
    };
    let compact = checkpoint["response"]["request_input_items"][0]["output"]
        .as_str()
        .expect("compacted output");
    let compact: Value = serde_json::from_str(compact).expect("compaction metadata");
    assert_eq!(compact["_chatos_workflow_replay"]["omitted"], true);
    assert_eq!(
        compact["_chatos_workflow_replay"]["original_bytes"],
        OUTPUT_SPILL_THRESHOLD_BYTES + 1
    );
    assert_eq!(
        compact["_chatos_workflow_replay"]["sha256"]
            .as_str()
            .expect("sha256")
            .len(),
        64
    );
}

#[tokio::test]
async fn planning_task_cannot_replace_survey_or_plan_save_with_plain_text() {
    let (_storage, runtime, runner) = fixture().await;
    let coordinator = LocalHookCoordinator::new(runtime, runner, None).expect("hooks");
    let mut planning = run("run-planning-plain-text");
    planning.profile_key = TASK_EXECUTION_PROFILE_KEY.to_string();
    planning.owner_entity_type = "task".to_string();
    planning.owner_entity_id = "task-planning".to_string();
    planning.input = json!({
        "task_kind": "planning",
        "source_conversation_id": "conversation-1",
    });

    let gated = coordinator
        .gate_success_outcome(
            &claim(planning),
            LocalAgentStepOutcome::Succeed {
                output: json!({"content": "please answer these questions"}),
            },
        )
        .await
        .expect("planning completion gate");

    let LocalAgentStepOutcome::Continue { checkpoint } = gated else {
        panic!("planning prose must not finish")
    };
    assert_eq!(
        checkpoint["continuation"]["reason"],
        "planning_task_requires_plan"
    );
    let guidance = checkpoint["continuation"]["input_items"][0]["content"]
        .as_str()
        .expect("planning guidance");
    assert!(guidance.contains("requirement_survey_create"));
    assert!(guidance.contains("requirement_plan_save"));
}

#[tokio::test]
async fn stop_hook_distinct_blocks_are_bounded_before_an_infinite_loop() {
    let (storage, runtime, runner) = fixture().await;
    activate_bundle(
        &storage,
        "bundle-changing-stop",
        vec![hook("stop", "Stop", "block-changing")],
    )
    .await;
    let coordinator = LocalHookCoordinator::new(runtime, runner, None).expect("hooks");
    let mut candidate = run("run-changing-stop");
    candidate.iteration = 1;
    let output = json!({
        "content": "candidate",
        "response_output_items": [],
        "request_input_items": []
    });

    for expected_count in 1..MAXIMUM_STOP_BLOCKS {
        let gated = coordinator
            .gate_success_outcome(
                &claim(candidate.clone()),
                LocalAgentStepOutcome::Succeed {
                    output: output.clone(),
                },
            )
            .await
            .expect("bounded stop gate");
        let LocalAgentStepOutcome::Continue { checkpoint } = gated else {
            panic!("block {expected_count} should continue")
        };
        assert_eq!(
            checkpoint["continuation"]["stop_hook_block"]["count"],
            expected_count
        );
        candidate.checkpoint = checkpoint;
        candidate.iteration += 1;
    }

    let third = coordinator
        .gate_success_outcome(&claim(candidate), LocalAgentStepOutcome::Succeed { output })
        .await
        .expect("maximum stop gate");
    let LocalAgentStepOutcome::NeedsReview { detail, .. } = third else {
        panic!("maximum stop block must require review")
    };
    assert_eq!(detail["stop_block_count"], MAXIMUM_STOP_BLOCKS);
    assert_eq!(detail["repeated_reason"], false);
}

#[tokio::test]
async fn delegated_success_uses_subagent_stop_and_non_success_skips_terminal_hooks() {
    let (storage, runtime, runner) = fixture().await;
    activate_bundle(
        &storage,
        "bundle-subagent-stop",
        vec![
            hook("stop", "Stop", "block"),
            hook("subagent-stop", "SubagentStop", "block"),
        ],
    )
    .await;
    let parent = run("parent-stop-run");
    storage
        .create_run(&command("create-parent-stop"), &parent, "parent-stop-event")
        .await
        .expect("create parent");
    let coordinator = LocalHookCoordinator::new(runtime, runner.clone(), None).expect("hooks");
    let mut task = run("task-stop-run");
    task.owner_entity_type = "task".to_string();
    task.owner_entity_id = "task-stop".to_string();
    task.profile_key = TASK_EXECUTION_PROFILE_KEY.to_string();
    task.iteration = 1;
    task.input = json!({
        "prompt": "work",
        "source_run_id": "parent-stop-run",
        "source_conversation_id": "conversation-1",
    });

    let failed = LocalAgentStepOutcome::Fail {
        error: "model failed".to_string(),
        detail: Value::Null,
    };
    assert_eq!(
        coordinator
            .gate_success_outcome(&claim(task.clone()), failed.clone())
            .await
            .expect("non-success gate"),
        failed
    );
    assert!(runner.events().is_empty());

    let gated = coordinator
        .gate_success_outcome(
            &claim(task),
            LocalAgentStepOutcome::Succeed {
                output: json!({
                    "content": "done",
                    "response_output_items": [],
                    "request_input_items": []
                }),
            },
        )
        .await
        .expect("subagent stop gate");
    assert!(matches!(gated, LocalAgentStepOutcome::Continue { .. }));
    assert_eq!(runner.events(), vec!["SubagentStop"]);
    let payload = runner.payloads().pop().expect("SubagentStop payload");
    assert_eq!(payload["agent_id"], "task-stop-run");
    assert_eq!(payload["agent_type"], "task_execution");
}
