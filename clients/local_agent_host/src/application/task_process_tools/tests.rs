use super::*;
use chatos_client_storage::PostgresClientStorage;
use chatos_local_agent_protocol::{
    ClaimNextRunCommand, ClaimNextToolCommand, CommitStepCommand, CommitToolCommand,
    CreateRunCommand, HostCommand, HostRequestEnvelope, HostResult, LocalAgentStepOutcome,
    LocalAgentToolApprovalStatus, LocalAgentToolCall, LocalAgentToolStatus,
    LOCAL_AGENT_PROTOCOL_VERSION,
};

#[test]
fn definitions_preserve_tool_names_without_requiring_checklists() {
    let tools = task_process_model_tools();
    assert_eq!(tools[0]["name"], TASK_PROCESS_ALLOCATE_SERVICE_TOOL);
    assert_eq!(tools[1]["name"], TASK_PROCESS_RECORD_TOOL);
    assert_eq!(tools[2]["name"], TASK_OUTCOME_REPORT_TOOL);
    for tool in &tools[1..] {
        assert!(tool["parameters"]["properties"]
            .get("acceptance_checks")
            .is_none());
    }
    assert_eq!(tools[2]["parameters"]["required"], json!(["result_status"]));
    assert!(tools[2]["parameters"]["properties"]["final_response"]
        .get("maxLength")
        .is_none());
    assert!(
        tools[2]["parameters"]["properties"]["blocker"]["properties"]
            .get("affected_task_ids")
            .is_none()
    );
    let prompt = task_process_prompt_item().to_string();
    assert!(prompt.contains("meaningful progress"));
    assert!(prompt.contains(TASK_PROCESS_ALLOCATE_SERVICE_TOOL));
    assert!(prompt.contains("plain final response"));
}

#[test]
fn service_registry_avoids_busy_and_run_reserved_ports() {
    let occupied =
        TcpListener::bind(SocketAddrV4::new(Ipv4Addr::LOCALHOST, 0)).expect("occupied listener");
    let occupied_port = occupied.local_addr().unwrap().port();
    let mut registry = RunServicePortRegistry::default();
    let first = registry
        .allocate("run-1", "backend", Some(occupied_port), "http")
        .expect("first allocation");
    assert_ne!(first.port, occupied_port);
    let same = registry
        .allocate("run-1", "backend", Some(18080), "http")
        .expect("idempotent allocation");
    assert_eq!(same, first);
    let second = registry
        .allocate("run-1", "frontend", Some(first.port), "http")
        .expect("second allocation");
    assert_ne!(second.port, first.port);
    assert_eq!(registry.release("run-1", "backend"), Some(first));
    assert!(registry.release("run-1", "backend").is_none());
}

async fn runtime_with_run(profile_key: &str, owner_entity_type: &str) -> Arc<LocalAgentRuntime> {
    runtime_with_input(profile_key, owner_entity_type, json!({"prompt":"do work"})).await
}

async fn runtime_with_input(
    profile_key: &str,
    owner_entity_type: &str,
    input: Value,
) -> Arc<LocalAgentRuntime> {
    let storage = Arc::new(
        PostgresClientStorage::connect_isolated()
            .await
            .expect("storage"),
    );
    let runtime = Arc::new(LocalAgentRuntime::new(storage));
    runtime.initialize("user-1").await.expect("initialize");
    runtime
        .try_handle(HostRequestEnvelope {
            protocol_version: LOCAL_AGENT_PROTOCOL_VERSION,
            command_id: "create-run".to_string(),
            command: HostCommand::CreateRun(CreateRunCommand {
                run_id: "run-1".to_string(),
                owner_user_id: "user-1".to_string(),
                owner_entity_type: owner_entity_type.to_string(),
                owner_entity_id: "task-1".to_string(),
                profile_key: profile_key.to_string(),
                model_config_ref: "model-1".to_string(),
                model_config_revision: "revision-1".to_string(),
                capability_policy_revision: "policy-1".to_string(),
                input,
                max_iterations: 8,
            }),
        })
        .await
        .expect("create run");
    runtime
}

