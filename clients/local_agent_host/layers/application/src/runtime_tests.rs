// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use chatos_client_storage::PostgresClientStorage;
use chatos_local_agent_ports::{IdempotentCommand, LocalAgentRunStore};
use chatos_local_agent_protocol::{
    ClaimNextRunCommand, ClaimNextToolCommand, CommitStepCommand, CommitToolCommand,
    CreateRunCommand, CreateTaskGraphCommand, GetTaskGraphCommand, LocalAgentToolCall,
    LocalTaskSpec, LocalTaskStatus, LOCAL_AGENT_PROTOCOL_VERSION,
};
use serde_json::Value;

fn envelope(command_id: &str, command: HostCommand) -> HostRequestEnvelope {
    HostRequestEnvelope {
        protocol_version: LOCAL_AGENT_PROTOCOL_VERSION,
        command_id: command_id.to_string(),
        command,
    }
}

fn create_command() -> HostCommand {
    HostCommand::CreateRun(CreateRunCommand {
        run_id: "run-1".to_string(),
        owner_user_id: "user-1".to_string(),
        owner_entity_type: "conversation".to_string(),
        owner_entity_id: "conversation-1".to_string(),
        profile_key: "main_chat".to_string(),
        model_config_ref: "model-1".to_string(),
        model_config_revision: "revision-1".to_string(),
        capability_policy_revision: "policy-1".to_string(),
        input: json!({"message": "hello"}),
        max_iterations: 4,
    })
}

#[tokio::test]
async fn runtime_replays_pre_upgrade_json_fingerprint_without_repeating_the_write() {
    let storage = Arc::new(
        PostgresClientStorage::connect_isolated()
            .await
            .expect("storage"),
    );
    let command = create_command();
    let legacy_fingerprint = serde_json::to_string(&command).expect("legacy fingerprint");
    let HostCommand::CreateRun(create) = command.clone() else {
        unreachable!()
    };
    let original = storage
        .create_run(
            &IdempotentCommand {
                command_id: "legacy-create".into(),
                request_fingerprint: legacy_fingerprint,
                persist_receipt: true,
            },
            &create_run_record(create, 10_000),
            "legacy-event",
        )
        .await
        .expect("pre-upgrade write");
    let runtime = LocalAgentRuntime::with_clock(storage, Arc::new(|| Ok(20_000)));
    let replay = runtime
        .try_handle(envelope("legacy-create", command.clone()))
        .await
        .expect("upgraded runtime replay");
    assert_eq!(replay, HostResult::Run { run: original });

    let HostCommand::CreateRun(mut changed) = command else {
        unreachable!()
    };
    changed.input = json!({"message": "different content"});
    let error = runtime
        .try_handle(envelope("legacy-create", HostCommand::CreateRun(changed)))
        .await
        .expect_err("changed command must be rejected");
    assert!(matches!(
        error,
        LocalAgentRuntimeError::Storage(ClientStorageError::CommandMismatch(_))
    ));
}

