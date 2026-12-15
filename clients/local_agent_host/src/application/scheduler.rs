// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! One-step scheduler for registered Local Agent business profiles.

use crate::{application::work_activity::HostWorkActivity, LocalHookCoordinator};
use chatos_local_agent_ports::ClientStorageError;
use chatos_local_agent_protocol::{
    ClaimNextRunCommand, CommitStepCommand, HostCommand, HostRequestEnvelope, HostResult,
    LocalAgentRunClaim, LocalAgentRunRecord, LocalAgentStepOutcome, LOCAL_AGENT_PROTOCOL_VERSION,
};
use chatos_local_agent_runtime::{
    LocalAgentProfileRegistry, LocalAgentRuntime, LocalAgentRuntimeError, SavedModelStep,
};
use std::{
    sync::Arc,
    time::{Duration, Instant},
};
use thiserror::Error;
use uuid::Uuid;

#[derive(Debug, Clone, PartialEq)]
pub enum SchedulerTick {
    Idle,
    Committed(Box<LocalAgentRunRecord>),
}

#[derive(Debug, Error)]
pub enum LocalAgentSchedulerError {
    #[error(transparent)]
    Runtime(#[from] LocalAgentRuntimeError),
    #[error("Local Agent runtime returned an unexpected result: {0}")]
    UnexpectedResult(&'static str),
}

#[derive(Clone)]
pub struct LocalAgentScheduler {
    runtime: Arc<LocalAgentRuntime>,
    profiles: LocalAgentProfileRegistry,
    owner_user_id: String,
    worker_id: String,
    lease_duration_ms: u64,
    step_timeout: Duration,
    work_activity: HostWorkActivity,
    hook_coordinator: Option<Arc<LocalHookCoordinator>>,
}

impl LocalAgentScheduler {
    pub fn new(
        runtime: Arc<LocalAgentRuntime>,
        profiles: LocalAgentProfileRegistry,
        owner_user_id: impl Into<String>,
        worker_id: impl Into<String>,
    ) -> Result<Self, String> {
        let owner_user_id = owner_user_id.into();
        let owner_user_id = owner_user_id.trim();
        if owner_user_id.is_empty() || owner_user_id.len() > 256 {
            return Err("Local Agent owner user id must be 1..=256 characters".to_string());
        }
        let worker_id = worker_id.into();
        let worker_id = worker_id.trim();
        if worker_id.is_empty() || worker_id.len() > 256 {
            return Err("Local Agent worker id must be 1..=256 characters".to_string());
        }
        if profiles.is_empty() {
            return Err("Local Agent scheduler requires at least one profile".to_string());
        }
        Ok(Self {
            runtime,
            profiles,
            owner_user_id: owner_user_id.to_string(),
            worker_id: worker_id.to_string(),
            lease_duration_ms: 300_000,
            step_timeout: Duration::from_secs(15 * 60),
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
            return Err("claim lease must be between 1000 and 300000 milliseconds".to_string());
        }
        self.lease_duration_ms = lease_duration_ms;
        Ok(self)
    }

    #[cfg(test)]
    fn with_step_timeout_ms(mut self, step_timeout_ms: u64) -> Result<Self, String> {
        if !(50..=3_600_000).contains(&step_timeout_ms) {
            return Err(
                "model step timeout must be between 50 and 3600000 milliseconds".to_string(),
            );
        }
        self.step_timeout = Duration::from_millis(step_timeout_ms);
        Ok(self)
    }

    pub(crate) fn owner_user_id(&self) -> &str {
        &self.owner_user_id
    }

    /// Claims and executes at most one durable step. The caller owns wakeups
    /// and retry timers, so an idle Host does not create polling receipts.
    pub async fn run_once(&self) -> Result<SchedulerTick, LocalAgentSchedulerError> {
        self.run_once_with_claim_notification(|| {}).await
    }

    pub(crate) async fn run_once_with_claim_notification(
        &self,
        on_claim_committed: impl FnOnce() + Send,
    ) -> Result<SchedulerTick, LocalAgentSchedulerError> {
        self.runtime
            .start_next_task_run(&self.owner_user_id)
            .await?;
        let claim_result = self
            .runtime
            .try_handle_ephemeral(envelope(
                HostCommand::ClaimNextRun(ClaimNextRunCommand {
                    owner_user_id: self.owner_user_id.clone(),
                    worker_id: self.worker_id.clone(),
                    lease_duration_ms: self.lease_duration_ms,
                }),
                "scheduler-claim",
            ))
            .await?;
        let claim = match claim_result {
            HostResult::Claim { claim: Some(claim) } => claim,
            HostResult::Claim { claim: None } => return Ok(SchedulerTick::Idle),
            _ => return Err(LocalAgentSchedulerError::UnexpectedResult("claim")),
        };
        // ClaimNextRun may commit a user-visible Task start before model I/O.
        on_claim_committed();
        let _activity = self.work_activity.begin();
        let heartbeat_interval = claim_heartbeat_interval(self.lease_duration_ms);
        let keep_claim = async {
            loop {
                tokio::time::sleep(heartbeat_interval).await;
                if !self.renew_model_claim(&claim, "heartbeat").await? {
                    return Ok::<(), LocalAgentRuntimeError>(());
                }
            }
        };
        tokio::select! {
            biased;
            committed = self.execute_and_commit(&claim) => committed,
            lost = keep_claim => {
                lost?;
                self.current_run(&claim.run.run_id).await
            },
        }
    }

    async fn current_run(&self, run_id: &str) -> Result<SchedulerTick, LocalAgentSchedulerError> {
        let current = self
            .runtime
            .get_run_for_host_worker(run_id)
            .await?
            .ok_or_else(|| {
                LocalAgentRuntimeError::InvalidRunState(format!("Run disappeared: {run_id}"))
            })?;
        Ok(SchedulerTick::Committed(Box::new(current)))
    }

    async fn execute_and_commit(
        &self,
        claim: &LocalAgentRunClaim,
    ) -> Result<SchedulerTick, LocalAgentSchedulerError> {
        let (outcome, recovering_hook) =
            match self.runtime.load_model_step_for_host_worker(claim).await? {
                Some(SavedModelStep::ReadyToCommit(outcome)) => {
                    return self.commit_outcome(claim, outcome).await;
                }
                Some(SavedModelStep::CompletionHookPending(outcome)) => (outcome, true),
                Some(SavedModelStep::Outcome(outcome)) => (outcome, false),
                Some(SavedModelStep::Response(_) | SavedModelStep::ToolHooksPending(_)) | None => {
                    (self.execute_profile(claim).await?, false)
                }
            };
        if !self.renew_model_claim(claim, "after_model_step").await? {
            return self.current_run(&claim.run.run_id).await;
        }
        let saved = matches!(
            self.runtime.load_model_step_for_host_worker(claim).await?,
            Some(SavedModelStep::Outcome(_) | SavedModelStep::CompletionHookPending(_))
        );
        let outcome = match self.hook_coordinator.as_ref() {
            Some(hooks) if matches!(outcome, LocalAgentStepOutcome::Succeed { .. }) => {
                if saved && !recovering_hook {
                    self.runtime
                        .save_model_step_for_host_worker(
                            claim,
                            &SavedModelStep::CompletionHookPending(outcome.clone()),
                        )
                        .await?;
                }
                let result = if recovering_hook {
                    hooks
                        .gate_success_outcome_with_recovery(claim, outcome, true)
                        .await
                } else {
                    hooks.gate_success_outcome(claim, outcome).await
                };
                result.unwrap_or_else(|error| LocalAgentStepOutcome::NeedsReview {
                    reason: "trusted success Hook gate failed closed".to_string(),
                    detail: serde_json::json!({
                        "phase": "trusted_plugin_hook",
                        "error": error,
                    }),
                })
            }
            _ if recovering_hook => interrupted_hook_outcome(),
            _ => outcome,
        };
        if saved {
            self.runtime
                .save_model_step_for_host_worker(
                    claim,
                    &SavedModelStep::ReadyToCommit(outcome.clone()),
                )
                .await?;
        }
        self.commit_outcome(claim, outcome).await
    }

    async fn commit_outcome(
        &self,
        claim: &LocalAgentRunClaim,
        outcome: LocalAgentStepOutcome,
    ) -> Result<SchedulerTick, LocalAgentSchedulerError> {
        self.record_model_diagnostic(claim, "model_step_commit_started", serde_json::json!({}));
        let command = envelope(
            HostCommand::CommitStep(CommitStepCommand {
                owner_user_id: claim.run.owner_user_id.clone(),
                run_id: claim.run.run_id.clone(),
                claim_token: claim.claim_token.clone(),
                expected_version: claim.run.version,
                outcome,
            }),
            "scheduler-commit",
        );
        let result = match self.runtime.try_handle_ephemeral(command.clone()).await {
            Err(LocalAgentRuntimeError::Storage(ClientStorageError::WriteUnavailable(_))) => {
                self.runtime.try_handle_ephemeral(command).await
            }
            result => result,
        };
        match result {
            Ok(HostResult::Run { run }) => Ok(SchedulerTick::Committed(Box::new(run))),
            Ok(_) => Err(LocalAgentSchedulerError::UnexpectedResult("commit")),
            Err(error) => {
                if self.runtime.has_model_commit_for_host_worker(claim).await? {
                    return self.current_run(&claim.run.run_id).await;
                }
                Err(error.into())
            }
        }
    }

    async fn execute_profile(
        &self,
        claim: &LocalAgentRunClaim,
    ) -> Result<LocalAgentStepOutcome, LocalAgentRuntimeError> {
        let Some(profile) = self.profiles.profile_for(&claim.run.profile_key) else {
            return Ok(LocalAgentStepOutcome::NeedsReview {
                reason: "Local Agent profile is not registered".into(),
                detail: serde_json::json!({"profile_key": claim.run.profile_key}),
            });
        };
        let result = tokio::time::timeout(self.step_timeout, profile.execute_step(claim)).await;
        let error = match result {
            Ok(Ok(outcome)) => return Ok(outcome),
            Ok(Err(error)) => Some(error),
            Err(_) => None,
        };
        match self.runtime.load_model_step_for_host_worker(claim).await? {
            Some(SavedModelStep::Outcome(outcome) | SavedModelStep::ReadyToCommit(outcome)) => {
                return Ok(outcome);
            }
            Some(_) => {
                // Recovery resumes the persisted response and consults the Hook journal.
                return Err(LocalAgentRuntimeError::InvalidRunState(
                    error.unwrap_or_else(|| {
                        "The model response was saved before the step timed out".into()
                    }),
                ));
            }
            None => {}
        }
        if let Some(error) = error {
            return Ok(LocalAgentStepOutcome::NeedsReview {
                reason: "Local Agent profile step failed".into(),
                detail: serde_json::json!({"error": error}),
            });
        }
        let attempt = claim.run.model_attempt;
        let limit = self
            .runtime
            .model_attempt_limit_for_host_worker(claim)
            .await?
            .unwrap_or(3);
        let timeout_ms = self.step_timeout.as_millis() as u64;
        self.record_model_diagnostic(
            claim,
            "step_timeout",
            serde_json::json!({"step_timeout_ms": timeout_ms}),
        );
        Ok(if attempt < limit {
            LocalAgentStepOutcome::Retry {
                resume_at_unix_ms: chrono::Utc::now().timestamp_millis() + 1_000,
                next_model_attempt: attempt + 1,
                reason: "model_step_timeout".to_string(),
            }
        } else {
            LocalAgentStepOutcome::Fail {
                error: "model_step_timeout".to_string(),
                detail: serde_json::json!({"attempt": attempt, "timeout_ms": timeout_ms}),
            }
        })
    }

    async fn renew_model_claim(
        &self,
        claim: &LocalAgentRunClaim,
        trigger: &str,
    ) -> Result<bool, LocalAgentRuntimeError> {
        let started_at = Instant::now();
        let renewed = self
            .runtime
            .renew_run_claim(
                &self.owner_user_id,
                &claim.run.run_id,
                &claim.claim_token,
                claim.run.version,
                self.lease_duration_ms,
            )
            .await;
        let elapsed_ms = started_at.elapsed().as_millis() as u64;
        match &renewed {
            Ok(true) => {
                self.record_model_diagnostic(claim, "model_claim_renewed", serde_json::json!({
                    "trigger": trigger,
                    "renewal_elapsed_ms": elapsed_ms,
                    "lease_duration_ms": self.lease_duration_ms,
                }));
            }
            Ok(false) => eprintln!(
                "Local Agent model claim renewal rejected run_id={} run_version={} trigger={trigger} elapsed_ms={elapsed_ms}",
                claim.run.run_id, claim.run.version
            ),
            Err(error) => eprintln!(
                "Local Agent model claim renewal failed run_id={} run_version={} trigger={trigger} elapsed_ms={elapsed_ms}: {error}",
                claim.run.run_id, claim.run.version
            ),
        }
        renewed
    }

    fn record_model_diagnostic(
        &self,
        claim: &LocalAgentRunClaim,
        phase: &str,
        diagnostic: serde_json::Value,
    ) {
        self.runtime.queue_model_transport_for_host_worker(
            claim.into(),
            serde_json::json!({"phase": phase, "diagnostic": diagnostic}),
            chrono::Utc::now().timestamp_millis(),
        );
    }
}

fn interrupted_hook_outcome() -> LocalAgentStepOutcome {
    LocalAgentStepOutcome::NeedsReview {
        reason: "已保存模型结果，Hook 执行结果需要确认。".into(),
        detail: serde_json::json!({
            "phase": "trusted_plugin_hook",
            "reason_code": "hook_result_unconfirmed",
        }),
    }
}

fn claim_heartbeat_interval(lease_duration_ms: u64) -> Duration {
    Duration::from_millis((lease_duration_ms / 3).max(250))
}

fn envelope(command: HostCommand, prefix: &str) -> HostRequestEnvelope {
    HostRequestEnvelope {
        protocol_version: LOCAL_AGENT_PROTOCOL_VERSION,
        command_id: format!("{prefix}-{}", Uuid::new_v4()),
        command,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use async_trait::async_trait;
    use chatos_ai_runtime::{MemoryRecordWriter, SaveRecordInput};
    use chatos_client_storage::SqliteClientStorage;
    use chatos_local_agent_ports::{LocalAgentRunStore, LocalMemoryOutboxStore};
    use chatos_local_agent_protocol::{
        CreateConversationCommand, CreateRunCommand, CreateTaskGraphCommand, GetTaskGraphCommand,
        GuideConversationTurnCommand, LocalAgentRunClaim, LocalAgentRunStatus,
        LocalConversationResourceBinding, LocalConversationResourceKind, LocalTaskSpec,
        LocalTaskStatus, StartConversationTurnCommand,
    };
    use chatos_local_agent_runtime::LocalAgentProfile;

    struct SuccessProfile;

    #[async_trait]
    impl LocalAgentProfile for SuccessProfile {
        async fn execute_step(
            &self,
            claim: &LocalAgentRunClaim,
        ) -> Result<LocalAgentStepOutcome, String> {
            Ok(LocalAgentStepOutcome::Succeed {
                output: serde_json::json!({"run_id": claim.run.run_id}),
            })
        }
    }

    struct DelayedSuccessProfile;

    #[async_trait]
    impl LocalAgentProfile for DelayedSuccessProfile {
        async fn execute_step(
            &self,
            claim: &LocalAgentRunClaim,
        ) -> Result<LocalAgentStepOutcome, String> {
            tokio::time::sleep(Duration::from_millis(1_300)).await;
            Ok(LocalAgentStepOutcome::Succeed {
                output: serde_json::json!({"run_id": claim.run.run_id}),
            })
        }
    }

    struct NeverCompletesProfile;

    #[async_trait]
    impl LocalAgentProfile for NeverCompletesProfile {
        async fn execute_step(
            &self,
            _claim: &LocalAgentRunClaim,
        ) -> Result<LocalAgentStepOutcome, String> {
            std::future::pending().await
        }
    }

    struct GuidanceProfile {
        runtime: Arc<LocalAgentRuntime>,
        memory: crate::LocalMemoryOutboxWriter,
    }

    #[async_trait]
    impl LocalAgentProfile for GuidanceProfile {
        async fn execute_step(
            &self,
            claim: &LocalAgentRunClaim,
        ) -> Result<LocalAgentStepOutcome, String> {
            let record = SaveRecordInput::assistant_message(
                "conversation-guided-scheduler",
                if claim.run.continuation_input.is_some() {
                    "guided"
                } else {
                    "stale"
                },
            )
            .with_message_id(format!(
                "{}:assistant:{}",
                claim.run.run_id, claim.run.iteration
            ))
            .with_metadata(serde_json::json!({
                "tenant_id": "user-1",
                "local_agent_step_claim": {
                    "run_id": claim.run.run_id,
                    "claim_token": claim.claim_token,
                    "version": claim.run.version,
                },
            }));
            self.memory.save_record(record.clone()).await?;
            if claim.run.continuation_input.is_some() {
                return Ok(LocalAgentStepOutcome::Succeed {
                    output: serde_json::json!({"answer": "guided"}),
                });
            }
            self.runtime
                .try_handle(envelope(
                    HostCommand::GuideConversationTurn(GuideConversationTurnCommand {
                        owner_user_id: "user-1".to_string(),
                        conversation_id: "conversation-guided-scheduler".to_string(),
                        expected_conversation_version: 2,
                        turn_id: "turn-guided-scheduler".to_string(),
                        expected_run_version: Some(claim.run.version),
                        message_id: "message-guided-scheduler-2".to_string(),
                        message: "change direction".to_string(),
                        message_metadata: serde_json::json!({}),
                        attachments: Vec::new(),
                    }),
                    "guide-active-step",
                ))
                .await
                .map_err(|error| error.to_string())?;
            // A model reply arriving after invalidation must also be fenced out.
            self.memory.save_record(record).await?;
            Ok(LocalAgentStepOutcome::Succeed {
                output: serde_json::json!({"answer": "stale"}),
            })
        }
    }

    #[tokio::test]
    async fn scheduler_executes_one_registered_profile_step() {
        let storage = Arc::new(
            SqliteClientStorage::connect_memory()
                .await
                .expect("storage"),
        );
        let runtime = Arc::new(LocalAgentRuntime::new(storage));
        runtime.initialize("user-1").await.expect("initialize");
        runtime
            .try_handle(envelope(
                HostCommand::CreateRun(CreateRunCommand {
                    run_id: "run-scheduler".to_string(),
                    owner_user_id: "user-1".to_string(),
                    owner_entity_type: "conversation".to_string(),
                    owner_entity_id: "conversation-1".to_string(),
                    profile_key: "test_success".to_string(),
                    model_config_ref: "model-1".to_string(),
                    model_config_revision: "revision-1".to_string(),
                    capability_policy_revision: "policy-1".to_string(),
                    input: serde_json::json!({"message": "hello"}),
                    max_iterations: 4,
                }),
                "create",
            ))
            .await
            .expect("create run");
        let mut profiles = LocalAgentProfileRegistry::new();
        profiles
            .register("test_success", SuccessProfile)
            .expect("profile");
        let scheduler =
            LocalAgentScheduler::new(runtime, profiles, "user-1", "worker-1").expect("scheduler");

        let tick = scheduler.run_once().await.expect("run once");
        let SchedulerTick::Committed(run) = tick else {
            panic!("expected committed run")
        };
        assert_eq!(run.status, LocalAgentRunStatus::Succeeded);
        assert_eq!(run.version, 3);
        assert_eq!(
            scheduler.run_once().await.expect("idle"),
            SchedulerTick::Idle
        );
    }

    #[tokio::test]
    async fn scheduler_renews_claim_during_long_model_step() {
        let storage = Arc::new(
            SqliteClientStorage::connect_memory()
                .await
                .expect("storage"),
        );
        let runtime = Arc::new(LocalAgentRuntime::new(storage.clone()));
        runtime.initialize("user-1").await.expect("initialize");
        runtime
            .try_handle(envelope(
                HostCommand::CreateRun(CreateRunCommand {
                    run_id: "run-scheduler-heartbeat".to_string(),
                    owner_user_id: "user-1".to_string(),
                    owner_entity_type: "conversation".to_string(),
                    owner_entity_id: "conversation-1".to_string(),
                    profile_key: "delayed_success".to_string(),
                    model_config_ref: "model-1".to_string(),
                    model_config_revision: "revision-1".to_string(),
                    capability_policy_revision: "policy-1".to_string(),
                    input: serde_json::json!({"message": "hello"}),
                    max_iterations: 4,
                }),
                "create-heartbeat",
            ))
            .await
            .expect("create run");
        let mut profiles = LocalAgentProfileRegistry::new();
        profiles
            .register("delayed_success", DelayedSuccessProfile)
            .expect("profile");
        let scheduler = LocalAgentScheduler::new(runtime, profiles, "user-1", "worker-1")
            .expect("scheduler")
            .with_lease_duration_ms(1_000)
            .expect("short lease");

        let SchedulerTick::Committed(run) = scheduler.run_once().await.expect("long step") else {
            panic!("expected committed run")
        };
        assert_eq!(run.status, LocalAgentRunStatus::Succeeded);
        let events = storage
            .list_events(0, 100, Some(&run.run_id))
            .await
            .expect("events");
        assert!(events
            .iter()
            .any(|event| event.event_type == "model_step_diagnostic"
                && event.payload["phase"] == "model_claim_renewed"
                && event.payload["diagnostic"]["trigger"] == "heartbeat"));
        assert!(events
            .iter()
            .any(|event| event.event_type == "model_step_diagnostic"
                && event.payload["phase"] == "model_step_commit_started"));
    }

    #[tokio::test]
    async fn scheduler_times_out_and_stops_after_two_retries() {
        let storage = Arc::new(
            SqliteClientStorage::connect_memory()
                .await
                .expect("storage"),
        );
        let runtime = Arc::new(LocalAgentRuntime::new(storage));
        runtime.initialize("user-1").await.expect("initialize");
        runtime
            .try_handle(envelope(
                HostCommand::CreateRun(CreateRunCommand {
                    run_id: "run-scheduler-timeout".to_string(),
                    owner_user_id: "user-1".to_string(),
                    owner_entity_type: "conversation".to_string(),
                    owner_entity_id: "conversation-1".to_string(),
                    profile_key: "never_completes".to_string(),
                    model_config_ref: "model-1".to_string(),
                    model_config_revision: "revision-1".to_string(),
                    capability_policy_revision: "policy-1".to_string(),
                    input: serde_json::json!({"message": "hello"}),
                    max_iterations: 4,
                }),
                "create-timeout",
            ))
            .await
            .expect("create run");
        let mut profiles = LocalAgentProfileRegistry::new();
        profiles
            .register("never_completes", NeverCompletesProfile)
            .expect("profile");
        let scheduler = LocalAgentScheduler::new(runtime, profiles, "user-1", "worker-1")
            .expect("scheduler")
            .with_step_timeout_ms(50)
            .expect("short timeout");

        for expected_attempt in [2, 3] {
            let SchedulerTick::Committed(run) = scheduler.run_once().await.expect("timeout retry")
            else {
                panic!("expected committed retry")
            };
            assert_eq!(run.status, LocalAgentRunStatus::RetryScheduled);
            assert_eq!(run.model_attempt, expected_attempt);
            tokio::time::sleep(Duration::from_millis(1_050)).await;
        }

        let SchedulerTick::Committed(run) = scheduler.run_once().await.expect("timeout failure")
        else {
            panic!("expected committed failure")
        };
        assert_eq!(run.status, LocalAgentRunStatus::Failed);
        assert_eq!(
            run.terminal_outcome
                .as_ref()
                .and_then(|value| value["error"].as_str()),
            Some("model_step_timeout")
        );
        assert_eq!(
            run.terminal_outcome.as_ref().unwrap()["detail"]["attempt"],
            3
        );
    }

    #[tokio::test]
    async fn scheduler_reconciles_a_model_claim_superseded_by_guidance() {
        let storage = Arc::new(
            SqliteClientStorage::connect_memory()
                .await
                .expect("storage"),
        );
        let runtime = Arc::new(LocalAgentRuntime::new(storage.clone()));
        runtime.initialize("user-1").await.expect("initialize");
        runtime
            .try_handle(envelope(
                HostCommand::CreateConversation(CreateConversationCommand {
                    conversation_id: "conversation-guided-scheduler".to_string(),
                    owner_user_id: "user-1".to_string(),
                    title: "Guided scheduler".to_string(),
                    resource: Some(LocalConversationResourceBinding {
                        kind: LocalConversationResourceKind::Contact,
                        resource_id: "jiguli".to_string(),
                    }),
                }),
                "create-guided-conversation",
            ))
            .await
            .expect("create conversation");
        runtime
            .try_handle(envelope(
                HostCommand::StartConversationTurn(StartConversationTurnCommand {
                    owner_user_id: "user-1".to_string(),
                    conversation_id: "conversation-guided-scheduler".to_string(),
                    expected_conversation_version: 1,
                    conversation_if_missing: None,
                    turn_id: "turn-guided-scheduler".to_string(),
                    message_id: "message-guided-scheduler-1".to_string(),
                    run_id: "run-guided-scheduler".to_string(),
                    message: "start".to_string(),
                    message_metadata: serde_json::json!({
                        "agent_id": "jiguli",
                        "agent_name": "叽咕狸",
                    }),
                    attachments: Vec::new(),
                    model_config_ref: "model-1".to_string(),
                    model_config_revision: "revision-1".to_string(),
                    capability_policy_revision: "policy-1".to_string(),
                    max_iterations: 4,
                }),
                "start-guided-turn",
            ))
            .await
            .expect("start Turn");
        let mut profiles = LocalAgentProfileRegistry::new();
        profiles
            .register(
                "main_chat",
                GuidanceProfile {
                    runtime: Arc::clone(&runtime),
                    memory: crate::LocalMemoryOutboxWriter::new(storage.clone(), "chatos").unwrap(),
                },
            )
            .expect("profile");
        let scheduler =
            LocalAgentScheduler::new(runtime, profiles, "user-1", "worker-1").expect("scheduler");

        let SchedulerTick::Committed(interrupted) = scheduler.run_once().await.expect("interrupt")
        else {
            panic!("expected interrupted claim reconciliation")
        };
        assert_eq!(interrupted.status, LocalAgentRunStatus::ContinuationReady);
        let now = chrono::Utc::now().timestamp_millis();
        assert!(storage
            .claim_next_memory_record("user-1", "sync", now, now + 10_000)
            .await
            .unwrap()
            .is_none());
        let SchedulerTick::Committed(completed) = scheduler.run_once().await.expect("complete")
        else {
            panic!("expected guided completion")
        };
        assert_eq!(completed.status, LocalAgentRunStatus::Succeeded);
        assert_eq!(
            completed.terminal_outcome,
            Some(serde_json::json!({"answer": "guided"}))
        );
        let now = chrono::Utc::now().timestamp_millis();
        let memory = storage
            .claim_next_memory_record("user-1", "sync", now, now + 10_000)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(memory.payload["content"], "guided");
        assert!(memory.payload["metadata"]
            .get("local_agent_step_claim")
            .is_none());
    }

    #[tokio::test]
    async fn scheduler_materializes_and_completes_a_ready_task() {
        let storage = Arc::new(
            SqliteClientStorage::connect_memory()
                .await
                .expect("storage"),
        );
        let runtime = Arc::new(LocalAgentRuntime::new(storage));
        runtime.initialize("user-1").await.expect("initialize");
        runtime
            .try_handle(envelope(
                HostCommand::CreateTaskGraph(CreateTaskGraphCommand {
                    graph_id: "graph-scheduler".to_string(),
                    owner_user_id: "user-1".to_string(),
                    source_entity_type: "conversation".to_string(),
                    source_entity_id: "conversation-1".to_string(),
                    tasks: vec![LocalTaskSpec {
                        task_id: "task-scheduler".to_string(),
                        title: "Scheduled task".to_string(),
                        profile_key: "test_success".to_string(),
                        model_config_ref: "model-1".to_string(),
                        model_config_revision: "revision-1".to_string(),
                        capability_policy_revision: "policy-1".to_string(),
                        input: serde_json::json!({"message": "hello"}),
                        max_iterations: 4,
                    }],
                    dependencies: Vec::new(),
                }),
                "create-task-graph",
            ))
            .await
            .expect("create graph");
        let mut profiles = LocalAgentProfileRegistry::new();
        profiles
            .register("test_success", SuccessProfile)
            .expect("profile");
        let scheduler =
            LocalAgentScheduler::new(Arc::clone(&runtime), profiles, "user-1", "worker-1")
                .expect("scheduler");

        assert!(matches!(
            scheduler.run_once().await.expect("run task"),
            SchedulerTick::Committed(_)
        ));
        let graph = runtime
            .try_handle(envelope(
                HostCommand::GetTaskGraph(GetTaskGraphCommand {
                    owner_user_id: "user-1".to_string(),
                    graph_id: "graph-scheduler".to_string(),
                }),
                "get-task-graph",
            ))
            .await
            .expect("get graph");
        let HostResult::TaskGraph { graph } = graph else {
            panic!("expected task graph")
        };
        assert_eq!(graph.tasks[0].status, LocalTaskStatus::Succeeded);
        assert!(graph.tasks[0].active_run_id.is_none());
    }
}
