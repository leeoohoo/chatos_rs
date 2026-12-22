// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use crate::{LocalAgentRuntime, LocalAgentRuntimeError};
use chatos_local_agent_ports::{ClientStorageError, IdempotentCommand, ModelTransportClaim};
pub use chatos_local_agent_protocol::SavedModelStep;
use chatos_local_agent_protocol::{
    LocalAgentRunClaim, LocalAgentRunRecord, LocalAgentToolClaim, LocalAgentToolInvocationRecord,
    LocalAgentToolOutcome,
};
use serde_json::Value;
use std::sync::Arc;

pub(super) struct ModelTransportEvent {
    claim: ModelTransportClaim,
    phase: Value,
    observed_at: i64,
}

pub(super) fn model_commit_event_id(run_id: &str, version: u64) -> String {
    format!("model-commit:{run_id}:{version}")
}

pub(super) fn tool_commit_event_id(invocation_id: &str, version: u64) -> String {
    format!("tool-commit:{invocation_id}:{version}")
}

impl LocalAgentRuntime {
    pub fn queue_model_transport_for_host_worker(
        self: &Arc<Self>,
        claim: ModelTransportClaim,
        phase: Value,
        observed_at: i64,
    ) {
        let sender = self.model_transport_queue.get_or_init(|| {
            // The Host admits at most 16 concurrent steps. Keep telemetry bounded
            // across the whole Host, including while PostgreSQL is busy.
            let (send, mut receive) = tokio::sync::mpsc::channel::<ModelTransportEvent>(16 * 16);
            let runtime = Arc::downgrade(self);
            tokio::spawn(async move {
                while let Some(event) = receive.recv().await {
                    let Some(runtime) = runtime.upgrade() else {
                        break;
                    };
                    if let Err(error) = runtime
                        .record_model_transport_phase_for_host_worker(
                            &event.claim,
                            event.phase,
                            event.observed_at,
                        )
                        .await
                    {
                        eprintln!("Local Agent model telemetry write failed: {error}");
                    }
                }
            });
            send
        });
        let _ = sender.try_send(ModelTransportEvent {
            claim,
            phase,
            observed_at,
        });
    }

    pub async fn register_model_dispatch_for_host_worker(
        &self,
        claim: &LocalAgentRunClaim,
        attempt_limit: u32,
    ) -> Result<bool, LocalAgentRuntimeError> {
        let attempt = || async {
            Ok::<_, LocalAgentRuntimeError>(
                self.store
                    .register_model_dispatch(claim, attempt_limit, self.now()?)
                    .await?,
            )
        };
        let admitted = match attempt().await {
            Err(LocalAgentRuntimeError::Storage(ClientStorageError::WriteUnavailable(_))) => {
                attempt().await?
            }
            result => result?,
        };
        if admitted {
            self.model_transport_activity.send_replace(());
        }
        Ok(admitted)
    }

    pub async fn save_model_step_for_host_worker(
        &self,
        claim: &LocalAgentRunClaim,
        step: &SavedModelStep,
    ) -> Result<(), LocalAgentRuntimeError> {
        let received_response = matches!(step, SavedModelStep::Response(_));
        let step = serde_json::to_value(step)
            .map_err(chatos_local_agent_ports::ClientStorageError::from)?;
        let result = self.store.save_model_step(claim, &step, self.now()?).await;
        if matches!(result, Err(ClientStorageError::WriteUnavailable(_))) {
            self.store
                .save_model_step(claim, &step, self.now()?)
                .await?;
        } else {
            result?;
        }
        if received_response {
            self.model_transport_activity.send_replace(());
        }
        Ok(())
    }

    pub async fn load_model_step_for_host_worker(
        &self,
        claim: &LocalAgentRunClaim,
    ) -> Result<Option<SavedModelStep>, LocalAgentRuntimeError> {
        Ok(self
            .store
            .load_model_step(claim)
            .await?
            .map(serde_json::from_value)
            .transpose()
            .map_err(chatos_local_agent_ports::ClientStorageError::from)?)
    }

    pub async fn has_model_commit_for_host_worker(
        &self,
        claim: &LocalAgentRunClaim,
    ) -> Result<bool, LocalAgentRuntimeError> {
        Ok(self
            .store
            .has_run_event(
                &claim.run.run_id,
                &model_commit_event_id(&claim.run.run_id, claim.run.version),
            )
            .await?)
    }

    pub async fn model_attempt_limit_for_host_worker(
        &self,
        claim: &LocalAgentRunClaim,
    ) -> Result<Option<u32>, LocalAgentRuntimeError> {
        Ok(self.store.model_attempt_limit(claim).await?)
    }

    pub async fn has_tool_commit_for_host_worker(
        &self,
        invocation: &LocalAgentToolInvocationRecord,
    ) -> Result<bool, LocalAgentRuntimeError> {
        Ok(self
            .store
            .has_run_event(
                &invocation.run_id,
                &tool_commit_event_id(&invocation.invocation_id, invocation.version),
            )
            .await?)
    }

