// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{ClientStorageError, LocalAgentRuntime, LocalAgentRuntimeError};
use chatos_local_agent_domain::{
    task_evidence::TaskEvidence,
    task_presentation::{execution_error, needs_review_error},
};
use chatos_local_agent_protocol::{
    LocalAgentEventPayloadMode, LocalAgentRunStatus, LocalTaskRunEvidence,
};

impl LocalAgentRuntime {
    pub(super) async fn task_run_evidence(
        &self,
        owner: &str,
        run_id: &str,
    ) -> Result<LocalTaskRunEvidence, LocalAgentRuntimeError> {
        let run = self
            .store
            .task_run_evidence_source(owner, run_id)
            .await?
            .ok_or_else(|| ClientStorageError::NotFound(run_id.to_owned()))?;
        let disclosures = self.capability_disclosures_for_run(owner, run_id).await?;
        let mut evidence = TaskEvidence::new(run_id, &run.task_input, &disclosures);
        for kind in ["tool_batch_completed", "tool_batch_requested"] {
            let mut cursor = 0;
            // Keep the macOS limit of ten 500-event pages per type.
            for _ in 0..10 {
                let page = self
                    .store
                    .list_events_for_owner(
                        owner,
                        cursor,
                        500,
                        Some(run_id),
                        Some(kind),
                        false,
                        LocalAgentEventPayloadMode::Full,
                    )
                    .await?;
                evidence.observe(&page);
                let Some(next) = page.last().map(|e| e.cursor) else {
                    break;
                };
                if page.len() < 500 || next <= cursor {
                    break;
                }
                cursor = next;
            }
            if kind == "tool_batch_completed" {
                if let Some(batch) = &run.terminal_batch {
                    evidence.observe(std::slice::from_ref(batch));
                }
            }
        }
        let outcome = run.terminal_outcome.as_ref();
        let mut review_error = None;
        if run.status == LocalAgentRunStatus::NeedsReview
            && outcome.and_then(execution_error).is_none()
        {
            let mut events = Vec::new();
            for kind in ["run_needs_review", "tool_invocation_completed"] {
                events.extend(
                    self.store
                        .list_events_for_owner(
                            owner,
                            0,
                            20,
                            Some(run_id),
                            Some(kind),
                            true,
                            LocalAgentEventPayloadMode::Full,
                        )
                        .await?,
                );
            }
            review_error = needs_review_error(run_id, &events).map(str::to_owned);
        }
        let mut result = evidence.finish(&run.task_id, outcome, review_error);
        result.queued_context_revision = run.queued_context_revision;
        result.claimed_context_revision = run.claimed_context_revision;
        Ok(result)
    }
}
