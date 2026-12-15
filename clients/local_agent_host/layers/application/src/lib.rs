// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! Durable, client-owned Local Agent state machine for runs, leases, transitions, and events.

use chatos_local_agent_ports::{
    ClientStorageError, LocalAgentStore, LocalConversationTranscriptSource,
};
#[cfg(test)]
use chatos_local_agent_protocol::LocalAgentRunStatus;
use chatos_local_agent_protocol::{
    validate_identifier, HostCommand, HostError, HostRequestEnvelope, HostResponseEnvelope,
    HostResult, LocalAgentStepOutcome, LocalAgentToolOutcome,
};
use serde_json::json;
use std::{
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc,
    },
    time::{SystemTime, UNIX_EPOCH},
};
use thiserror::Error;
use uuid::Uuid;

mod artifact_runtime;
mod command_fingerprint;
mod command_receipt_policy;
#[cfg(test)]
mod command_receipt_policy_tests;
mod control_plane_runtime;
#[cfg(test)]
mod conversation_query_tests;
mod conversation_runtime;
mod conversation_settings_runtime;
mod hook_runtime;
mod host_worker;
pub use chatos_local_agent_ports::ModelTransportClaim;
pub use host_worker::SavedModelStep;
mod message_task_graph;
#[cfg(test)]
mod message_task_graph_tests;
mod notepad_runtime;
#[cfg(test)]
mod plugin_query_tests;
mod plugin_runtime;
mod profile;
mod remote_connection_runtime;
mod requirement_survey_runtime;
#[cfg(test)]
mod requirement_survey_tests;
mod run_factory;
mod run_transition;
mod skill_runtime;
#[cfg(test)]
mod task_query_tests;
mod task_runtime;

use command_receipt_policy::{prepare_idempotency, CommandExecutionMode};
pub use profile::{LocalAgentProfile, LocalAgentProfileRegistry};
use run_factory::create_run_record;
use run_transition::transition_for_outcome;
pub use skill_runtime::LocalToolSkillGateDenial;

#[derive(Debug, Error)]
pub enum LocalAgentRuntimeError {
    #[error("invalid request: {0}")]
    InvalidRequest(String),
    #[error(transparent)]
    Storage(#[from] ClientStorageError),
    #[error("run state is invalid: {0}")]
    InvalidRunState(String),
    #[error("clock is unavailable: {0}")]
    Clock(String),
}

impl LocalAgentRuntimeError {
    fn host_error(&self) -> HostError {
        match self {
            Self::InvalidRequest(message) => {
                HostError::new("invalid_request", message.clone(), false)
            }
            Self::Storage(error) => {
                HostError::new(error.code(), error.to_string(), error.retryable())
            }
            Self::InvalidRunState(message) => {
                HostError::new("invalid_run_state", message.clone(), false)
            }
            Self::Clock(message) => HostError::new("clock_unavailable", message.clone(), true),
        }
    }
}

type RuntimeClock = Arc<dyn Fn() -> Result<i64, LocalAgentRuntimeError> + Send + Sync>;

pub struct LocalAgentRuntime {
    store: Arc<dyn LocalAgentStore>,
    conversation_transcript_source: Option<Arc<dyn LocalConversationTranscriptSource>>,
    clock: RuntimeClock,
    recovered_claims: AtomicU64,
    model_transport_activity: tokio::sync::watch::Sender<()>,
    model_transport_queue:
        std::sync::OnceLock<tokio::sync::mpsc::Sender<host_worker::ModelTransportEvent>>,
}

impl LocalAgentRuntime {
    pub fn new(store: Arc<dyn LocalAgentStore>) -> Self {
        Self::with_clock(store, Arc::new(system_now_unix_ms))
    }

    pub fn with_clock(store: Arc<dyn LocalAgentStore>, clock: RuntimeClock) -> Self {
        Self {
            store,
            conversation_transcript_source: None,
            clock,
            recovered_claims: AtomicU64::new(0),
            model_transport_activity: tokio::sync::watch::channel(()).0,
            model_transport_queue: std::sync::OnceLock::new(),
        }
    }