#[tokio::test]
async fn runtime_drives_one_durable_step_and_replays_command() {
    let storage = Arc::new(
        PostgresClientStorage::connect_isolated()
            .await
            .expect("storage"),
    );
    let runtime = LocalAgentRuntime::with_clock(storage, Arc::new(|| Ok(10_000)));
    runtime.initialize("user-1").await.expect("initialize");

    let created = runtime.handle(envelope("create-1", create_command())).await;
    assert!(created.ok);
    let replay = runtime.handle(envelope("create-1", create_command())).await;
    assert_eq!(created, replay);

    let claimed = runtime
        .handle(envelope(
            "claim-1",
            HostCommand::ClaimNextRun(ClaimNextRunCommand {
                owner_user_id: "user-1".to_string(),
                worker_id: "worker-1".to_string(),
                lease_duration_ms: 10_000,
            }),
        ))
        .await;
    let claim = match claimed.result.expect("claim result") {
        HostResult::Claim { claim: Some(claim) } => claim,
        result => panic!("unexpected result: {result:?}"),
    };
    let completed = runtime
        .handle(envelope(
            "commit-1",
            HostCommand::CommitStep(CommitStepCommand {
                owner_user_id: "user-1".to_string(),
                run_id: claim.run.run_id.clone(),
                claim_token: claim.claim_token.clone(),
                expected_version: claim.run.version,
                outcome: LocalAgentStepOutcome::Succeed {
                    output: json!({"answer": 42}),
                },
            }),
        ))
        .await;
    let completed_replay = runtime
        .handle(envelope(
            "commit-1",
            HostCommand::CommitStep(CommitStepCommand {
                owner_user_id: "user-1".to_string(),
                run_id: claim.run.run_id.clone(),
                claim_token: claim.claim_token,
                expected_version: claim.run.version,
                outcome: LocalAgentStepOutcome::Succeed {
                    output: json!({"answer": 42}),
                },
            }),
        ))
        .await;
    assert_eq!(completed, completed_replay);
    let run = match completed.result.expect("commit result") {
        HostResult::Run { run } => run,
        result => panic!("unexpected result: {result:?}"),
    };
    assert_eq!(run.status, LocalAgentRunStatus::Succeeded);
    assert_eq!(run.terminal_outcome, Some(json!({"answer": 42})));
    assert_eq!(run.version, 3);
}

#[tokio::test]
async fn iteration_limit_is_a_resource_failure() {
    let storage = Arc::new(
        PostgresClientStorage::connect_isolated()
            .await
            .expect("storage"),
    );
    let runtime = LocalAgentRuntime::with_clock(storage, Arc::new(|| Ok(10_000)));
    runtime.initialize("user-1").await.expect("initialize");
    let mut command = match create_command() {
        HostCommand::CreateRun(command) => command,
        _ => unreachable!(),
    };
    command.max_iterations = 1;
    runtime
        .handle(envelope("create-1", HostCommand::CreateRun(command)))
        .await;
    let claimed = runtime
        .handle(envelope(
            "claim-1",
            HostCommand::ClaimNextRun(ClaimNextRunCommand {
                owner_user_id: "user-1".to_string(),
                worker_id: "worker-1".to_string(),
                lease_duration_ms: 10_000,
            }),
        ))
        .await;
    let claim = match claimed.result.expect("claim result") {
        HostResult::Claim { claim: Some(claim) } => claim,
        result => panic!("unexpected result: {result:?}"),
    };
    let continued = runtime
        .handle(envelope(
            "commit-1",
            HostCommand::CommitStep(CommitStepCommand {
                owner_user_id: "user-1".to_string(),
                run_id: claim.run.run_id.clone(),
                claim_token: claim.claim_token,
                expected_version: claim.run.version,
                outcome: LocalAgentStepOutcome::Continue {
                    checkpoint: Value::Null,
                },
            }),
        ))
        .await;
    let run = match continued.result.expect("commit result") {
        HostResult::Run { run } => run,
        result => panic!("unexpected result: {result:?}"),
    };
    assert_eq!(run.status, LocalAgentRunStatus::Failed);
    assert_eq!(
        run.terminal_outcome.unwrap()["reason_code"],
        "iteration_exhausted"
    );
}

