// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use chatos_local_agent_protocol::{LocalTaskWriteLockBlocker, StartTaskWithoutTerminalCommand};
use std::collections::HashMap;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LocalTaskListFilter {
    Status(LocalTaskStatus),
    Ready,
    Queued,
    Never,
}

/// Use the Task's current criteria and plugin configuration with the selected Run.
pub struct TaskRunEvidenceSource {
    pub queued_context_revision: Option<i64>,
    pub claimed_context_revision: Option<i64>,
    pub task_id: String,
    pub task_input: Value,
    pub status: LocalAgentRunStatus,
    pub terminal_outcome: Option<Value>,
    /// Read-only summary when the final batch closed the Run directly.
    pub terminal_batch: Option<LocalAgentEventRecord>,
}

#[async_trait]
pub trait LocalDeliveryStore: Send + Sync {
    async fn batch_direct_activity(
        &self,
        query: &chatos_local_agent_protocol::BatchDirectActivityCommand,
    ) -> Result<Vec<chatos_local_agent_protocol::DirectActivity>, ClientStorageError>;
    async fn get_delivery_target(
        &self,
        query: &chatos_local_agent_protocol::DeliveryTarget,
    ) -> Result<chatos_local_agent_protocol::DeliverySnapshot, ClientStorageError>;
    async fn request_task_change(
        &self,
        query: &chatos_local_agent_protocol::RequestTaskChangeCommand,
        command: &IdempotentCommand,
        now: i64,
    ) -> Result<chatos_local_agent_protocol::DeliverySnapshot, ClientStorageError>;
    async fn list_project_deliveries(
        &self,
        query: &chatos_local_agent_protocol::ListProjectDeliveriesCommand,
    ) -> Result<chatos_local_agent_protocol::ProjectDeliveryPage, ClientStorageError>;
    async fn locate_task_message(
        &self,
        query: &chatos_local_agent_protocol::LocateTaskMessageCommand,
    ) -> Result<chatos_local_agent_protocol::TaskMessageLocation, ClientStorageError>;
    async fn list_task_reviews(
        &self,
        query: &chatos_local_agent_protocol::ListTaskReviewsCommand,
    ) -> Result<chatos_local_agent_protocol::TaskReviewPage, ClientStorageError>;
    async fn review_task_delivery(
        &self,
        command: &IdempotentCommand,
        review: &chatos_local_agent_protocol::ReviewTaskDeliveryCommand,
        now: i64,
    ) -> Result<chatos_local_agent_protocol::TaskReview, ClientStorageError>;
}

#[async_trait]
pub trait LocalAgentTaskStore: LocalDeliveryStore + Send + Sync {
    async fn task_run_evidence_source(
        &self,
        owner_user_id: &str,
        run_id: &str,
    ) -> Result<Option<TaskRunEvidenceSource>, ClientStorageError>;

    async fn resolve_task_followup(
        &self,
        command: &IdempotentCommand,
        review: &chatos_local_agent_protocol::ResolveTaskFollowupCommand,
        now_unix_ms: i64,
    ) -> Result<Value, ClientStorageError>;

    async fn create_task_graph(
        &self,
        command: &IdempotentCommand,
        graph: &CreateTaskGraphCommand,
        now_unix_ms: i64,
    ) -> Result<LocalTaskGraph, ClientStorageError>;

    /// Return (turn ID, has unfinished tasks) for visible graphs without loading Tasks or Runs.
    async fn task_graph_presence(
        &self,
        owner_user_id: &str,
        conversation_id: &str,
        turn_ids: &[&str],
    ) -> Result<Vec<(String, bool)>, ClientStorageError>;

    /// Resolve one breadth of the graph under the same scope as get_task_for_conversation.
    /// For each visible Task, return its graph-local prerequisite IDs in stable order.
    async fn message_graph_prerequisites(
        &self,
        owner_user_id: &str,
        conversation_id: &str,
        task_ids: &[String],
    ) -> Result<Vec<(LocalTaskRecord, Vec<String>)>, ClientStorageError>;

    async fn get_task_graph(
        &self,
        owner_user_id: &str,
        graph_id: &str,
    ) -> Result<Option<LocalTaskGraph>, ClientStorageError>;

    async fn get_task_graph_for_task(
        &self,
        owner_user_id: &str,
        task_id: &str,
    ) -> Result<Option<LocalTaskGraph>, ClientStorageError>;

    async fn list_task_graphs(
        &self,
        owner_user_id: &str,
        scope: LocalTaskGraphListScope,
        project_id: Option<&str>,
        source_entity_type: Option<&str>,
        source_entity_id: Option<&str>,
        before_updated_at_unix_ms: Option<i64>,
        before_graph_id: Option<&str>,
        limit: u32,
    ) -> Result<LocalTaskGraphPage, ClientStorageError>;

