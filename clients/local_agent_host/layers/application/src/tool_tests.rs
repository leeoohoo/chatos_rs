// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use chatos_client_storage::PostgresClientStorage;
use chatos_local_agent_protocol::{
    CancelRunCommand, ClaimNextRunCommand, ClaimNextToolCommand, CommitStepCommand,
    CommitToolCommand, CreateRunCommand, GetRunCommand, HostCommand, HostRequestEnvelope,
    HostResult, LocalAgentRunClaim, LocalAgentToolCall, LocalAgentToolClaim,
    LocalAgentToolExecutionRoute, LocalAgentToolOutcome, RenewToolClaimCommand, ResumeRunCommand,
    LOCAL_AGENT_PROTOCOL_VERSION,
};
use serde_json::json;
use std::sync::atomic::AtomicI64;

fn envelope(command_id: &str, command: HostCommand) -> HostRequestEnvelope {
    HostRequestEnvelope {
        protocol_version: LOCAL_AGENT_PROTOCOL_VERSION,
        command_id: command_id.to_string(),
        command,
    }
}

async fn prepare_claimed_tool(
    side_effecting: bool,
) -> (LocalAgentRuntime, Arc<AtomicI64>, LocalAgentToolClaim) {
    let storage = Arc::new(
        PostgresClientStorage::connect_isolated()
            .await
            .expect("storage"),
    );
    let clock = Arc::new(AtomicI64::new(10_000));
    let runtime_clock = Arc::clone(&clock);
    let runtime = LocalAgentRuntime::with_clock(
        storage,
        Arc::new(move || Ok(runtime_clock.load(Ordering::Acquire))),
    );
    runtime.initialize("user-1").await.expect("initialize");
    runtime
        .handle(envelope(
            "create",
            HostCommand::CreateRun(CreateRunCommand {
                run_id: "run-tool-recovery".to_string(),
                owner_user_id: "user-1".to_string(),
                owner_entity_type: "conversation".to_string(),
                owner_entity_id: "conversation-1".to_string(),
                profile_key: "main_chat".to_string(),
                model_config_ref: "model-1".to_string(),
                model_config_revision: "revision-1".to_string(),
                capability_policy_revision: "policy-1".to_string(),
                input: json!({"message": "hello"}),
                max_iterations: 4,
            }),
        ))
        .await;
    let run_claim = runtime
        .handle(envelope(
            "claim-run",
            HostCommand::ClaimNextRun(ClaimNextRunCommand {
                owner_user_id: "user-1".to_string(),
                worker_id: "model-worker".to_string(),
                lease_duration_ms: 10_000,
            }),
        ))
        .await;
    let run_claim: LocalAgentRunClaim = match run_claim.result.expect("run claim") {
        HostResult::Claim { claim: Some(claim) } => claim,
        result => panic!("unexpected result: {result:?}"),
    };
    runtime
        .handle(envelope(
            "commit-run",
            HostCommand::CommitStep(CommitStepCommand {
                owner_user_id: "user-1".to_string(),
                run_id: run_claim.run.run_id,
                claim_token: run_claim.claim_token,
                expected_version: run_claim.run.version,
                outcome: LocalAgentStepOutcome::WaitForTool {
                    batch_id: "batch-1".to_string(),
                    tool_calls: vec![LocalAgentToolCall {
                        call_id: "call-1".to_string(),
                        tool_name: if side_effecting {
                            "write_file".to_string()
                        } else {
                            "read_file".to_string()
                        },
                        arguments: json!({"path": "README.md"}),
                        side_effecting,
                        requires_approval: false,
                    }],
                    checkpoint: json!({"response_id": "response-1"}),
                },
            }),
        ))
        .await;
    let tool_claim = runtime
        .handle(envelope(
            "claim-tool",
            HostCommand::ClaimNextTool(ClaimNextToolCommand {
                owner_user_id: "user-1".to_string(),
                worker_id: "tool-worker".to_string(),
                lease_duration_ms: 1_000,
                include_tool_names: None,
                exclude_tool_names: Vec::new(),
                execution_route: None,
            }),
        ))
        .await;
    let tool_claim = match tool_claim.result.expect("tool claim") {
        HostResult::ToolClaim { claim: Some(claim) } => claim,
        result => panic!("unexpected result: {result:?}"),
    };
    (runtime, clock, tool_claim)
}