async fn persist_successful_evidence_tools(
    runtime: &Arc<LocalAgentRuntime>,
    tools: Vec<(&str, Value, Value)>,
) {
    let HostResult::Claim { claim: Some(claim) } = runtime
        .try_handle(HostRequestEnvelope {
            protocol_version: LOCAL_AGENT_PROTOCOL_VERSION,
            command_id: "claim-evidence-run".into(),
            command: HostCommand::ClaimNextRun(ClaimNextRunCommand {
                owner_user_id: "user-1".into(),
                worker_id: "model-worker".into(),
                lease_duration_ms: 30_000,
            }),
        })
        .await
        .expect("claim evidence Run")
    else {
        panic!("expected evidence Run claim")
    };
    let calls = tools
        .iter()
        .enumerate()
        .map(|(index, (name, arguments, _))| LocalAgentToolCall {
            call_id: format!("evidence-call-{index}"),
            tool_name: (*name).into(),
            arguments: arguments.clone(),
            side_effecting: false,
            requires_approval: false,
        })
        .collect();
    runtime
        .try_handle(HostRequestEnvelope {
            protocol_version: LOCAL_AGENT_PROTOCOL_VERSION,
            command_id: "queue-evidence-tools".into(),
            command: HostCommand::CommitStep(CommitStepCommand {
                owner_user_id: "user-1".into(),
                run_id: claim.run.run_id,
                claim_token: claim.claim_token,
                expected_version: claim.run.version,
                outcome: LocalAgentStepOutcome::WaitForTool {
                    batch_id: "evidence-batch".into(),
                    tool_calls: calls,
                    checkpoint: json!({"phase":"collect_evidence"}),
                },
            }),
        })
        .await
        .expect("queue evidence tools");
    for claim_number in 0..tools.len() {
        let HostResult::ToolClaim {
            claim: Some(tool_claim),
        } = runtime
            .try_handle(HostRequestEnvelope {
                protocol_version: LOCAL_AGENT_PROTOCOL_VERSION,
                command_id: format!("claim-evidence-tool-{claim_number}"),
                command: HostCommand::ClaimNextTool(ClaimNextToolCommand {
                    owner_user_id: "user-1".into(),
                    worker_id: "platform-worker".into(),
                    lease_duration_ms: 30_000,
                    include_tool_names: Some(
                        tools
                            .iter()
                            .map(|(name, _, _)| (*name).to_string())
                            .collect::<BTreeSet<_>>()
                            .into_iter()
                            .collect(),
                    ),
                    exclude_tool_names: Vec::new(),
                    execution_route: None,
                }),
            })
            .await
            .expect("claim evidence tool")
        else {
            panic!("expected evidence Tool claim")
        };
        let index = tool_claim
            .invocation
            .call_id
            .strip_prefix("evidence-call-")
            .unwrap()
            .parse::<usize>()
            .unwrap();
        runtime
            .try_handle(HostRequestEnvelope {
                protocol_version: LOCAL_AGENT_PROTOCOL_VERSION,
                command_id: format!("commit-evidence-tool-{index}"),
                command: HostCommand::CommitTool(CommitToolCommand {
                    owner_user_id: "user-1".into(),
                    invocation_id: tool_claim.invocation.invocation_id,
                    claim_token: tool_claim.claim_token,
                    expected_version: tool_claim.invocation.version,
                    outcome: LocalAgentToolOutcome::Succeeded {
                        output: tools[index].2.clone(),
                    },
                }),
            })
            .await
            .expect("commit evidence tool");
    }
}

fn invocation(tool_name: &str, arguments: Value) -> LocalAgentToolInvocationRecord {
    LocalAgentToolInvocationRecord {
        invocation_id: "invocation-1".to_string(),
        run_id: "run-1".to_string(),
        batch_id: "batch-1".to_string(),
        call_id: "call-1".to_string(),
        tool_name: tool_name.to_string(),
        execution_route: chatos_local_agent_protocol::LocalAgentToolExecutionRoute::Shared,
        arguments,
        side_effecting: false,
        requires_approval: false,
        approval_status: LocalAgentToolApprovalStatus::NotRequired,
        approval_decided_by: None,
        approval_reason: None,
        approval_decided_at_unix_ms: None,
        status: LocalAgentToolStatus::Running,
        result: None,
        error: None,
        version: 2,
        claim_token: Some("claim-1".to_string()),
        claim_until_unix_ms: Some(i64::MAX),
        created_at_unix_ms: 1,
        updated_at_unix_ms: 1,
    }
}