    pub fn with_conversation_transcript_source(
        mut self,
        source: Arc<dyn LocalConversationTranscriptSource>,
    ) -> Self {
        self.conversation_transcript_source = Some(source);
        self
    }

    pub async fn initialize(&self, owner_user_id: &str) -> Result<u64, LocalAgentRuntimeError> {
        validate_identifier("owner_user_id", owner_user_id)
            .map_err(LocalAgentRuntimeError::InvalidRequest)?;
        self.store.health_check().await?;
        let now = self.now()?;
        let recovered_runs = self
            .store
            .recover_expired_claims(owner_user_id, now)
            .await?;
        let recovered_tools = self
            .store
            .recover_expired_tool_claims(owner_user_id, now)
            .await?;
        let recovered = recovered_runs.saturating_add(recovered_tools);
        self.recovered_claims.store(recovered, Ordering::Release);
        Ok(recovered)
    }

    pub async fn handle(&self, request: HostRequestEnvelope) -> HostResponseEnvelope {
        let command_id = request.command_id.clone();
        let response = self.try_handle(request).await;
        match response {
            Ok(result) => HostResponseEnvelope::success(command_id, result),
            Err(error) => HostResponseEnvelope::failure(command_id, error.host_error()),
        }
    }

    pub async fn next_retry_at(
        &self,
        owner_user_id: &str,
    ) -> Result<Option<i64>, LocalAgentRuntimeError> {
        validate_identifier("owner_user_id", owner_user_id)
            .map_err(LocalAgentRuntimeError::InvalidRequest)?;
        Ok(self.store.next_retry_at(owner_user_id).await?)
    }

    pub async fn ready_host_work_count(
        &self,
        owner_user_id: &str,
        include_tool_names: Option<&[String]>,
        exclude_tool_names: &[String],
        tool_execution_route: Option<chatos_local_agent_protocol::LocalAgentToolExecutionRoute>,
    ) -> Result<u64, LocalAgentRuntimeError> {
        validate_identifier("owner_user_id", owner_user_id)
            .map_err(LocalAgentRuntimeError::InvalidRequest)?;
        Ok(self
            .store
            .ready_host_work_count(
                owner_user_id,
                self.now()?,
                include_tool_names,
                exclude_tool_names,
                tool_execution_route,
            )
            .await?)
    }

    pub async fn renew_run_claim(
        &self,
        owner_user_id: &str,
        run_id: &str,
        claim_token: &str,
        expected_version: u64,
        lease_duration_ms: u64,
    ) -> Result<bool, LocalAgentRuntimeError> {
        validate_identifier("owner_user_id", owner_user_id)
            .map_err(LocalAgentRuntimeError::InvalidRequest)?;
        validate_identifier("run_id", run_id).map_err(LocalAgentRuntimeError::InvalidRequest)?;
        validate_identifier("claim_token", claim_token)
            .map_err(LocalAgentRuntimeError::InvalidRequest)?;
        let (now, claim_until) = self.claim_renewal_deadline(lease_duration_ms)?;
        Ok(self
            .store
            .renew_run_claim(
                owner_user_id,
                run_id,
                claim_token,
                expected_version,
                now,
                claim_until,
            )
            .await?)
    }

    pub async fn renew_tool_claim(
        &self,
        owner_user_id: &str,
        invocation_id: &str,
        claim_token: &str,
        expected_version: u64,
        lease_duration_ms: u64,
    ) -> Result<bool, LocalAgentRuntimeError> {
        validate_identifier("owner_user_id", owner_user_id)
            .map_err(LocalAgentRuntimeError::InvalidRequest)?;
        validate_identifier("invocation_id", invocation_id)
            .map_err(LocalAgentRuntimeError::InvalidRequest)?;
        validate_identifier("claim_token", claim_token)
            .map_err(LocalAgentRuntimeError::InvalidRequest)?;
        let (now, claim_until) = self.claim_renewal_deadline(lease_duration_ms)?;
        Ok(self
            .store
            .renew_tool_claim(
                owner_user_id,
                invocation_id,
                claim_token,
                expected_version,
                now,
                claim_until,
            )
            .await?)
    }