#[tokio::test]
async fn expired_side_effecting_tool_requires_review() {
    let (runtime, clock, _) = prepare_claimed_tool(true).await;
    clock.store(11_001, Ordering::Release);
    assert_eq!(runtime.initialize("user-1").await.expect("recover"), 1);
    let response = runtime
        .handle(envelope(
            "get-run",
            HostCommand::GetRun(GetRunCommand {
                owner_user_id: "user-1".to_string(),
                run_id: "run-tool-recovery".to_string(),
            }),
        ))
        .await;
    let run = match response.result.expect("run") {
        HostResult::Run { run } => run,
        result => panic!("unexpected result: {result:?}"),
    };
    assert_eq!(run.status, LocalAgentRunStatus::NeedsReview);
    assert_eq!(
        run.continuation_input
            .as_ref()
            .and_then(|value| value.get("type"))
            .and_then(|value| value.as_str()),
        Some("tool_results")
    );
    assert_eq!(
        run.continuation_input.as_ref().expect("continuation")["invocations"][0]["status"],
        "needs_review"
    );
}

#[tokio::test]
async fn returned_timeout_advances_same_run_without_requeuing_the_invocation() {
    let (runtime, _, claim) = prepare_claimed_tool(true).await;
    let detail = json!({"exit_code":137,"timed_out":true,"automatic_retry_safe":false,
        "remote_completion":"unknown","stdout":"partial output"});
    let response = runtime
        .handle(envelope(
            "timeout",
            HostCommand::CommitTool(CommitToolCommand {
                owner_user_id: "user-1".into(),
                invocation_id: claim.invocation.invocation_id,
                claim_token: claim.claim_token,
                expected_version: claim.invocation.version,
                outcome: LocalAgentToolOutcome::Failed {
                    error: "remote_timeout".into(),
                    detail: detail.clone(),
                },
            }),
        ))
        .await;
    let HostResult::ToolCommit { result } = response.result.unwrap() else {
        panic!("commit")
    };
    assert_eq!(result.run.status, LocalAgentRunStatus::ContinuationReady);
    assert!(result.run.terminal_outcome.is_none());
    let next = runtime
        .handle(envelope(
            "next-model",
            HostCommand::ClaimNextRun(ClaimNextRunCommand {
                owner_user_id: "user-1".into(),
                worker_id: "model-2".into(),
                lease_duration_ms: 10_000,
            }),
        ))
        .await;
    let HostResult::Claim { claim: Some(next) } = next.result.unwrap() else {
        panic!("model continuation")
    };
    assert_eq!(next.run.run_id, result.run.run_id);
    let input = next.run.continuation_input.unwrap();
    assert_eq!(input["invocations"][0]["status"], "failed");
    assert_eq!(input["invocations"][0]["result"], detail);
    let tool = runtime
        .handle(envelope(
            "no-replay",
            HostCommand::ClaimNextTool(ClaimNextToolCommand {
                owner_user_id: "user-1".into(),
                worker_id: "tool-2".into(),
                lease_duration_ms: 1_000,
                include_tool_names: None,
                exclude_tool_names: vec![],
                execution_route: None,
            }),
        ))
        .await;
    assert!(matches!(
        tool.result.unwrap(),
        HostResult::ToolClaim { claim: None }
    ));
}