#[tokio::test]
async fn task_execution_finishes_without_reporting_an_outcome() {
    let storage = Arc::new(
        PostgresClientStorage::connect_isolated()
            .await
            .expect("storage"),
    );
    let runtime = LocalAgentRuntime::with_clock(storage, Arc::new(|| Ok(10_000)));
    runtime.initialize("user-1").await.expect("initialize");
    runtime.try_handle(envelope("create-task-run", HostCommand::CreateTaskGraph(CreateTaskGraphCommand {
        graph_id: "plain-task-graph".into(), owner_user_id: "user-1".into(),
        source_entity_type: "test".into(), source_entity_id: "test".into(),
        tasks: vec![LocalTaskSpec { task_id: "plain-task".into(), title: "Plain task".into(),
            profile_key: "task_execution".into(), model_config_ref: "model-1".into(),
            model_config_revision: "revision-1".into(), capability_policy_revision: "policy-1".into(),
            input: json!({"prompt":"do the work","acceptance_report_version":1,"acceptance_criteria":["A"]}),
            max_iterations: 1 }],
        dependencies: vec![],
    }))).await.unwrap();
    runtime
        .start_next_task_run("user-1")
        .await
        .unwrap()
        .unwrap();
    let claimed = runtime
        .handle(envelope(
            "claim-task-run",
            HostCommand::ClaimNextRun(ClaimNextRunCommand {
                owner_user_id: "user-1".to_string(),
                worker_id: "worker-1".to_string(),
                lease_duration_ms: 10_000,
            }),
        ))
        .await;
    let claim = match claimed.result.expect("claim result") {
        HostResult::Claim { claim: Some(claim) } => claim,
        result => panic!("unexpected result: {result:?}"),
    };

    let rejected = runtime
        .handle(envelope(
            "commit-task-run",
            HostCommand::CommitStep(CommitStepCommand {
                owner_user_id: "user-1".to_string(),
                run_id: claim.run.run_id,
                claim_token: claim.claim_token,
                expected_version: claim.run.version,
                outcome: LocalAgentStepOutcome::Succeed {
                    output: json!({"content": "done"}),
                },
            }),
        ))
        .await;

    assert!(rejected.ok, "{:?}", rejected.error);
}