    pub async fn try_handle(
        &self,
        request: HostRequestEnvelope,
    ) -> Result<HostResult, LocalAgentRuntimeError> {
        self.try_handle_with_mode(request, CommandExecutionMode::Ipc)
            .await
    }

    /// Executes a read or one of the four trusted, one-shot scheduler claim/commit
    /// operations without a replay receipt. Other writes are rejected before dispatch.
    /// IPC callers must continue to use `try_handle`, including for claim/commit retries.
    pub async fn try_handle_ephemeral(
        &self,
        request: HostRequestEnvelope,
    ) -> Result<HostResult, LocalAgentRuntimeError> {
        self.try_handle_with_mode(request, CommandExecutionMode::TrustedOneShot)
            .await
    }

    async fn try_handle_with_mode(
        &self,
        request: HostRequestEnvelope,
        mode: CommandExecutionMode,
    ) -> Result<HostResult, LocalAgentRuntimeError> {
        request
            .validate()
            .map_err(LocalAgentRuntimeError::InvalidRequest)?;
        let idempotency = prepare_idempotency(request.command_id, &request.command, mode)?;
        match request.command {
            HostCommand::Health => {
                self.store.health_check().await?;
                Ok(HostResult::Health {
                    service: "chatos-local-agent-host".to_string(),
                    storage_ready: true,
                    recovered_claims: self.recovered_claims.load(Ordering::Acquire),
                    max_frame_bytes: chatos_local_agent_protocol::LOCAL_AGENT_MAX_FRAME_BYTES,
                    max_message_bytes: chatos_local_agent_protocol::LOCAL_AGENT_MAX_MESSAGE_BYTES,
                    scheduler: None,
                })
            }
            HostCommand::SetSchedulerPressure(_) => Err(LocalAgentRuntimeError::InvalidRequest(
                "scheduler pressure is owned by the Host coordinator".to_string(),
            )),
            HostCommand::SetSchedulerAdmission(_) => Err(LocalAgentRuntimeError::InvalidRequest(
                "scheduler admission is owned by the Host coordinator".to_string(),
            )),
            HostCommand::GetMemorySyncStatus(command) => {
                let status = self
                    .store
                    .get_memory_sync_status(&command.tenant_id, &command.source_id)
                    .await?;
                Ok(HostResult::MemorySyncStatus { status })
            }
            command @ (HostCommand::PutModelConfigSnapshot(_)
            | HostCommand::GetModelConfigSnapshot(_)
            | HostCommand::ListLatestModelConfigSnapshots(_)
            | HostCommand::PutCapabilityPolicySnapshot(_)
            | HostCommand::GetCapabilityPolicySnapshot(_)
            | HostCommand::GetLatestCapabilityPolicySnapshot(_)) => {
                self.handle_control_plane_command(&idempotency, command)
                    .await
            }
            HostCommand::CreateRun(command) => {
                let now = self.now()?;
                let run = create_run_record(command, now);
                let created = self
                    .store
                    .create_run(&idempotency, &run, &new_event_id())
                    .await?;
                Ok(HostResult::Run { run: created })
            }
            HostCommand::GetRun(command) => {
                let run = self
                    .store
                    .get_run_for_owner(&command.owner_user_id, &command.run_id)
                    .await?
                    .ok_or(ClientStorageError::NotFound(command.run_id))?;
                Ok(HostResult::Run { run })
            }
            HostCommand::GetRunSkillActivations(command) => {
                let skill_refs = self
                    .activated_skill_refs_for_run(&command.owner_user_id, &command.run_id)
                    .await?;
                Ok(HostResult::RunSkillActivations {
                    run_id: command.run_id,
                    skill_refs,
                })
            }
            HostCommand::GetRunCapabilityDisclosures(command) => {
                let disclosures = self
                    .capability_disclosures_for_run(&command.owner_user_id, &command.run_id)
                    .await?;
                Ok(HostResult::RunCapabilityDisclosures {
                    run_id: command.run_id,
                    disclosures,
                })
            }
            HostCommand::GetRunSkillBundle(command) => {
                // Check account ownership before accessing the internal Run snapshot.
                self.store
                    .get_run_for_owner(&command.owner_user_id, &command.run_id)
                    .await?
                    .ok_or_else(|| ClientStorageError::NotFound(command.run_id.clone()))?;
                let bundle = self
                    .skill_bundle_for_run(&command.run_id)
                    .await?
                    .map(|(_, bundle)| bundle);
                Ok(HostResult::RunSkillBundle {
                    run_id: command.run_id,
                    bundle,
                })
            }
            HostCommand::ListRuns(command) => {
                let page = self
                    .store
                    .list_runs(
                        &command.owner_user_id,
                        command.scope,
                        command.status,
                        command.updated_after_unix_ms,
                        command.before_updated_at_unix_ms,
                        command.before_run_id.as_deref(),
                        command.limit,
                    )
                    .await?;
                Ok(HostResult::Runs { page })
            }
            HostCommand::ClaimNextRun(command) => {
                let now = self.now()?;
                let lease_duration = i64::try_from(command.lease_duration_ms).map_err(|_| {
                    LocalAgentRuntimeError::InvalidRequest(
                        "lease_duration_ms is too large".to_string(),
                    )
                })?;
                let claim_until = now.checked_add(lease_duration).ok_or_else(|| {
                    LocalAgentRuntimeError::InvalidRequest("claim lease overflow".to_string())
                })?;
                let claim = self
                    .store
                    .claim_next_run(
                        &idempotency,
                        &command.owner_user_id,
                        &command.worker_id,
                        &Uuid::new_v4().to_string(),
                        now,
                        claim_until,
                        &new_event_id(),
                    )
                    .await?;
                Ok(HostResult::Claim { claim })
            }
            HostCommand::CommitStep(command) => {
                let current = self
                    .store
                    .get_run_for_owner(&command.owner_user_id, &command.run_id)
                    .await?
                    .ok_or_else(|| ClientStorageError::NotFound(command.run_id.clone()))?;
                if current.owner_entity_type == "task"
                    && current.profile_key == "task_execution"
                    && matches!(&command.outcome, LocalAgentStepOutcome::Succeed { .. })
                    && self
                        .store
                        .successful_tool_invocation_count(
                            &current.run_id,
                            "task_run_process_report_outcome",
                        )
                        .await?
                        == 0
                {
                    return Err(LocalAgentRuntimeError::InvalidRequest(
                        "Task execution must report its outcome before the final response"
                            .to_string(),
                    ));
                }
                if current.owner_entity_type == "task"
                    && current.profile_key == "task_execution"
                    && current
                        .input
                        .get("acceptance_report_version")
                        .and_then(serde_json::Value::as_u64)
                        == Some(1)
                {
                    if let LocalAgentStepOutcome::Succeed { output } = &command.outcome {
                        let report =
                            chatos_local_agent_protocol::task_acceptance_report_for_run(&current)
                                .ok_or_else(|| {
                                LocalAgentRuntimeError::InvalidRequest(
                                    "Task has no accepted structured outcome report".into(),
                                )
                            })?;
                        chatos_local_agent_protocol::validate_task_acceptance_report(
                            &current.input,
                            report,
                        )
                        .map_err(LocalAgentRuntimeError::InvalidRequest)?;
                        if !chatos_local_agent_protocol::task_acceptance_report_is_terminal(
                            &current.input,
                            report,
                        )
                        .map_err(LocalAgentRuntimeError::InvalidRequest)?
                        {
                            return Err(LocalAgentRuntimeError::InvalidRequest(
                                "Task cannot finish until every actionable acceptance check has passed"
                                    .into(),
                            ));
                        }
                        if output.get("content") != report.get("final_response") {
                            return Err(LocalAgentRuntimeError::InvalidRequest(
                                "Task final response must match its checked outcome report".into(),
                            ));
                        }
                    }
                }
                let now = self.now()?;
                let mut transition = transition_for_outcome(
                    &current,
                    command.claim_token,
                    command.expected_version,
                    command.outcome,
                    now,
                )?;
                if mode == CommandExecutionMode::TrustedOneShot {
                    transition.event_id = host_worker::model_commit_event_id(
                        &current.run_id,
                        command.expected_version,
                    );
                }
                let run = self
                    .store
                    .apply_transition(&idempotency, &transition)
                    .await?;
                Ok(HostResult::Run { run })
            }
            HostCommand::ClaimNextTool(command) => {
                let now = self.now()?;
                let lease_duration = i64::try_from(command.lease_duration_ms).map_err(|_| {
                    LocalAgentRuntimeError::InvalidRequest(
                        "lease_duration_ms is too large".to_string(),
                    )
                })?;
                let claim_until = now.checked_add(lease_duration).ok_or_else(|| {
                    LocalAgentRuntimeError::InvalidRequest("claim lease overflow".to_string())
                })?;
                let mut claim = self
                    .store
                    .claim_next_tool(
                        &idempotency,
                        &command.owner_user_id,
                        &command.worker_id,
                        &Uuid::new_v4().to_string(),
                        now,
                        claim_until,
                        &new_event_id(),
                        command.include_tool_names.as_deref(),
                        &command.exclude_tool_names,
                        command.execution_route,
                    )
                    .await?;
                if let Some(claim) = claim
                    .as_mut()
                    .filter(|claim| claim.preflight_outcome.is_none())
                {
                    if let Err(denial) = self
                        .authorize_tool_skill_invocation(
                            &claim.invocation.run_id,
                            &claim.invocation.tool_name,
                            &claim.invocation.arguments,
                        )
                        .await?
                    {
                        claim.preflight_outcome = Some(LocalAgentToolOutcome::Failed {
                            error: denial.error,
                            detail: json!({
                                "tool_name": denial.tool_name,
                                "binding_id": denial.binding_id,
                                "required_skill_refs": denial.required_skill_refs,
                                "bundle_revision": denial.bundle_revision,
                                "next_action": denial.next_action,
                            }),
                        });
                    }
                }
                Ok(HostResult::ToolClaim { claim })
            }
            HostCommand::RenewToolClaim(command) => {
                let renewed = self
                    .renew_tool_claim(
                        &command.owner_user_id,
                        &command.invocation_id,
                        &command.claim_token,
                        command.expected_version,
                        command.lease_duration_ms,
                    )
                    .await?;
                Ok(HostResult::ToolClaimRenewed { renewed })
            }
            HostCommand::CommitTool(command) => {
                let event_id = if mode == CommandExecutionMode::TrustedOneShot {
                    host_worker::tool_commit_event_id(
                        &command.invocation_id,
                        command.expected_version,
                    )
                } else {
                    new_event_id()
                };
                let result = self
                    .store
                    .commit_tool(
                        &idempotency,
                        &command.owner_user_id,
                        &command.invocation_id,
                        &command.claim_token,
                        command.expected_version,
                        &command.outcome,
                        &event_id,
                        &new_event_id(),
                        self.now()?,
                    )
                    .await?;
                Ok(HostResult::ToolCommit {
                    result: Box::new(result),
                })
            }
            HostCommand::ListPendingToolApprovals(command) => {
                let invocations = self
                    .store
                    .list_pending_tool_approvals(&command.owner_user_id, command.limit)
                    .await?;
                Ok(HostResult::PendingToolApprovals { invocations })
            }
            HostCommand::DecideToolApproval(command) => {
                let result = self
                    .store
                    .decide_tool_approval(
                        &idempotency,
                        &command.owner_user_id,
                        &command.invocation_id,
                        command.expected_version,
                        command.decision,
                        &command.decided_by,
                        &command.reason,
                        &new_event_id(),
                        &new_event_id(),
                        self.now()?,
                    )
                    .await?;
                Ok(HostResult::ToolApproval {
                    result: Box::new(result),
                })
            }
            HostCommand::ResumeRun(command) => {
                let continuation_input = json!({
                    "type": "resume",
                    "reason": command.reason,
                    "input": command.input
                });
                let run = self
                    .store
                    .resume_run_for_owner(
                        &idempotency,
                        &command.owner_user_id,
                        &command.run_id,
                        command.expected_version,
                        command.expected_status,
                        &continuation_input,
                        &new_event_id(),
                        self.now()?,
                    )
                    .await?;
                Ok(HostResult::Run { run })
            }
            HostCommand::CancelRun(command) => {
                let run = self
                    .store
                    .cancel_run_for_owner(
                        &idempotency,
                        &command.owner_user_id,
                        &command.run_id,
                        command.expected_version,
                        &command.reason,
                        &new_event_id(),
                        self.now()?,
                    )
                    .await?;
                Ok(HostResult::Run { run })
            }
            HostCommand::GetEventCursor(command) => {
                let cursor = self
                    .store
                    .latest_event_cursor_for_owner(&command.owner_user_id)
                    .await?;
                Ok(HostResult::EventCursor { cursor })
            }
            HostCommand::ListEvents(command) => {
                let events = self
                    .store
                    .list_events_for_owner(
                        &command.owner_user_id,
                        command.after_cursor,
                        command.limit,
                        command.run_id.as_deref(),
                        command.event_type.as_deref(),
                        command.newest_first,
                        command.payload_mode,
                    )
                    .await?;
                let next_cursor = events
                    .last()
                    .map(|event| event.cursor)
                    .unwrap_or(command.after_cursor);
                Ok(HostResult::Events {
                    events,
                    next_cursor,
                })
            }
            HostCommand::WaitEvents(command) => {
                let events = self
                    .store
                    .list_events_for_owner(
                        &command.owner_user_id,
                        command.after_cursor,
                        command.limit,
                        command.run_id.as_deref(),
                        None,
                        false,
                        command.payload_mode,
                    )
                    .await?;
                let next_cursor = events
                    .last()
                    .map(|event| event.cursor)
                    .unwrap_or(command.after_cursor);
                Ok(HostResult::Events {
                    events,
                    next_cursor,
                })
            }
            command @ (HostCommand::CreateTaskGraph(_)
            | HostCommand::CreateDirectProjectTaskGraph(_)
            | HostCommand::ListTaskGraphs(_)
            | HostCommand::GetTaskGraph(_)
            | HostCommand::GetTaskGraphForTask(_)
            | HostCommand::GetMessageTaskGraph(_)
            | HostCommand::GetTaskRuns(_)
            | HostCommand::CancelTask(_)
            | HostCommand::ResolveTaskFollowup(_)
            | HostCommand::RetryTask(_)
            | HostCommand::RestartTask(_)
            | HostCommand::StartTaskWithoutTerminal(_)) => {
                self.handle_task_command(&idempotency, command).await
            }
            command @ (HostCommand::PutPluginInstallation(_)
            | HostCommand::GetPluginInstallation(_)
            | HostCommand::ListPluginInstallations(_)
            | HostCommand::RemovePluginInstallation(_)
            | HostCommand::PutPluginHookBundle(_)
            | HostCommand::ListPluginHookBundles(_)
            | HostCommand::ListPluginHookBundleRecords(_)
            | HostCommand::ListPluginHookInvocations(_)
            | HostCommand::SetActivePluginHookBundles(_)) => {
                self.handle_plugin_command(&idempotency, command).await
            }
            HostCommand::ResolveAgentTeamHookContext(_) => {
                unreachable!("Agent team Hook context is resolved by the Host coordinator")
            }
            HostCommand::InterpretAttachmentImage(_) => {
                return Err(LocalAgentRuntimeError::InvalidRequest(
                    "image interpretation is handled by the Host coordinator".into(),
                ));
            }
            command @ (HostCommand::CreateConversation(_)
            | HostCommand::GetConversation(_)
            | HostCommand::GetConversationContext(_)
            | HostCommand::GetConversationAttachment(_)
            | HostCommand::ResolveToolAttachment(_)
            | HostCommand::GetConversationHistory(_)
            | HostCommand::ListConversations(_)
            | HostCommand::StartConversationTurn(_)
            | HostCommand::GuideConversationTurn(_)
            | HostCommand::ResumeConversationTurn(_)
            | HostCommand::CancelConversationTurn(_)) => {
                self.handle_conversation_command(&idempotency, command)
                    .await
            }
            command @ (HostCommand::GetConversationRuntimeSettings(_)
            | HostCommand::PutConversationRuntimeSettings(_)) => {
                self.handle_conversation_settings_command(&idempotency, command)
                    .await
            }
            command @ (HostCommand::InitializeNotepad(_)
            | HostCommand::ListNotepadFolders(_)
            | HostCommand::CreateNotepadFolder(_)
            | HostCommand::RenameNotepadFolder(_)
            | HostCommand::DeleteNotepadFolder(_)
            | HostCommand::ListNotepadNotes(_)
            | HostCommand::CreateNotepadNote(_)
            | HostCommand::GetNotepadNote(_)
            | HostCommand::UpdateNotepadNote(_)
            | HostCommand::DeleteNotepadNote(_)
            | HostCommand::PutNotepadImage(_)) => {
                self.handle_notepad_command(&idempotency, command).await
            }
            command @ (HostCommand::ListRemoteConnections(_)
            | HostCommand::GetRemoteConnection(_)
            | HostCommand::CreateRemoteConnection(_)
            | HostCommand::UpdateRemoteConnection(_)
            | HostCommand::DeleteRemoteConnection(_)) => {
                self.handle_remote_connection_command(&idempotency, command)
                    .await
            }
            command @ (HostCommand::CreateArtifact(_)
            | HostCommand::ListArtifacts(_)
            | HostCommand::GetArtifactData(_)
            | HostCommand::GetArtifactFile(_)
            | HostCommand::DeleteArtifact(_)) => {
                self.handle_artifact_command(&idempotency, command).await
            }
            command @ (HostCommand::CreateRequirementSurvey(_)
            | HostCommand::ListRequirementSurveys(_)
            | HostCommand::GetRequirementSurvey(_)
            | HostCommand::RemoveRequirementSurvey(_)
            | HostCommand::ResolveRequirementSurvey(_)
            | HostCommand::GetRequirementPlan(_)
            | HostCommand::SaveRequirementPlan(_)
            | HostCommand::ConfirmRequirementPlan(_)) => {
                self.handle_requirement_survey_command(&idempotency, command)
                    .await
            }
        }
    }