#[tokio::test]
async fn tool_needing_review_retains_a_model_continuation_result() {
    let (runtime, _, claim) = prepare_claimed_tool(true).await;
    let response = runtime
        .handle(envelope(
            "commit-tool-needs-review",
            HostCommand::CommitTool(CommitToolCommand {
                owner_user_id: "user-1".to_string(),
                invocation_id: claim.invocation.invocation_id,
                claim_token: claim.claim_token,
                expected_version: claim.invocation.version,
                outcome: LocalAgentToolOutcome::NeedsReview {
                    reason: "execution result is uncertain".to_string(),
                    detail: json!({"phase": "native_platform_execution","error_code":"result_unknown","stderr":"private log"}),
                },
            }),
        ))
        .await;
    let result = match response.result.expect("tool commit") {
        HostResult::ToolCommit { result } => result,
        result => panic!("unexpected result: {result:?}"),
    };
    assert_eq!(result.run.status, LocalAgentRunStatus::NeedsReview);
    let terminal = result.run.terminal_outcome.unwrap();
    assert_eq!(terminal["detail"]["error_code"], "result_unknown");
    assert!(!terminal.to_string().contains("private log"));
    let continuation = result
        .run
        .continuation_input
        .expect("tool result continuation");
    assert_eq!(continuation["type"], "tool_results");
    assert_eq!(continuation["invocations"][0]["call_id"], "call-1");
    assert_eq!(continuation["invocations"][0]["status"], "needs_review");
    assert_eq!(
        continuation["invocations"][0]["error"],
        "execution result is uncertain"
    );
}

#[tokio::test]
async fn expired_read_only_tool_is_requeued() {
    let (runtime, clock, first_claim) = prepare_claimed_tool(false).await;
    clock.store(11_001, Ordering::Release);
    assert_eq!(runtime.initialize("user-1").await.expect("recover"), 1);
    let response = runtime
        .handle(envelope(
            "claim-tool-again",
            HostCommand::ClaimNextTool(ClaimNextToolCommand {
                owner_user_id: "user-1".to_string(),
                worker_id: "tool-worker-2".to_string(),
                lease_duration_ms: 1_000,
                include_tool_names: None,
                exclude_tool_names: Vec::new(),
                execution_route: None,
            }),
        ))
        .await;
    let second_claim = match response.result.expect("tool claim") {
        HostResult::ToolClaim { claim: Some(claim) } => claim,
        result => panic!("unexpected result: {result:?}"),
    };
    assert_eq!(
        second_claim.invocation.invocation_id,
        first_claim.invocation.invocation_id
    );
    assert!(second_claim.invocation.version > first_claim.invocation.version);
}

#[tokio::test]
async fn tool_claim_can_be_renewed_through_the_ipc_command() {
    let (runtime, clock, claim) = prepare_claimed_tool(false).await;
    clock.store(10_500, Ordering::Release);

    let response = runtime
        .try_handle(envelope(
            "renew-tool",
            HostCommand::RenewToolClaim(RenewToolClaimCommand {
                owner_user_id: "user-1".to_string(),
                invocation_id: claim.invocation.invocation_id.clone(),
                claim_token: claim.claim_token.clone(),
                expected_version: claim.invocation.version,
                lease_duration_ms: 1_000,
            }),
        ))
        .await
        .expect("renew tool claim");
    assert!(matches!(
        response,
        HostResult::ToolClaimRenewed { renewed: true }
    ));

    clock.store(11_001, Ordering::Release);
    assert_eq!(runtime.initialize("user-1").await.expect("recover"), 0);
    clock.store(11_501, Ordering::Release);
    assert_eq!(runtime.initialize("user-1").await.expect("recover"), 1);
}

#[tokio::test]
async fn cancelling_run_invalidates_outstanding_tool_claim() {
    let (runtime, _, tool_claim) = prepare_claimed_tool(false).await;
    let cancelled = runtime
        .handle(envelope(
            "cancel-run-with-tool",
            HostCommand::CancelRun(CancelRunCommand {
                owner_user_id: "user-1".to_string(),
                run_id: "run-tool-recovery".to_string(),
                expected_version: None,
                reason: "task was restarted".to_string(),
            }),
        ))
        .await;
    let run = match cancelled.result.expect("cancelled Run") {
        HostResult::Run { run } => run,
        result => panic!("unexpected result: {result:?}"),
    };
    assert_eq!(run.status, LocalAgentRunStatus::Cancelled);

    let late_commit = runtime
        .handle(envelope(
            "late-tool-commit",
            HostCommand::CommitTool(CommitToolCommand {
                owner_user_id: "user-1".to_string(),
                invocation_id: tool_claim.invocation.invocation_id,
                claim_token: tool_claim.claim_token,
                expected_version: tool_claim.invocation.version,
                outcome: LocalAgentToolOutcome::Succeeded {
                    output: json!({"content": "late"}),
                },
            }),
        ))
        .await;
    assert!(!late_commit.ok);
    assert_eq!(late_commit.error.expect("conflict").code, "conflict");
}

