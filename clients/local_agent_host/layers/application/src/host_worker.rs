// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use crate::{LocalAgentRuntime, LocalAgentRuntimeError};
use chatos_local_agent_ports::IdempotentCommand;
use chatos_local_agent_protocol::{
    LocalAgentRunClaim, LocalAgentRunRecord, LocalAgentToolInvocationRecord,
};
use serde_json::Value;

impl LocalAgentRuntime {
    #[doc(hidden)]
    pub fn watch_model_transport_for_host_worker(&self) -> tokio::sync::watch::Receiver<()> {
        self.model_transport_activity.subscribe()
    }

    #[doc(hidden)]
    pub async fn record_model_transport_phase_for_host_worker(
        &self,
        claim: &LocalAgentRunClaim,
        mut phase: Value,
        observed_at_unix_ms: i64,
    ) -> Result<(), LocalAgentRuntimeError> {
        phase["iteration"] = claim.run.iteration.into();
        phase["model_attempt"] = claim.run.model_attempt.into();
        phase["run_version"] = claim.run.version.into();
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