    pub async fn save_tool_outcome_for_host_worker(
        &self,
        claim: &LocalAgentToolClaim,
        outcome: &LocalAgentToolOutcome,
    ) -> Result<(), LocalAgentRuntimeError> {
        let result = self
            .store
            .save_tool_outcome(claim, outcome, self.now()?)
            .await;
        if matches!(result, Err(ClientStorageError::WriteUnavailable(_))) {
            self.store
                .save_tool_outcome(claim, outcome, self.now()?)
                .await?;
        } else {
            result?;
        }
        Ok(())
    }

    pub async fn load_tool_outcome_for_host_worker(
        &self,
        claim: &LocalAgentToolClaim,
    ) -> Result<Option<LocalAgentToolOutcome>, LocalAgentRuntimeError> {
        Ok(self.store.load_tool_outcome(claim).await?)
    }

    #[doc(hidden)]
    pub fn watch_model_transport_for_host_worker(&self) -> tokio::sync::watch::Receiver<()> {
        self.model_transport_activity.subscribe()
    }

    async fn record_model_transport_phase_for_host_worker(
        &self,
        claim: &ModelTransportClaim,
        mut phase: Value,
        observed_at_unix_ms: i64,
    ) -> Result<(), LocalAgentRuntimeError> {
        phase["iteration"] = claim.iteration.into();
        phase["model_attempt"] = claim.model_attempt.into();
        phase["run_version"] = claim.run_version.into();
        self.store
            .record_model_transport_phase(
                claim,
                &uuid::Uuid::new_v4().to_string(),
                &phase,
                observed_at_unix_ms,
            )
            .await?;
        self.model_transport_activity.send_replace(());
        Ok(())
    }

    /// Trusted workflow CAS used only by the Main Chat route tool after it has
    /// matched the current user quote to the exact Host-bound draft identity.
    #[doc(hidden)]
    pub async fn transition_requirement_workflow_for_host_worker(
        &self,
        idempotency: &IdempotentCommand,
        transition: &chatos_local_agent_protocol::TransitionRequirementWorkflowCommand,
    ) -> Result<Value, LocalAgentRuntimeError> {
        Ok(self
            .store
            .transition_requirement_workflow(idempotency, transition, self.now()?)
            .await?)
    }

    /// Trusted in-process worker lookup. Native callers must use the
    /// owner-scoped `get_run` IPC command instead.
    #[doc(hidden)]
    pub async fn get_run_for_host_worker(
        &self,
        run_id: &str,
    ) -> Result<Option<LocalAgentRunRecord>, LocalAgentRuntimeError> {
        Ok(self.store.get_run(run_id).await?)
    }

    /// Trusted in-process worker lookup used to keep Host-owned tool claims
    /// and commits off the native IPC surface.
    #[doc(hidden)]
    pub async fn get_tool_invocation_for_host_worker(
        &self,
        invocation_id: &str,
    ) -> Result<Option<LocalAgentToolInvocationRecord>, LocalAgentRuntimeError> {
        Ok(self.store.get_tool_invocation(invocation_id).await?)
    }

    /// Trusted owner/Run-scoped lookup for the Host-owned progressive result
    /// reader. This stays off the native IPC surface.
    #[doc(hidden)]
    pub async fn get_completed_tool_invocation_for_run_call_for_host_worker(
        &self,
        owner_user_id: &str,
        run_id: &str,
        call_id: &str,
    ) -> Result<Option<LocalAgentToolInvocationRecord>, LocalAgentRuntimeError> {
        Ok(self
            .store
            .get_completed_tool_invocation_for_run_call(owner_user_id, run_id, call_id)
            .await?)
    }

    #[doc(hidden)]
    pub async fn latest_equivalent_tool_invocation_for_host_worker(
        &self,
        owner_user_id: &str,
        run_id: &str,
        tool_name: &str,
        arguments: &Value,
        invalidate_after_side_effect: bool,
    ) -> Result<Option<LocalAgentToolInvocationRecord>, LocalAgentRuntimeError> {
        Ok(self
            .store
            .latest_equivalent_tool_invocation(
                owner_user_id,
                run_id,
                tool_name,
                arguments,
                invalidate_after_side_effect,
            )
            .await?)
    }

    #[doc(hidden)]
    pub async fn successful_tool_invocation_count_for_host_worker(
        &self,
        run_id: &str,
        tool_name: &str,
    ) -> Result<u64, LocalAgentRuntimeError> {
        Ok(self
            .store
            .successful_tool_invocation_count(run_id, tool_name)
            .await?)
    }

    #[doc(hidden)]
    pub async fn unresolved_tool_failure_count_for_host_worker(
        &self,
        run_id: &str,
        tool_name: &str,
        error: Option<&str>,
    ) -> Result<i64, LocalAgentRuntimeError> {
        Ok(self
            .store
            .unresolved_tool_failure_count(run_id, tool_name, error)
            .await?)
    }

    #[doc(hidden)]
    pub async fn successful_tool_invocations_for_run_for_host_worker(
        &self,
        owner_user_id: &str,
        run_id: &str,
        tool_name: &str,
    ) -> Result<Vec<LocalAgentToolInvocationRecord>, LocalAgentRuntimeError> {
        Ok(self
            .store
            .successful_tool_invocations_for_run(owner_user_id, run_id, tool_name)
            .await?)
    }
}