    async fn list_task_runs(
        &self,
        owner_user_id: &str,
        task_id: &str,
        limit: u32,
    ) -> Result<Vec<LocalAgentRunRecord>, ClientStorageError>;

    /// Returns at most one newest Run presentation for each requested Task. Implementations must
    /// neither sort nor return full Run input, checkpoint, continuation, Tool batch, or claim data.
    /// Terminal presentation text is bounded because this snapshot shares the multiplexed IPC
    /// transport with unrelated conversations.
    async fn latest_task_runs(
        &self,
        owner_user_id: &str,
        task_ids: &[String],
    ) -> Result<Vec<LocalMessageTaskGraphRunSummary>, ClientStorageError>;

    async fn task_write_lock_blockers(
        &self,
        owner_user_id: &str,
        ready_task_ids: &[String],
        now_unix_ms: i64,
    ) -> Result<HashMap<String, LocalTaskWriteLockBlocker>, ClientStorageError>;

    async fn list_tasks_for_conversation(
        &self,
        owner_user_id: &str,
        conversation_id: &str,
        status: Option<LocalTaskListFilter>,
        keyword: Option<&str>,
        tag: Option<&str>,
        scheduled_only: Option<bool>,
        parent_task_id: Option<&str>,
        source_run_id: Option<&str>,
        limit: u32,
        offset: u32,
    ) -> Result<Vec<LocalTaskRecord>, ClientStorageError>;

    async fn get_task_for_conversation(
        &self,
        owner_user_id: &str,
        conversation_id: &str,
        task_id: &str,
    ) -> Result<Option<LocalTaskRecord>, ClientStorageError>;

    async fn start_next_task_run(
        &self,
        owner_user_id: &str,
        run_id: &str,
        event_id: &str,
        now_unix_ms: i64,
    ) -> Result<Option<LocalAgentRunRecord>, ClientStorageError>;

    async fn start_next_task_run_for_graph(
        &self,
        owner_user_id: &str,
        graph_id: &str,
        run_id: &str,
        event_id: &str,
        now_unix_ms: i64,
    ) -> Result<Option<LocalAgentRunRecord>, ClientStorageError>;

    #[allow(clippy::too_many_arguments)]
    async fn cancel_task(
        &self,
        command: &IdempotentCommand,
        owner_user_id: &str,
        task_id: &str,
        expected_version: Option<u64>,
        reason: &str,
        replacement_task_ids: &[String],
        run_event_id: &str,
        now_unix_ms: i64,
    ) -> Result<LocalTaskGraph, ClientStorageError>;

    async fn remove_task_terminal(
        &self,
        command: &IdempotentCommand,
        start: &StartTaskWithoutTerminalCommand,
        now_unix_ms: i64,
    ) -> Result<LocalTaskGraph, ClientStorageError>;

    async fn guide_task(
        &self,
        command: &IdempotentCommand,
        update: &chatos_local_agent_protocol::GuideTaskCommand,
        now_unix_ms: i64,
    ) -> Result<LocalTaskGraph, ClientStorageError>;

    #[allow(clippy::too_many_arguments)]
    async fn retry_task(
        &self,
        command: &IdempotentCommand,
        owner_user_id: &str,
        task_id: &str,
        expected_version: u64,
        retry_instruction: Option<&str>,
        coordinator_run_id: Option<&str>,
        now_unix_ms: i64,
    ) -> Result<LocalTaskGraph, ClientStorageError> {
        self.retry_task_command(
            command,
            &chatos_local_agent_protocol::RetryTaskCommand {
                owner_user_id: owner_user_id.into(),
                task_id: task_id.into(),
                expected_version,
                retry_instruction: retry_instruction.map(str::to_owned),
                coordinator_run_id: coordinator_run_id.map(str::to_owned),
                resume_message: None,
            },
            now_unix_ms,
        )
        .await
    }

    async fn retry_task_command(
        &self,
        command: &IdempotentCommand,
        retry: &chatos_local_agent_protocol::RetryTaskCommand,
        now_unix_ms: i64,
    ) -> Result<LocalTaskGraph, ClientStorageError>;

    #[allow(clippy::too_many_arguments)]
    async fn restart_task(
        &self,
        command: &IdempotentCommand,
        owner_user_id: &str,
        task_id: &str,
        expected_version: u64,
        reason: &str,
        run_event_prefix: &str,
        now_unix_ms: i64,
    ) -> Result<LocalTaskGraph, ClientStorageError>;
}