#[tokio::test]
async fn task_report_finishes_without_a_relay_model_step() {
    for (result_status, reply, reason) in [
        (
            "succeeded",
            Some("Expected timeout. Follow-up query succeeded."),
            Some("Review result"),
        ),
        (
            "failed",
            Some("The reviewed artifact has defects."),
            Some("Review result"),
        ),
        (
            "blocked",
            Some("Waiting for access."),
            Some("Review result"),
        ),
        ("succeeded", None, None),
        ("failed", None, Some("Build failed.")),
        ("blocked", None, Some("Authorization required.")),
    ] {
        let storage = Arc::new(PostgresClientStorage::connect_isolated().await.unwrap());
        let runtime = LocalAgentRuntime::with_clock(storage, Arc::new(|| Ok(10_000)));
        runtime.initialize("user-1").await.unwrap();
        runtime.try_handle(envelope("create", HostCommand::CreateTaskGraph(CreateTaskGraphCommand {
            graph_id:"graph-1".into(),owner_user_id:"user-1".into(),source_entity_type:"test".into(),source_entity_id:"test-1".into(),
            tasks:vec![LocalTaskSpec { task_id:"task-1".into(),title:"Review".into(),profile_key:"task_execution".into(),model_config_ref:"model-1".into(),model_config_revision:"revision-1".into(),capability_policy_revision:"policy-1".into(),input:json!({"prompt":"Review","acceptance_report_version":1,"acceptance_criteria":["Review completed","Evidence recorded"],"final_response_max_chars":80}),max_iterations:2 }],dependencies:vec![]
        }))).await.unwrap();
        runtime
            .start_next_task_run("user-1")
            .await
            .unwrap()
            .unwrap();
        let HostResult::Claim { claim: Some(claim) } = runtime
            .try_handle(envelope(
                "claim",
                HostCommand::ClaimNextRun(ClaimNextRunCommand {
                    owner_user_id: "user-1".into(),
                    worker_id: "worker".into(),
                    lease_duration_ms: 10000,
                }),
            ))
            .await
            .unwrap()
        else {
            panic!("claim")
        };
        runtime
            .try_handle(envelope(
                "wait",
                HostCommand::CommitStep(CommitStepCommand {
                    owner_user_id: "user-1".into(),
                    run_id: claim.run.run_id.clone(),
                    claim_token: claim.claim_token,
                    expected_version: claim.run.version,
                    outcome: LocalAgentStepOutcome::WaitForTool {
                        batch_id: "batch".into(),
                        tool_calls: vec![LocalAgentToolCall {
                            call_id: "call".into(),
                            tool_name: "task_run_process_report_outcome".into(),
                            arguments: json!({"result_status":result_status,"reason":"Review result"}),
                            side_effecting: false,
                            requires_approval: false,
                        }],
                        checkpoint: json!({}),
                    },
                }),
            ))
            .await
            .unwrap();
        let evidence_query = || {
            HostCommand::GetTaskRunEvidence(chatos_local_agent_protocol::GetRunCommand {
                owner_user_id: "user-1".into(),
                run_id: claim.run.run_id.clone(),
            })
        };
        let HostResult::TaskRunEvidence { evidence } = runtime
            .try_handle(envelope("evidence-pending", evidence_query()))
            .await
            .unwrap()
        else {
            panic!("pending evidence")
        };
        assert_eq!(evidence.acceptance.passed, 0);
        assert_eq!(evidence.acceptance.applicable, 2);
        assert_eq!(
            evidence.capability_usage.unwrap()["tools"][0]["status"],
            "running"
        );
        let HostResult::ToolClaim { claim: Some(tool) } = runtime
            .try_handle(envelope(
                "tool",
                HostCommand::ClaimNextTool(ClaimNextToolCommand {
                    owner_user_id: "user-1".into(),
                    worker_id: "tools".into(),
                    lease_duration_ms: 10000,
                    include_tool_names: None,
                    exclude_tool_names: vec![],
                    execution_route: None,
                }),
            ))
            .await
            .unwrap()
        else {
            panic!("tool claim")
        };
        let first_check_status = match result_status {
            "succeeded" => "passed",
            "blocked" => "blocked",
            _ => "not_verified",
        };
        let mut report =
            json!({"reported":true,"result_status":result_status,"status":result_status});
        if let Some(reply) = reply {
            report["final_response"] = json!(reply);
            report["acceptance_checks"] = json!([
                {"criterion_index":0,"status":first_check_status,"evidence":"Checked the requested item"},
                {"criterion_index":1,"status":"not_verified","evidence":"One check remains unverified"}
            ]);
        }
        if let Some(reason) = reason {
            report["reason"] = json!(reason);
        }
        runtime
            .try_handle(envelope(
                "report",
                HostCommand::CommitTool(CommitToolCommand {
                    owner_user_id: "user-1".into(),
                    invocation_id: tool.invocation.invocation_id,
                    claim_token: tool.claim_token,
                    expected_version: tool.invocation.version,
                    outcome: LocalAgentToolOutcome::Succeeded {
                        output: report.clone(),
                    },
                }),
            ))
            .await
            .unwrap();
        let run = runtime
            .get_run_for_host_worker(&claim.run.run_id)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(run.status, LocalAgentRunStatus::Succeeded);
        assert_eq!(run.iteration, 1);
        let outcome = run.terminal_outcome.unwrap();
        assert_eq!(outcome["task_acceptance"], report);
        assert_eq!(outcome["content"], json!(reply.or(reason)));
        let HostResult::TaskRunEvidence { evidence } = runtime
            .try_handle(envelope("evidence-complete", evidence_query()))
            .await
            .unwrap()
        else {
            panic!("final evidence")
        };
        if reply.is_some() {
            assert_eq!(evidence.acceptance.checks[0].status, first_check_status);
            assert_eq!(evidence.acceptance.checks[1].status, "not_verified");
        } else {
            assert!(evidence
                .acceptance
                .checks
                .iter()
                .all(|c| c.status == "pending"));
        }
        assert_eq!(evidence.acceptance.applicable, 2);
        let usage = evidence.capability_usage.unwrap();
        assert_eq!(usage["tools"][0]["status"], "succeeded");
        assert_eq!(usage["tools"][0]["call_count"], 1);
        assert!(!usage.to_string().contains("Review result"));
        let HostResult::TaskGraph { graph } = runtime
            .try_handle(envelope(
                "graph",
                HostCommand::GetTaskGraph(GetTaskGraphCommand {
                    owner_user_id: "user-1".into(),
                    graph_id: "graph-1".into(),
                }),
            ))
            .await
            .unwrap()
        else {
            panic!("graph")
        };
        assert_eq!(
            graph.tasks[0].status,
            match result_status {
                "succeeded" => LocalTaskStatus::Succeeded,
                "blocked" => LocalTaskStatus::Blocked,
                _ => LocalTaskStatus::Failed,
            }
        );
    }
}