#[tokio::test]
async fn process_tools_execute_only_for_task_owned_task_execution_runs() {
    let executor = LocalTaskProcessToolExecutor::new(
        runtime_with_run("task_execution", "task").await,
        "user-1",
    )
    .expect("executor");
    let outcome = executor
        .execute_tool(&invocation(
            TASK_PROCESS_RECORD_TOOL,
            json!({"operation": "append", "heading": "Verify", "content": "Tests pass"}),
        ))
        .await
        .expect("record process");
    let LocalAgentToolOutcome::Succeeded { output } = outcome else {
        panic!("expected successful process record")
    };
    assert_eq!(output["recorded"], true);

    let wrong_scope = LocalTaskProcessToolExecutor::new(
        runtime_with_run("main_chat", "conversation_turn").await,
        "user-1",
    )
    .expect("executor");
    let error = wrong_scope
        .execute_tool(&invocation(
            TASK_OUTCOME_REPORT_TOOL,
            json!({"status": "succeeded", "reason": "done"}),
        ))
        .await
        .expect_err("Main Chat must not use Task process tools");
    assert!(error.contains("active Task execution"));
}

fn git_evidence_input() -> Value {
    json!({
        "prompt": "inspect Git status and diff",
        "acceptance_report_version": 1,
        "acceptance_criteria": ["Git evidence is verified"],
        "git_evidence": "snapshot_and_all_current_diffs"
    })
}

fn successful_git_report() -> Value {
    json!({
        "result_status": "succeeded",
        "reason": "Git evidence verified",
        "final_response": "verified",
        "acceptance_checks": [{
            "criterion_index": 0,
            "status": "passed",
            "evidence": "Snapshot and diffs were read"
        }]
    })
}

#[tokio::test]
async fn a_legacy_inferred_git_gate_does_not_block_source_only_acceptance() {
    let runtime = runtime_with_input("task_execution", "task", json!({
        "prompt": "只读追踪 DeepSeek 定价到结算，不修改代码或 Git",
        "acceptance_report_version": 1,
        "acceptance_criteria": ["实读定价与结算源码"],
        "required_evidence": {
            "schema_version": 1,
            "git": {"snapshot_tool":"project_git_snapshot", "require_repository":true, "diff_coverage":"none"}
        }
    })).await;
    let executor = LocalTaskProcessToolExecutor::new(runtime, "user-1").unwrap();
    let outcome = executor.execute_tool(&invocation(TASK_OUTCOME_REPORT_TOOL, json!({
        "result_status": "succeeded",
        "reason": "验收已完成",
        "final_response": "已追踪定价到结算",
        "acceptance_checks": [{"criterion_index":0, "status":"passed", "evidence":"已读取 price.go 和 tiered_settle.go"}]
    }))).await.unwrap();
    let LocalAgentToolOutcome::Succeeded { output } = outcome else {
        panic!("legacy inferred Git evidence must not block an independent acceptance report");
    };
    assert_eq!(output["reported"], true);
    assert_eq!(output["result_status"], "succeeded");
}

#[tokio::test]
async fn truncated_git_history_does_not_override_the_agent_outcome() {
    let runtime = runtime_with_input("task_execution", "task", git_evidence_input()).await;
    persist_successful_evidence_tools(
        &runtime,
        vec![(
            "project_git_snapshot",
            json!({}),
            json!({"is_repository":true,"truncated":true,"changes":[]}),
        )],
    )
    .await;
    let executor = LocalTaskProcessToolExecutor::new(runtime, "user-1").unwrap();
    let LocalAgentToolOutcome::Succeeded { output } = executor
        .execute_tool(&invocation(
            TASK_OUTCOME_REPORT_TOOL,
            successful_git_report(),
        ))
        .await
        .unwrap()
    else {
        panic!("outcome report should be accepted")
    };
    assert_eq!(output["reported"], true);
    assert_eq!(output["result_status"], "succeeded");
}

