// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use crate::{application::work_activity::HostWorkActivity, LocalHookCoordinator};
use async_trait::async_trait;
use chatos_local_agent_ports::ClientStorageError;
use chatos_local_agent_protocol::{
    ClaimNextToolCommand, CommitToolCommand, HostCommand, HostRequestEnvelope, HostResult,
    LocalAgentToolClaim, LocalAgentToolCommitResult, LocalAgentToolExecutionRoute,
    LocalAgentToolInvocationRecord, LocalAgentToolOutcome, LocalAgentToolStatus,
    LOCAL_AGENT_PROTOCOL_VERSION,
};
use chatos_local_agent_runtime::{LocalAgentRuntime, LocalAgentRuntimeError};
use serde_json::json;
use std::{collections::HashMap, sync::Arc, time::Duration};
use thiserror::Error;
use uuid::Uuid;

#[async_trait]
pub trait LocalToolExecutor: Send + Sync {
    /// Executes one already-persisted invocation. Implementations must return
    /// `NeedsReview` when a side effect may have happened but cannot be proven.
    async fn execute_tool(
        &self,
        invocation: &LocalAgentToolInvocationRecord,
    ) -> Result<LocalAgentToolOutcome, String>;
}

#[derive(Clone, Default)]
pub struct LocalToolRegistry {
    executors: HashMap<String, Arc<dyn LocalToolExecutor>>,
}

impl LocalToolRegistry {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn register<E>(&mut self, tool_name: impl Into<String>, executor: E) -> Result<(), String>
    where
        E: LocalToolExecutor + 'static,
    {
        self.register_shared(tool_name, Arc::new(executor))
    }

    pub fn register_shared(
        &mut self,
        tool_name: impl Into<String>,
        executor: Arc<dyn LocalToolExecutor>,
    ) -> Result<(), String> {
        let tool_name = tool_name.into();
        let tool_name = tool_name.trim();
        if tool_name.is_empty() || tool_name.len() > 256 {
            return Err("Local tool name must be 1..=256 characters".to_string());
        }
        if self.executors.contains_key(tool_name) {
            return Err(format!("Local tool is registered twice: {tool_name}"));
        }
        self.executors.insert(tool_name.to_string(), executor);
        Ok(())
    }

    pub fn executor_for(&self, tool_name: &str) -> Option<Arc<dyn LocalToolExecutor>> {
        self.executors.get(tool_name).cloned()
    }

