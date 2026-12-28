use chatos_local_agent_domain::task_presentation::{
    execution_error, graph_refresh_policy, preferred_node, TaskDependencies,
};
use chatos_local_agent_protocol::{
    LocalAgentRunRecord, LocalMessageTaskGraph, LocalMessageTaskGraphEdge,
    LocalTaskGraphRefreshPolicy, LocalTaskRecord, LocalTaskWriteLockBlocker,
};
use serde::{Deserialize, Serialize};
use serde_json::Value;

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MessageTaskGraphInput {
    pub owner_user_id: String,
    pub conversation_id: String,
    pub turn_id: String,
    pub user_message_id: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskInspectorInput {
    #[serde(flatten)]
    pub lookup: MessageTaskGraphInput,
    pub task_id: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskMutationInput {
    pub owner_user_id: String,
    pub task_id: String,
    pub expected_version: u64,
    #[serde(default)]
    pub instruction: Option<String>,
    #[serde(default)]
    pub reason: Option<String>,
}

#[derive(Debug, Serialize)]
pub struct MessageTaskGraphProjection {
    pub preferred_task_id: Option<String>,
    pub has_active_tasks: bool,
    pub refresh_policy: LocalTaskGraphRefreshPolicy,
    pub root_task_ids: Vec<String>,
    pub nodes: Vec<MessageTaskGraphNodeProjection>,
    pub edges: Vec<LocalMessageTaskGraphEdge>,
    pub source_conversation_id: String,
    pub source_turn_id: String,
    pub source_user_message_id: Option<String>,
}

#[derive(Debug, Serialize)]
pub struct MessageTaskGraphNodeProjection {
    pub task: LocalTaskRecord,
    pub display_status: String,
    pub depth: u32,
    pub is_root: bool,
    pub is_current_message: bool,
}

impl MessageTaskGraphProjection {
    pub fn from_graph(graph: LocalMessageTaskGraph) -> Self {
        let dependencies = TaskDependencies::new(&graph.nodes, &graph.edges);
        let refresh_policy = graph
            .refresh_policy
            .unwrap_or_else(|| graph_refresh_policy(&graph));
        Self {
            preferred_task_id: preferred_node(&graph).map(|node| node.task.task_id.clone()),
            has_active_tasks: refresh_policy.has_active_tasks,
            refresh_policy,
            root_task_ids: graph.root_task_ids,
            nodes: graph
                .nodes
                .into_iter()
                .map(|node| {
                    let display_status = node
                        .presentation
                        .as_ref()
                        .map(|value| value.status.clone())
                        .unwrap_or_else(|| dependencies.presentation(&node).status);
                    MessageTaskGraphNodeProjection {
                        task: node.task,
                        display_status,
                        depth: node.depth,
                        is_root: node.is_root,
                        is_current_message: node.is_current_message,
                    }
                })
                .collect(),
            edges: graph.edges,
            source_conversation_id: graph.source_conversation_id,
            source_turn_id: graph.source_turn_id,
            source_user_message_id: graph.source_user_message_id,
        }
    }
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskInspectorSnapshot {
    pub graph: MessageTaskGraphProjection,
    pub selected_task_id: String,
    pub detail: Option<TaskInspectorDetail>,
    pub error: Option<String>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskInspectorDetail {
    pub task: TaskInspectorTask,
    pub run: Option<RunInspectorRun>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskInspectorTask {
    pub frozen_plan: Option<chatos_local_agent_protocol::LocalRequirementPlan>,
    pub task_id: String,
    pub title: String,
    pub status: String,
    pub presentation_status: String,
    pub write_lock_blocker: Option<LocalTaskWriteLockBlocker>,
    pub can_retry: bool,
    pub can_cancel: bool,
    pub can_force_restart: bool,
    pub version: u64,
    pub description: Option<String>,
    pub objective: Option<String>,
    pub result_summary: Option<String>,
    pub process_entries: Vec<RunInspectorProcessEntry>,
    pub acceptance: chatos_local_agent_protocol::LocalTaskAcceptanceProgress,
    pub last_run_id: Option<String>,
    pub model_config_ref: String,
    pub thinking_level: Option<String>,
    pub capability_usage: Option<Value>,
    pub created_at_unix_ms: i64,
    pub updated_at_unix_ms: i64,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RunInspectorProcessEntry {
    pub kind: chatos_local_agent_protocol::LocalTaskProcessKind,
    pub id: String,
    pub heading: Option<String>,
    pub content: String,
    pub created_at_unix_ms: i64,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RunInspectorDetail {
    pub run: RunInspectorRun,
    pub events: Vec<RunInspectorEvent>,
    pub tool_calls: Vec<RunInspectorToolCall>,
    pub events_has_more: bool,
    pub next_offset: usize,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RunInspectorRun {
    pub run_id: String,
    pub task_id: String,
    pub status: String,
    pub iteration: u32,
    pub max_iterations: u32,
    pub result_summary: Option<String>,
    pub report_content: Option<String>,
    pub error_message: Option<String>,
    pub created_at_unix_ms: i64,
    pub updated_at_unix_ms: i64,
    pub finished_at_unix_ms: Option<i64>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RunInspectorEvent {
    pub cursor: i64,
    pub event_id: String,
    pub event_type: String,
    pub summary: Option<String>,
    pub status: Option<String>,
    pub created_at_unix_ms: i64,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RunInspectorToolCall {
    pub call_id: String,
    pub tool_name: String,
    pub display_name: String,
    pub route: Option<String>,
    pub status: String,
    pub result_size_bytes: Option<u64>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskMutationReceipt {
    pub task_id: String,
    pub status: String,
    pub active_run_id: Option<String>,
    pub version: u64,
}

impl TaskMutationReceipt {
    pub fn from_task(task: LocalTaskRecord) -> Self {
        Self {
            task_id: task.task_id,
            status: task.status.as_str().to_owned(),
            active_run_id: task.active_run_id,
            version: task.version,
        }
    }
}

impl RunInspectorRun {
    pub fn from_record(run: &LocalAgentRunRecord) -> Self {
        let outcome = run.terminal_outcome.as_ref();
        let model_output = outcome.and_then(super::projection::model_output);
        let report_content = outcome
            .and_then(|value| super::projection::string_field(value, &["report"]))
            .or_else(|| model_output.clone());
        let error_message = outcome.and_then(execution_error).map(str::to_owned);
        let result_summary = model_output;
        let terminal = matches!(
            run.status.to_string().as_str(),
            "succeeded" | "failed" | "cancelled" | "needs_review"
        );
        Self {
            run_id: run.run_id.clone(),
            task_id: run.owner_entity_id.clone(),
            status: run.status.to_string(),
            iteration: run.iteration,
            max_iterations: run.max_iterations,
            result_summary,
            report_content,
            error_message,
            created_at_unix_ms: run.created_at_unix_ms,
            updated_at_unix_ms: run.updated_at_unix_ms,
            finished_at_unix_ms: terminal.then_some(run.updated_at_unix_ms),
        }
    }
}