#[tokio::test]
async fn legacy_progress_is_preserved_without_grading_checks() {
    let executor = LocalTaskProcessToolExecutor::new(
        runtime_with_input(
            "task_execution",
            "task",
            json!({
                "prompt": "do work",
                "acceptance_report_version": 1,
                "source_user_message": "Saved",
                "acceptance_criteria": ["Saved", "Verified", "Recheck unrelated roles"]
            }),
        )
        .await,
        "user-1",
    )
    .unwrap();
    let outcome = executor
        .execute_tool(&invocation(
            TASK_PROCESS_RECORD_TOOL,
            json!({
                "acceptance_checks": [
                    {"criterion_index":0,"status":"passed","evidence":"Saved row exists"},
                    {"criterion_index":1,"status":"in_progress"},
                    {"criterion_index":2,"status":"not_applicable","evidence":"This project has no role routes or role configuration"}
                ]
            }),
        ))
        .await
        .expect("record live acceptance progress");
    let LocalAgentToolOutcome::Succeeded { output } = outcome else {
        panic!("expected successful progress update")
    };
    assert_eq!(output["acceptance_checks"][0]["status"], "passed");
    assert_eq!(output["acceptance_checks"][1]["status"], "in_progress");
    assert_eq!(output["acceptance_checks"][2]["status"], "not_applicable");

    for (tool, input) in [
        (
            TASK_PROCESS_RECORD_TOOL,
            json!({"acceptance_checks":[{"criterion_index":10,"status":"failed"}]}),
        ),
        (
            TASK_OUTCOME_REPORT_TOOL,
            json!({"result_status":"succeeded","final_response":"Done"}),
        ),
    ] {
        let outcome = executor
            .execute_tool(&invocation(tool, input))
            .await
            .unwrap();
        assert!(matches!(outcome, LocalAgentToolOutcome::Succeeded { .. }));
    }

    let outcome = executor
        .execute_tool(&invocation(
            TASK_PROCESS_RECORD_TOOL,
            json!({"acceptance_checks":[{"criterion_index":0,"status":"not_applicable","evidence":"Nothing saved"}]}),
        ))
        .await
        .expect("record the model’s applicability finding");
    assert!(matches!(outcome, LocalAgentToolOutcome::Succeeded { .. }));
}

#[tokio::test]
async fn planning_task_can_report_an_accepted_proposal_without_publishing_it() {
    let executor = LocalTaskProcessToolExecutor::new(
        runtime_with_input(
            "task_execution",
            "task",
            json!({
                "task_kind":"planning",
                "acceptance_report_version":1,
                "acceptance_criteria":["Deliver the requested proposal"],
                "expected_outputs":["A proposal in the Task result"]
            }),
        )
        .await,
        "user-1",
    )
    .unwrap();

    let LocalAgentToolOutcome::Succeeded { output } = executor
        .execute_tool(&invocation(
            TASK_OUTCOME_REPORT_TOOL,
            json!({
                "result_status":"succeeded",
                "reason":"The proposal is complete",
                "final_response":"The proposal is ready.",
                "acceptance_checks":[{
                    "criterion_index":0,
                    "status":"passed",
                    "evidence":"The proposal text was drafted"
                }]
            }),
        ))
        .await
        .unwrap()
    else {
        panic!("expected the proposal to be accepted")
    };
    assert_eq!(output["reported"], true);
}