    pub fn is_empty(&self) -> bool {
        self.executors.is_empty()
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum ToolSchedulerTick {
    Idle,
    Committed(Box<LocalAgentToolCommitResult>),
}

#[derive(Debug, Error)]
pub enum LocalToolSchedulerError {
    #[error(transparent)]
    Runtime(#[from] LocalAgentRuntimeError),
    #[error("Local Agent runtime returned an unexpected tool result: {0}")]
    UnexpectedResult(&'static str),
}

#[derive(Clone)]
pub struct LocalToolScheduler {
    runtime: Arc<LocalAgentRuntime>,
    tools: LocalToolRegistry,
    owner_user_id: String,
    worker_id: String,
    lease_duration_ms: u64,
    include_tool_names: Option<Vec<String>>,
    exclude_tool_names: Vec<String>,
    execution_route: Option<LocalAgentToolExecutionRoute>,
    work_activity: HostWorkActivity,
    hook_coordinator: Option<Arc<LocalHookCoordinator>>,
}

impl LocalToolScheduler {
    pub fn new(
        runtime: Arc<LocalAgentRuntime>,
        tools: LocalToolRegistry,
        owner_user_id: impl Into<String>,
        worker_id: impl Into<String>,
    ) -> Result<Self, String> {
        let owner_user_id = owner_user_id.into();
        let owner_user_id = owner_user_id.trim();
        if owner_user_id.is_empty() || owner_user_id.len() > 256 {
            return Err("Local tool owner user id must be 1..=256 characters".to_string());
        }
        let worker_id = worker_id.into();
        let worker_id = worker_id.trim();
        if worker_id.is_empty() || worker_id.len() > 256 {
            return Err("Local tool worker id must be 1..=256 characters".to_string());
        }
        if tools.is_empty() {
            return Err("Local tool scheduler requires at least one executor".to_string());
        }
        Ok(Self {
            runtime,
            tools,
            owner_user_id: owner_user_id.to_string(),
            worker_id: worker_id.to_string(),
            lease_duration_ms: 300_000,
            include_tool_names: None,
            exclude_tool_names: Vec::new(),
            execution_route: None,
            work_activity: HostWorkActivity::default(),
            hook_coordinator: None,
        })
    }

    pub(crate) fn with_work_activity(mut self, work_activity: HostWorkActivity) -> Self {
        self.work_activity = work_activity;
        self
    }

    pub(crate) fn with_hook_coordinator(
        mut self,
        hook_coordinator: Arc<LocalHookCoordinator>,
    ) -> Self {
        self.hook_coordinator = Some(hook_coordinator);
        self
    }

    pub fn with_lease_duration_ms(mut self, lease_duration_ms: u64) -> Result<Self, String> {
        if !(1_000..=300_000).contains(&lease_duration_ms) {
            return Err(
                "tool claim lease must be between 1000 and 300000 milliseconds".to_string(),
            );
        }
        self.lease_duration_ms = lease_duration_ms;
        Ok(self)
    }

    pub(crate) fn owner_user_id(&self) -> &str {
        &self.owner_user_id
    }

    pub(crate) fn claim_filter(
        &self,
    ) -> (
        Option<&[String]>,
        &[String],
        Option<LocalAgentToolExecutionRoute>,
    ) {
        (
            self.include_tool_names.as_deref(),
            &self.exclude_tool_names,
            self.execution_route,
        )
    }

    pub fn with_execution_route(mut self, execution_route: LocalAgentToolExecutionRoute) -> Self {
        self.execution_route = Some(execution_route);
        self
    }

    pub fn with_tool_filter(
        mut self,
        include_tool_names: Option<Vec<String>>,
        exclude_tool_names: Vec<String>,
    ) -> Result<Self, String> {
        ClaimNextToolCommand {
            owner_user_id: self.owner_user_id.clone(),
            worker_id: self.worker_id.clone(),
            lease_duration_ms: self.lease_duration_ms,
            include_tool_names: include_tool_names.clone(),
            exclude_tool_names: exclude_tool_names.clone(),
            execution_route: self.execution_route,
        }
        .validate()?;
        self.include_tool_names = include_tool_names;
        self.exclude_tool_names = exclude_tool_names;
        Ok(self)
    }

    pub async fn run_once(&self) -> Result<ToolSchedulerTick, LocalToolSchedulerError> {
        let claimed = self
            .runtime
            .try_handle_ephemeral(envelope(
                "tool-scheduler-claim",
                HostCommand::ClaimNextTool(ClaimNextToolCommand {
                    owner_user_id: self.owner_user_id.clone(),
                    worker_id: self.worker_id.clone(),
                    lease_duration_ms: self.lease_duration_ms,
                    include_tool_names: self.include_tool_names.clone(),
                    exclude_tool_names: self.exclude_tool_names.clone(),
                    execution_route: self.execution_route,
                }),
            ))
            .await?;
        let claim = match claimed {
            HostResult::ToolClaim { claim: Some(claim) } => claim,
            HostResult::ToolClaim { claim: None } => return Ok(ToolSchedulerTick::Idle),
            _ => return Err(LocalToolSchedulerError::UnexpectedResult("claim")),
        };
        let _activity = self.work_activity.begin();
        let heartbeat_interval = claim_heartbeat_interval(self.lease_duration_ms);
        let keep_claim = async {
            loop {
                tokio::time::sleep(heartbeat_interval).await;
                if !self.renew_claim(&claim).await? {
                    return Ok::<(), LocalAgentRuntimeError>(());
                }
            }
        };
        tokio::select! {
            biased;
            result = self.execute_and_commit(&claim) => result,
            lost = keep_claim => {
                lost?;
                Ok(self.reconcile_commit(&claim).await?.unwrap_or(ToolSchedulerTick::Idle))
            }
        }
    }

    async fn execute_and_commit(
        &self,
        claim: &LocalAgentToolClaim,
    ) -> Result<ToolSchedulerTick, LocalToolSchedulerError> {
        let outcome = match self
            .runtime
            .load_tool_outcome_for_host_worker(claim)
            .await?
        {
            Some(outcome) => outcome,
            None => {
                let outcome = self.execute_claimed_tool(claim).await?;
                self.runtime
                    .save_tool_outcome_for_host_worker(claim, &outcome)
                    .await?;
                outcome
            }
        };
        if !self.renew_claim(claim).await? {
            return Ok(ToolSchedulerTick::Idle);
        }
        let command = envelope(
            "tool-scheduler-commit",
            HostCommand::CommitTool(CommitToolCommand {
                owner_user_id: self.owner_user_id.clone(),
                invocation_id: claim.invocation.invocation_id.clone(),
                claim_token: claim.claim_token.clone(),
                expected_version: claim.invocation.version,
                outcome,
            }),
        );
        let committed = match self.runtime.try_handle_ephemeral(command.clone()).await {
            Err(LocalAgentRuntimeError::Storage(ClientStorageError::WriteUnavailable(_))) => {
                self.runtime.try_handle_ephemeral(command).await
            }
            result => result,
        };
        match committed {
            Ok(HostResult::ToolCommit { result }) => Ok(ToolSchedulerTick::Committed(result)),
            Ok(_) => Err(LocalToolSchedulerError::UnexpectedResult("commit")),
            Err(error) => self
                .reconcile_commit(claim)
                .await?
                .ok_or_else(|| error.into()),
        }
    }

    async fn execute_claimed_tool(
        &self,
        claim: &LocalAgentToolClaim,
    ) -> Result<LocalAgentToolOutcome, LocalAgentRuntimeError> {
        let hook_preflight = match self.hook_coordinator.as_ref() {
            Some(hooks) => match hooks.tool_preflight_outcome(&claim.invocation).await {
                Ok(outcome) => outcome,
                Err(error) => Some(LocalAgentToolOutcome::Failed {
                    error: "trusted tool Hook preflight failed closed".to_string(),
                    detail: json!({"phase": "trusted_plugin_hook", "error": error}),
                }),
            },
            None => None,
        };
        Ok(match claim.preflight_outcome.clone().or(hook_preflight) {
            Some(outcome) => outcome,
            None => match self.reused_outcome(&claim.invocation).await? {
                Some(outcome) => outcome,
                None => match self.tools.executor_for(&claim.invocation.tool_name) {
                    Some(executor) => match executor.execute_tool(&claim.invocation).await {
                        Ok(outcome) => outcome,
                        Err(error) if claim.invocation.side_effecting => {
                            LocalAgentToolOutcome::NeedsReview {
                                reason: "side-effecting tool returned an unknown result"
                                    .to_string(),
                                detail: json!({"error": error}),
                            }
                        }
                        Err(error) => LocalAgentToolOutcome::Failed {
                            error,
                            detail: json!({"phase": "local_tool_execution"}),
                        },
                    },
                    None => LocalAgentToolOutcome::Failed {
                        error: "local tool executor is not registered".to_string(),
                        detail: json!({
                            "tool_name": claim.invocation.tool_name,
                            "error_code": "executor_unavailable",
                            "side_effects_started": false
                        }),
                    },
                },
            },
        })
    }

    async fn reconcile_commit(
        &self,
        claim: &LocalAgentToolClaim,
    ) -> Result<Option<ToolSchedulerTick>, LocalAgentRuntimeError> {
        if !self
            .runtime
            .has_tool_commit_for_host_worker(&claim.invocation)
            .await?
        {
            return Ok(None);
        }
        let invocation = self
            .runtime
            .get_tool_invocation_for_host_worker(&claim.invocation.invocation_id)
            .await?
            .ok_or_else(|| {
                LocalAgentRuntimeError::InvalidRunState("Committed tool disappeared".into())
            })?;
        let run = self
            .runtime
            .get_run_for_host_worker(&invocation.run_id)
            .await?
            .ok_or_else(|| {
                LocalAgentRuntimeError::InvalidRunState("Committed tool Run disappeared".into())
            })?;
        Ok(Some(ToolSchedulerTick::Committed(Box::new(
            LocalAgentToolCommitResult { invocation, run },
        ))))
    }

    async fn reused_outcome(
        &self,
        invocation: &LocalAgentToolInvocationRecord,
    ) -> Result<Option<LocalAgentToolOutcome>, LocalAgentRuntimeError> {
        let Some(invalidate_after_side_effect) = reusable_tool_policy(&invocation.tool_name) else {
            return Ok(None);
        };
        let Some(previous) = self
            .runtime
            .latest_equivalent_tool_invocation_for_host_worker(
                &self.owner_user_id,
                &invocation.run_id,
                &invocation.tool_name,
                &invocation.arguments,
                invalidate_after_side_effect,
            )
            .await?
        else {
            return Ok(None);
        };
        match previous.status {
            LocalAgentToolStatus::Succeeded => {
                let Some(mut output) = previous.result else {
                    return Ok(None);
                };
                if output.get("is_error").and_then(serde_json::Value::as_bool) == Some(true)
                    || output.get("isError").and_then(serde_json::Value::as_bool) == Some(true)
                {
                    return Ok(None);
                }
                let Some(object) = output.as_object_mut() else {
                    return Ok(None);
                };
                object.insert(
                    "reused_from_invocation_id".to_string(),
                    json!(previous.invocation_id),
                );
                Ok(Some(LocalAgentToolOutcome::Succeeded { output }))
            }
            LocalAgentToolStatus::Failed => Ok(Some(LocalAgentToolOutcome::Failed {
                error: "duplicate unchanged tool call refused; change the arguments or approach"
                    .to_string(),
                detail: json!({
                    "phase": "run_convergence",
                    "duplicate_call_refused": true,
                    "previous_invocation_id": previous.invocation_id,
                    "previous_error": previous.error,
                    "guidance": "Summarize confirmed facts, remaining acceptance checks, and the next different minimal operation. Do not retry the same tool with identical arguments unless new evidence first changes its inputs."
                }),
            })),
            _ => Ok(None),
        }
    }

    async fn renew_claim(
        &self,
        claim: &LocalAgentToolClaim,
    ) -> Result<bool, LocalAgentRuntimeError> {
        self.runtime
            .renew_tool_claim(
                &self.owner_user_id,
                &claim.invocation.invocation_id,
                &claim.claim_token,
                claim.invocation.version,
                self.lease_duration_ms,
            )
            .await
    }
}

fn reusable_tool_policy(tool_name: &str) -> Option<bool> {
    match tool_name {
        "read_file_raw" | "read_file_range" | "read_file" => Some(true),
        "capability_search" | "capability_describe" | "agent_skill_activate" => Some(false),
        _ => None,
    }
}

fn claim_heartbeat_interval(lease_duration_ms: u64) -> Duration {
    Duration::from_millis((lease_duration_ms / 3).max(250))
}

fn envelope(prefix: &str, command: HostCommand) -> HostRequestEnvelope {
    HostRequestEnvelope {
        protocol_version: LOCAL_AGENT_PROTOCOL_VERSION,
        command_id: format!("{prefix}-{}", Uuid::new_v4()),
        command,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use chatos_client_storage::PostgresClientStorage;
    use chatos_local_agent_protocol::{
        ClaimNextRunCommand, CommitStepCommand, CreateRunCommand, LocalAgentRunStatus,
        LocalAgentStepOutcome, LocalAgentToolCall, LocalAgentToolStatus,
    };

    struct ReadFileTool;

    #[async_trait]
    impl LocalToolExecutor for ReadFileTool {
        async fn execute_tool(
            &self,
            invocation: &LocalAgentToolInvocationRecord,
        ) -> Result<LocalAgentToolOutcome, String> {
            Ok(LocalAgentToolOutcome::Succeeded {
                output: json!({"path": invocation.arguments["path"], "content": "hello"}),
            })
        }
    }

    struct DelayedReadFileTool;

    #[async_trait]
    impl LocalToolExecutor for DelayedReadFileTool {
        async fn execute_tool(
            &self,
            invocation: &LocalAgentToolInvocationRecord,
        ) -> Result<LocalAgentToolOutcome, String> {
            tokio::time::sleep(Duration::from_millis(1_300)).await;
            Ok(LocalAgentToolOutcome::Succeeded {
                output: json!({"path": invocation.arguments["path"], "content": "hello"}),
            })
        }
    }

    #[tokio::test]
    async fn tool_scheduler_executes_and_resumes_the_run() {
        let storage = Arc::new(
            PostgresClientStorage::connect_isolated()
                .await
                .expect("storage"),
        );
        let runtime = Arc::new(LocalAgentRuntime::new(storage));
        runtime.initialize("user-1").await.expect("initialize");
        runtime
            .try_handle(envelope(
                "create",
                HostCommand::CreateRun(CreateRunCommand {
                    run_id: "run-tool-scheduler".to_string(),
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
            .await
            .expect("create");
        let claim = runtime
            .try_handle(envelope(
                "claim-run",
                HostCommand::ClaimNextRun(ClaimNextRunCommand {
                    owner_user_id: "user-1".to_string(),
                    worker_id: "model-worker".to_string(),
                    lease_duration_ms: 10_000,
                }),
            ))
            .await
            .expect("claim run");
        let claim = match claim {
            HostResult::Claim { claim: Some(claim) } => claim,
            result => panic!("unexpected result: {result:?}"),
        };
        runtime
            .try_handle(envelope(
                "commit-run",
                HostCommand::CommitStep(CommitStepCommand {
                    owner_user_id: "user-1".to_string(),
                    run_id: claim.run.run_id,
                    claim_token: claim.claim_token,
                    expected_version: claim.run.version,
                    outcome: LocalAgentStepOutcome::WaitForTool {
                        batch_id: "batch-1".to_string(),
                        tool_calls: vec![LocalAgentToolCall {
                            call_id: "call-1".to_string(),
                            tool_name: "read_file".to_string(),
                            arguments: json!({"path": "README.md"}),
                            side_effecting: false,
                            requires_approval: false,
                        }],
                        checkpoint: json!({"response_id": "response-1"}),
                    },
                }),
            ))
            .await
            .expect("wait for tool");
        let mut tools = LocalToolRegistry::new();
        tools.register("read_file", ReadFileTool).expect("tool");
        let scheduler =
            LocalToolScheduler::new(runtime, tools, "user-1", "tool-worker").expect("scheduler");

        let ToolSchedulerTick::Committed(result) = scheduler.run_once().await.expect("tool step")
        else {
            panic!("expected committed tool")
        };
        assert_eq!(result.run.status, LocalAgentRunStatus::ContinuationReady);
        assert_eq!(
            result.invocation.result,
            Some(json!({
                "path": "README.md",
                "content": "hello"
            }))
        );
        let mut duplicate = result.invocation.clone();
        duplicate.invocation_id = "duplicate-read".to_string();
        duplicate.call_id = "duplicate-call".to_string();
        duplicate.status = LocalAgentToolStatus::Running;
        duplicate.result = None;
        duplicate.error = None;
        let LocalAgentToolOutcome::Succeeded { output } = scheduler
            .reused_outcome(&duplicate)
            .await
            .expect("reuse lookup")
            .expect("duplicate read should reuse")
        else {
            panic!("duplicate read did not reuse its successful result")
        };
        assert_eq!(output["content"], "hello");
        assert_eq!(
            output["reused_from_invocation_id"],
            result.invocation.invocation_id
        );
        assert_eq!(
            scheduler.run_once().await.expect("idle"),
            ToolSchedulerTick::Idle
        );
    }

    #[tokio::test]
    async fn tool_scheduler_renews_claim_during_long_execution() {
        let storage = Arc::new(
            PostgresClientStorage::connect_isolated()
                .await
                .expect("storage"),
        );
        let runtime = Arc::new(LocalAgentRuntime::new(storage));
        runtime.initialize("user-1").await.expect("initialize");
        runtime
            .try_handle(envelope(
                "create-heartbeat",
                HostCommand::CreateRun(CreateRunCommand {
                    run_id: "run-tool-heartbeat".to_string(),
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
            .await
            .expect("create");
        let claim = runtime
            .try_handle(envelope(
                "claim-heartbeat-run",
                HostCommand::ClaimNextRun(ClaimNextRunCommand {
                    owner_user_id: "user-1".to_string(),
                    worker_id: "model-worker".to_string(),
                    lease_duration_ms: 10_000,
                }),
            ))
            .await
            .expect("claim run");
        let claim = match claim {
            HostResult::Claim { claim: Some(claim) } => claim,
            result => panic!("unexpected result: {result:?}"),
        };
        runtime
            .try_handle(envelope(
                "commit-heartbeat-run",
                HostCommand::CommitStep(CommitStepCommand {
                    owner_user_id: "user-1".to_string(),
                    run_id: claim.run.run_id,
                    claim_token: claim.claim_token,
                    expected_version: claim.run.version,
                    outcome: LocalAgentStepOutcome::WaitForTool {
                        batch_id: "batch-heartbeat".to_string(),
                        tool_calls: vec![LocalAgentToolCall {
                            call_id: "call-heartbeat".to_string(),
                            tool_name: "read_file".to_string(),
                            arguments: json!({"path": "README.md"}),
                            side_effecting: false,
                            requires_approval: false,
                        }],
                        checkpoint: json!({"response_id": "response-heartbeat"}),
                    },
                }),
            ))
            .await
            .expect("wait for tool");
        let mut tools = LocalToolRegistry::new();
        tools
            .register("read_file", DelayedReadFileTool)
            .expect("tool");
        let scheduler = LocalToolScheduler::new(runtime, tools, "user-1", "tool-worker")
            .expect("scheduler")
            .with_lease_duration_ms(1_000)
            .expect("short lease");

        let ToolSchedulerTick::Committed(result) = scheduler.run_once().await.expect("long tool")
        else {
            panic!("expected committed tool")
        };
        assert_eq!(result.invocation.status, LocalAgentToolStatus::Succeeded);
        assert_eq!(result.run.status, LocalAgentRunStatus::ContinuationReady);
    }
}