    fn now(&self) -> Result<i64, LocalAgentRuntimeError> {
        (self.clock)()
    }

    fn claim_renewal_deadline(
        &self,
        lease_duration_ms: u64,
    ) -> Result<(i64, i64), LocalAgentRuntimeError> {
        if !(1_000..=300_000).contains(&lease_duration_ms) {
            return Err(LocalAgentRuntimeError::InvalidRequest(
                "claim lease must be between 1000 and 300000 milliseconds".to_string(),
            ));
        }
        let now = self.now()?;
        let lease_duration = i64::try_from(lease_duration_ms).map_err(|_| {
            LocalAgentRuntimeError::InvalidRequest("claim lease is too large".to_string())
        })?;
        let claim_until = now.checked_add(lease_duration).ok_or_else(|| {
            LocalAgentRuntimeError::InvalidRequest("claim lease overflow".to_string())
        })?;
        Ok((now, claim_until))
    }
}

fn new_event_id() -> String {
    Uuid::new_v4().to_string()
}

fn system_now_unix_ms() -> Result<i64, LocalAgentRuntimeError> {
    let duration = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|error| LocalAgentRuntimeError::Clock(error.to_string()))?;
    i64::try_from(duration.as_millis())
        .map_err(|_| LocalAgentRuntimeError::Clock("Unix time overflow".to_string()))
}

#[cfg(test)]
mod runtime_tests;

#[cfg(test)]
mod memory_status_tests;
#[cfg(test)]
mod retry_tests;
#[cfg(test)]
mod run_account_tests;
#[cfg(test)]
mod run_query_tests;
#[cfg(test)]
mod runtime_tool_batch_tests;
#[cfg(test)]
mod tool_approval_tests;
#[cfg(test)]
mod tool_tests;