#[tokio::test]
async fn outcome_executor_records_findings_and_preserves_the_full_response() {
    let executor = LocalTaskProcessToolExecutor::new(runtime_with_input("task_execution","task",json!({"acceptance_report_version":1,"acceptance_criteria":["Short response"],"final_response_max_chars":4})).await,"user-1").unwrap();
    let mut report = json!({"status":"succeeded","reason":"done","final_response":"中文\n!!","acceptance_checks":[{"criterion_index":0,"status":"passed","evidence":"Checked actual final response"}]});
    let outcome = executor
        .execute_tool(&invocation(TASK_OUTCOME_REPORT_TOOL, report.clone()))
        .await
        .unwrap();
    let LocalAgentToolOutcome::Succeeded { output } = outcome else {
        panic!("the Host should record the full report")
    };
    assert_eq!(output["final_response"], report["final_response"]);
    report["final_response"] = json!("中文");
    report["acceptance_checks"][0]["status"] = json!("not_verified");
    let LocalAgentToolOutcome::Succeeded { output } = executor
        .execute_tool(&invocation(TASK_OUTCOME_REPORT_TOOL, report.clone()))
        .await
        .expect("completed evaluation may have an unverified finding")
    else {
        panic!("accepted incomplete acceptance report")
    };
    assert_eq!(output["status"], "succeeded");
    assert_eq!(output["acceptance_checks"][0]["status"], "not_verified");
    report["status"] = json!("blocked");
    let LocalAgentToolOutcome::Succeeded { output } = executor
        .execute_tool(&invocation(TASK_OUTCOME_REPORT_TOOL, report.clone()))
        .await
        .unwrap()
    else {
        panic!("accepted blocked report")
    };
    assert_eq!(output["status"], "blocked");
    assert_eq!(output["final_response"], "中文");
    assert_eq!(output["final_response_chars"], 2);
    report["status"] = json!("succeeded");
    report["acceptance_checks"][0]["status"] = json!("passed");
    assert!(executor
        .execute_tool(&invocation(TASK_OUTCOME_REPORT_TOOL, report))
        .await
        .is_ok());
}

#[tokio::test]
async fn selected_research_plugin_does_not_require_successful_plugin_delivery() {
    let executor = LocalTaskProcessToolExecutor::new(
            runtime_with_input(
                "task_execution",
                "task",
                json!({
                    "acceptance_report_version": 1,
                    "acceptance_criteria": ["Attempt browser research; HTTP fallback may supply the sourced text report"],
                    "tool_options": {
                        "requires_execution": true,
                        "enabled_builtin_kinds": ["TerminalController"],
                        "plugin_hints": [{"plugin_key":"browser-cdp","component_key":"browser-cdp-mcp","reason":"research; fall back to HTTP when unavailable"}]
                    }
                }),
            )
            .await,
            "user-1",
        )
        .unwrap();
    // No successful capability_invoke exists in this Run. The report still must
    // cover the actual criterion and disclose the fallback, not invent an artifact.
    let outcome = executor
            .execute_tool(&invocation(
                TASK_OUTCOME_REPORT_TOOL,
                json!({
                    "status":"succeeded",
                    "reason":"Research delivered using the allowed fallback; screenshot unavailable",
                    "final_response":"HTTP sources and research findings; no visual layout claims.",
                    "acceptance_checks":[{"criterion_index":0,"status":"passed","evidence":"Browser unavailable; HTTP GET returned 200 and report cites the retrieved content"}]
                }),
            ))
            .await
            .expect("allowed fallback must not require a successful Plugin invocation");
    let LocalAgentToolOutcome::Succeeded { output } = outcome else {
        panic!("expected accepted research report")
    };
    assert_eq!(output["status"], "succeeded");
}

#[tokio::test]
async fn completed_plugin_attempt_can_report_an_unverified_deliverable() {
    let executor = LocalTaskProcessToolExecutor::new(
            runtime_with_input(
                "task_execution",
                "task",
                json!({
                    "acceptance_report_version":1,
                    "acceptance_criteria":["Persist and verify the requested plan in Solution Studio"],
                    "tool_options":{"plugin_hints":[{"plugin_key":"solution-studio","component_key":"solution-authoring-mcp","reason":"persist the plan"}]}
                }),
            ).await,
            "user-1",
        ).unwrap();
    let mut report = json!({
        "status":"succeeded",
        "reason":"Only a text draft exists; Plugin persistence unavailable",
        "final_response":"Draft plan; no verified Plugin deliverable.",
        "acceptance_checks":[{"criterion_index":0,"status":"not_verified","evidence":"No persisted plan could be verified in Solution Studio"}]
    });
    let outcome = executor
        .execute_tool(&invocation(TASK_OUTCOME_REPORT_TOOL, report.clone()))
        .await
        .expect("execution completion and acceptance findings are separate");
    let LocalAgentToolOutcome::Succeeded { output } = outcome else {
        panic!("expected accepted report with incomplete acceptance")
    };
    assert_eq!(output["status"], "succeeded");
    assert_eq!(output["acceptance_checks"][0]["status"], "not_verified");
    report["status"] = json!("blocked");
    let outcome = executor
        .execute_tool(&invocation(TASK_OUTCOME_REPORT_TOOL, report))
        .await
        .unwrap();
    let LocalAgentToolOutcome::Succeeded { output } = outcome else {
        panic!("expected accepted blocked report")
    };
    assert_eq!(output["status"], "blocked");
}