#[tokio::test]
async fn tool_claim_filters_partition_reserved_and_platform_tools() {
    let storage = Arc::new(
        PostgresClientStorage::connect_isolated()
            .await
            .expect("storage"),
    );
    let runtime = LocalAgentRuntime::with_clock(storage, Arc::new(|| Ok(10_000)));
    runtime.initialize("user-1").await.expect("initialize");
    runtime
        .handle(envelope(
            "create-filtered-run",
            HostCommand::CreateRun(CreateRunCommand {
                run_id: "run-filtered-tools".to_string(),
                owner_user_id: "user-1".to_string(),
                owner_entity_type: "conversation".to_string(),
                owner_entity_id: "conversation-1".to_string(),
                profile_key: "main_chat".to_string(),
                model_config_ref: "model-1".to_string(),
                model_config_revision: "revision-1".to_string(),
                capability_policy_revision: "policy-1".to_string(),
                input: json!({"message": "hello"}),
                max_iterations: 4,
            }),
        ))
        .await;
    let claim = runtime
        .handle(envelope(
            "claim-filtered-run",
            HostCommand::ClaimNextRun(ClaimNextRunCommand {
                owner_user_id: "user-1".to_string(),
                worker_id: "model-worker".to_string(),
                lease_duration_ms: 10_000,
            }),
        ))
        .await;
    let claim = match claim.result.expect("run claim") {
        HostResult::Claim { claim: Some(claim) } => claim,
        result => panic!("unexpected result: {result:?}"),
    };
    runtime
        .handle(envelope(
            "commit-filtered-run",
            HostCommand::CommitStep(CommitStepCommand {
                owner_user_id: "user-1".to_string(),
                run_id: claim.run.run_id,
                claim_token: claim.claim_token,
                expected_version: claim.run.version,
                outcome: LocalAgentStepOutcome::WaitForTool {
                    batch_id: "batch-filtered".to_string(),
                    tool_calls: vec![
                        LocalAgentToolCall {
                            call_id: "call-platform".to_string(),
                            tool_name: "read_file".to_string(),
                            arguments: json!({}),
                            side_effecting: false,
                            requires_approval: false,
                        },
                        LocalAgentToolCall {
                            call_id: "call-reserved".to_string(),
                            tool_name: "create_task".to_string(),
                            arguments: json!({}),
                            side_effecting: true,
                            requires_approval: false,
                        },
                    ],
                    checkpoint: json!({}),
                },
            }),
        ))
        .await;

    let reserved = runtime
        .handle(envelope(
            "claim-reserved-tool",
            HostCommand::ClaimNextTool(ClaimNextToolCommand {
                owner_user_id: "user-1".to_string(),
                worker_id: "rust-worker".to_string(),
                lease_duration_ms: 10_000,
                include_tool_names: Some(vec!["create_task".to_string()]),
                exclude_tool_names: Vec::new(),
                execution_route: Some(LocalAgentToolExecutionRoute::Shared),
            }),
        ))
        .await;
    let reserved = match reserved.result.expect("reserved claim") {
        HostResult::ToolClaim { claim: Some(claim) } => claim,
        result => panic!("unexpected result: {result:?}"),
    };
    assert_eq!(reserved.invocation.tool_name, "create_task");

    let platform = runtime
        .handle(envelope(
            "claim-platform-tool",
            HostCommand::ClaimNextTool(ClaimNextToolCommand {
                owner_user_id: "user-1".to_string(),
                worker_id: "native-worker".to_string(),
                lease_duration_ms: 10_000,
                include_tool_names: None,
                exclude_tool_names: Vec::new(),
                execution_route: Some(LocalAgentToolExecutionRoute::Platform),
            }),
        ))
        .await;
    let platform = match platform.result.expect("platform claim") {
        HostResult::ToolClaim { claim: Some(claim) } => claim,
        result => panic!("unexpected result: {result:?}"),
    };
    assert_eq!(platform.invocation.tool_name, "read_file");
    assert_eq!(
        reserved.invocation.execution_route,
        LocalAgentToolExecutionRoute::Shared
    );
    assert_eq!(
        platform.invocation.execution_route,
        LocalAgentToolExecutionRoute::Platform
    );
}