#[tokio::test]
async fn blocked_result_and_criterion_are_preserved_for_the_host_gate() {
    let executor = LocalTaskProcessToolExecutor::new(
        runtime_with_input(
            "task_execution",
            "task",
            json!({
                "acceptance_report_version":1,
                "acceptance_criteria":["Inspect the host"]
            }),
        )
        .await,
        "user-1",
    )
    .unwrap();
    let LocalAgentToolOutcome::Succeeded { output } = executor
            .execute_tool(&invocation(
                TASK_OUTCOME_REPORT_TOOL,
                json!({
                    "result_status":"blocked",
                    "reason":"The required host connection is unavailable",
                    "final_response":"No inspection could be performed because the required connection is unavailable.",
                    "acceptance_checks":[
                        {"criterion_index":0,"status":"blocked","evidence":"No authorized connection was available; the user must provide one before host evidence can be collected"}
                    ]
                }),
            ))
            .await
            .expect("the internal result may block downstream work")
        else {
            panic!("expected accepted blocked report")
        };
    assert_eq!(output["result_status"], "blocked");
    assert_eq!(
        output["status"], "blocked",
        "legacy alias must preserve the blocked result"
    );
}

#[tokio::test]
async fn planning_task_can_report_a_concrete_external_user_action() {
    let executor = LocalTaskProcessToolExecutor::new(
        runtime_with_input(
            "task_execution",
            "task",
            json!({
                "task_kind":"planning",
                "acceptance_report_version":1,
                "acceptance_criteria":["Publish the plan"],
                "requirement_plan":{"snapshot":{"plan_id":"plan-1","revision":1}},
                "tool_options":{
                    "enabled_builtin_kinds":[
                        "RequirementSurveyRead",
                        "RequirementSurveyWrite"
                    ]
                }
            }),
        )
        .await,
        "user-1",
    )
    .unwrap();
    let LocalAgentToolOutcome::Succeeded { output } = executor
        .execute_tool(&invocation(
            TASK_OUTCOME_REPORT_TOOL,
            json!({
                "result_status":"blocked",
                "reason":"The vendor contract is only available to the requester",
                "final_response":"Please attach the vendor contract.",
                "acceptance_checks":[{
                    "criterion_index":0,
                    "status":"blocked",
                    "evidence":"The contract is absent from the project and task attachments"
                }],
                "blocker":{
                    "classification":"user_action_required",
                    "evidence":"The requested proposal requires pricing terms in the missing contract",
                    "user_question":"Please attach the vendor contract."
                }
            }),
        ))
        .await
        .unwrap()
    else {
        panic!("expected the concrete external blocker to be accepted")
    };
    assert_eq!(output["blocker"]["classification"], "user_action_required");
    assert_eq!(output["result_status"], "blocked");
}

#[tokio::test]
async fn missing_user_input_is_replanned_without_overriding_side_effect_review() {
    let executor = LocalTaskProcessToolExecutor::new(
        runtime_with_run("task_execution", "task").await,
        "user-1",
    )
    .unwrap();
    for (classification, question, expected) in [
        ("user_action_required", None, "replan_required"),
        ("user_action_required", Some("  "), "replan_required"),
        (
            "unknown_side_effects_needs_review",
            None,
            "unknown_side_effects_needs_review",
        ),
    ] {
        let LocalAgentToolOutcome::Succeeded { output } = executor
            .execute_tool(&invocation(
                TASK_OUTCOME_REPORT_TOOL,
                json!({
                    "result_status":"blocked", "reason":"tool unavailable",
                    "blocker":{"classification":classification, "evidence":"no response",
                               "next_method":"inspect state", "user_question":question}
                }),
            ))
            .await
            .unwrap()
        else {
            panic!("expected the report to be recorded")
        };
        assert_eq!(output["blocker"]["classification"], expected);
        assert_eq!(output["blocker"]["next_method"], "inspect state");
        assert_eq!(output["blocker"]["evidence"], "no response");
    }
}

#[tokio::test]
async fn delegated_question_needs_a_user_only_action_and_evidence() {
    let runtime = runtime_with_input(
        "task_execution", "task",
        json!({"agent_direct_room_id":"chat","acceptance_report_version":1,"prompt":"Verify candidate"}),
    ).await;
    let executor = LocalTaskProcessToolExecutor::new(runtime, "user-1").unwrap();
    for (classification, kind, evidence, question, expected) in [
        (
            "user_action_required",
            None,
            "Build system offline",
            "Supply builds and regression reports?",
            "replan_required",
        ),
        (
            "user_action_required",
            Some("decision"),
            "  ",
            "Select target?",
            "replan_required",
        ),
        (
            "user_action_required",
            Some("authorization"),
            "No approval",
            " ",
            "replan_required",
        ),
        (
            "user_action_required",
            Some("authorization"),
            "Deployment requires approval",
            "Approve deployment?",
            "user_action_required",
        ),
        (
            "unknown_side_effects_needs_review",
            None,
            "Write timed out",
            "Run again?",
            "unknown_side_effects_needs_review",
        ),
    ] {
        let LocalAgentToolOutcome::Succeeded { output } = executor
            .execute_tool(&invocation(
                TASK_OUTCOME_REPORT_TOOL,
                json!({
                    "result_status":"blocked", "reason":"Verification pending",
                    "final_response":format!("Delivery pending. {question}"),
                    "blocker":{"classification":classification,"evidence":evidence,"user_action_kind":kind,
                               "user_question":question,"next_method":"inspect status"}
                }),
            ))
            .await
            .unwrap()
        else {
            panic!("missing report for {classification}, {kind:?}")
        };
        let blocker = &output["blocker"];
        assert_eq!(blocker["classification"], expected);
        assert_eq!(blocker["evidence"], evidence);
        if expected == "user_action_required" {
            assert_eq!(blocker["user_question"], question);
            assert_eq!(blocker["user_action_kind"], "authorization");
        } else {
            assert!(blocker["user_question"].is_null());
            assert!(blocker["user_action_kind"].is_null());
        }
        if expected == "replan_required" {
            assert!(blocker["next_method"].is_null());
            assert_eq!(output["final_response"], "Verification pending");
        }
    }
}

#[tokio::test]
async fn delegated_outcome_requires_evidence_and_preserves_an_explicit_blocker() {
    let runtime = runtime_with_input(
        "task_execution", "task",
        json!({"agent_direct_room_id":"chat","acceptance_report_version":1,"prompt":"Stop the requested service"}),
    ).await;
    let executor = LocalTaskProcessToolExecutor::new(runtime, "user-1").unwrap();
    for args in [
        json!({"result_status":"succeeded","final_response":"done"}),
        json!({"result_status":"succeeded","reason":"checked","final_response":" "}),
        json!({"result_status":"succeeded","reason":"checked","final_response":"done",
               "blocker":{"classification":"replan_required","evidence":"Still running"}}),
    ] {
        let result = executor
            .execute_tool(&invocation(TASK_OUTCOME_REPORT_TOOL, args))
            .await
            .unwrap();
        assert!(matches!(result, LocalAgentToolOutcome::Failed { .. }));
    }
    for (status, evidence) in [
        ("blocked", "Process still running"),
        ("succeeded", "Group exited and port closed"),
    ] {
        let result = executor
            .execute_tool(&invocation(
                TASK_OUTCOME_REPORT_TOOL,
                json!({
                    "result_status":status,"reason":evidence,"final_response":evidence
                }),
            ))
            .await
            .unwrap();
        let LocalAgentToolOutcome::Succeeded { output } = result else {
            panic!("expected report")
        };
        assert_eq!(output["result_status"], status);
    }
}