#[tokio::test]
async fn waiting_user_resume_preserves_checkpoint_and_supplies_input() {
    let storage = Arc::new(
        PostgresClientStorage::connect_isolated()
            .await
            .expect("storage"),
    );
    let runtime = LocalAgentRuntime::with_clock(storage, Arc::new(|| Ok(20_000)));
    runtime.initialize("user-1").await.expect("initialize");
    runtime
        .handle(envelope(
            "create-user-wait",
            HostCommand::CreateRun(CreateRunCommand {
                run_id: "run-user-wait".to_string(),
                owner_user_id: "user-1".to_string(),
                owner_entity_type: "conversation".to_string(),
                owner_entity_id: "conversation-1".to_string(),
                profile_key: "main_chat".to_string(),
                model_config_ref: "model-1".to_string(),
                model_config_revision: "revision-1".to_string(),
                capability_policy_revision: "policy-1".to_string(),
                input: json!({"message": "hello"}),
                max_iterations: 4,
            }),
        ))
        .await;
    let claimed = runtime
        .handle(envelope(
            "claim-user-wait",
            HostCommand::ClaimNextRun(ClaimNextRunCommand {
                owner_user_id: "user-1".to_string(),
                worker_id: "model-worker".to_string(),
                lease_duration_ms: 10_000,
            }),
        ))
        .await;
    let claim = match claimed.result.expect("claim") {
        HostResult::Claim { claim: Some(claim) } => claim,
        result => panic!("unexpected result: {result:?}"),
    };
    let waiting = runtime
        .handle(envelope(
            "wait-user",
            HostCommand::CommitStep(CommitStepCommand {
                owner_user_id: "user-1".to_string(),
                run_id: claim.run.run_id,
                claim_token: claim.claim_token,
                expected_version: claim.run.version,
                outcome: LocalAgentStepOutcome::WaitForUser {
                    prompt: json!({"question": "Continue?"}),
                    checkpoint: json!({"response_id": "response-user-wait"}),
                },
            }),
        ))
        .await;
    let waiting = match waiting.result.expect("waiting") {
        HostResult::Run { run } => run,
        result => panic!("unexpected result: {result:?}"),
    };
    assert_eq!(waiting.status, LocalAgentRunStatus::WaitingUser);

    let resumed = runtime
        .handle(envelope(
            "resume-user",
            HostCommand::ResumeRun(ResumeRunCommand {
                owner_user_id: "user-1".to_string(),
                run_id: waiting.run_id,
                expected_version: waiting.version,
                expected_status: LocalAgentRunStatus::WaitingUser,
                reason: "user replied".to_string(),
                input: json!({"answer": "yes"}),
            }),
        ))
        .await;
    let resumed = match resumed.result.expect("resumed") {
        HostResult::Run { run } => run,
        result => panic!("unexpected result: {result:?}"),
    };
    assert_eq!(resumed.status, LocalAgentRunStatus::ContinuationReady);
    assert_eq!(
        resumed.checkpoint,
        json!({"response_id": "response-user-wait"})
    );
    assert_eq!(
        resumed
            .continuation_input
            .as_ref()
            .and_then(|value| value.get("input")),
        Some(&json!({"answer": "yes"}))
    );
}
