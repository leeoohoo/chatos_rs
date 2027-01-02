mod models;
mod projection;

pub(crate) use chatos_local_agent_domain::task_presentation::display_status;

use chatos_local_agent_domain::task_presentation::{
    execution_error, linked_run_id, needs_review_error, preferred_node, TaskDependencies,
};
use chatos_local_agent_protocol::{
    CancelTaskCommand, GetMessageTaskGraphCommand, GetRunCapabilityDisclosuresCommand,
    GetRunCommand, GetTaskRunsCommand, HostCommand, HostResult, ListEventsCommand,
    LocalAgentEventPayloadMode, LocalAgentEventRecord, LocalAgentRunRecord, LocalAgentRunStatus,
    LocalMessageTaskGraph, LocalMessageTaskGraphNode, LocalMessageTaskGraphSummary, LocalTaskGraph,
    LocalTaskRecord, LocalTaskRunEvidence, RestartTaskCommand, RetryTaskCommand,
    StartTaskWithoutTerminalCommand,
};
use tauri::State;

use crate::{host_lifecycle::HostManager, terminal_tool_worker::TerminalToolWorker};
use models::{
    MessageTaskGraphInput, MessageTaskGraphProjection, RunInspectorDetail, RunInspectorRun,
    TaskInspectorDetail, TaskInspectorInput, TaskInspectorSnapshot, TaskMutationInput,
    TaskMutationReceipt,
};

const LATEST_EVENT_LIMIT: usize = 40;
const OLDER_EVENT_LIMIT: usize = 50;
const MAX_EVENT_WINDOW: usize = 100;

fn event_page_limit(offset: usize, visible_events: Option<usize>) -> usize {
    if offset == 0 {
        visible_events
            .unwrap_or_default()
            .clamp(LATEST_EVENT_LIMIT, MAX_EVENT_WINDOW)
    } else {
        OLDER_EVENT_LIMIT
    }
}
const PROCESS_EVENT_LIMIT: u32 = 500;
const MAXIMUM_PROCESS_EVENT_PAGES: usize = 10;

#[derive(serde::Serialize)]
#[serde(untagged)]
pub enum MessageGraphPreview {
    Summary(LocalMessageTaskGraphSummary),
    Graph(MessageTaskGraphProjection),
}

#[tauri::command]
pub async fn load_message_task_graph(
    manager: State<'_, HostManager>,
    input: MessageTaskGraphInput,
    summary_only: Option<bool>,
) -> Result<Option<MessageGraphPreview>, String> {
    let input = validate_lookup(input)?;
    let summary_only = summary_only.unwrap_or(false);
    match request_graph(&manager, &input, summary_only).await? {
        Some(HostResult::MessageTaskGraphSummary { summary }) if summary_only => {
            validate_summary(&summary, &input)?;
            Ok(Some(MessageGraphPreview::Summary(summary)))
        }
        // Earlier v53 Hosts ignore the optional flag and return the full graph.
        Some(HostResult::MessageTaskGraph { graph }) => {
            validate_graph(&graph, &input)?;
            Ok(Some(MessageGraphPreview::Graph(
                MessageTaskGraphProjection::from_graph(graph),
            )))
        }
        None => Ok(None),
        _ => Err("Local Agent Host 返回了错误的任务图响应。".into()),
    }
}

#[tauri::command]
pub async fn load_task_inspector(
    manager: State<'_, HostManager>,
    input: TaskInspectorInput,
) -> Result<Option<TaskInspectorSnapshot>, String> {
    let lookup = validate_lookup(input.lookup)?;
    let requested = required("task_id", input.task_id)?;
    let graph = match request_graph(&manager, &lookup, false).await? {
        Some(HostResult::MessageTaskGraph { graph }) => graph,
        None => return Ok(None),
        _ => return Err("Local Agent Host 返回了错误的任务图响应。".into()),
    };
    validate_graph(&graph, &lookup)?;
    let Some(node) = graph
        .nodes
        .iter()
        .find(|n| n.task.task_id == requested)
        .or_else(|| preferred_node(&graph))
    else {
        return Ok(None);
    };
    // Derive both views from this owner-scoped read. A Run/evidence failure
    // must not hide a graph change or retain controls from a replacement Run.
    let selected_task_id = node.task.task_id.clone();
    let dependencies = TaskDependencies::new(&graph.nodes, &graph.edges);
    let result = task_detail(&manager, node, &dependencies).await;
    let (detail, error) = match result {
        Ok(detail) => (Some(detail), None),
        Err(error) => (None, Some(error)),
    };
    Ok(Some(TaskInspectorSnapshot {
        graph: MessageTaskGraphProjection::from_graph(graph),
        selected_task_id,
        detail,
        error,
    }))
}

async fn task_detail(
    manager: &HostManager,
    node: &LocalMessageTaskGraphNode,
    dependencies: &TaskDependencies<'_>,
) -> Result<TaskInspectorDetail, String> {
    let owner = &node.task.owner_user_id;
    let run = match linked_run_id(&node.task) {
        Some(id) => {
            let run = load_run(manager, owner, id).await?;
            validate_task_run(&run, owner, &node.task.task_id)?;
            Some(run)
        }
        None => None,
    };
    let evidence = match run.as_ref() {
        Some(run) => Some(task_evidence(manager, &node.task, run).await?),
        None => None,
    };
    Ok(projection::task(node, run.as_ref(), dependencies, evidence))
}

async fn task_evidence(
    manager: &HostManager,
    task: &LocalTaskRecord,
    run: &LocalAgentRunRecord,
) -> Result<LocalTaskRunEvidence, String> {
    let owner = &run.owner_user_id;
    let id = &run.run_id;
    if task.run_evidence_version == Some(1) {
        let result = manager
            .execute(HostCommand::GetTaskRunEvidence(GetRunCommand {
                owner_user_id: owner.clone(),
                run_id: id.clone(),
            }))
            .await?;
        return match result {
            HostResult::TaskRunEvidence { evidence }
                if evidence.run_id == *id && evidence.task_id == task.task_id =>
            {
                Ok(evidence)
            }
            _ => Err("Local Agent Host 返回了不匹配的任务执行详情。".into()),
        };
    }
    // Earlier v53 Hosts send raw pages. Apply the same domain reducer locally.
    let disclosures = match manager
        .execute(HostCommand::GetRunCapabilityDisclosures(
            GetRunCapabilityDisclosuresCommand {
                owner_user_id: owner.clone(),
                run_id: id.clone(),
            },
        ))
        .await
    {
        Ok(HostResult::RunCapabilityDisclosures {
            run_id,
            disclosures,
        }) if run_id == *id => disclosures,
        _ => Vec::new(),
    };
    let mut evidence =
        chatos_local_agent_domain::task_evidence::TaskEvidence::new(id, &task.input, &disclosures);
    for kind in ["tool_batch_completed", "tool_batch_requested"] {
        evidence.observe(&process_events(manager, owner, id, kind).await?);
    }
    Ok(evidence.finish(
        &task.task_id,
        run.terminal_outcome.as_ref(),
        review_error(manager, run).await,
    ))
}

#[tauri::command]
pub async fn load_run_inspector(
    manager: State<'_, HostManager>,
    owner_user_id: String,
    run_id: String,
    event_offset: usize,
    visible_events: Option<usize>,
) -> Result<RunInspectorDetail, String> {
    let owner_user_id = required("owner_user_id", owner_user_id)?;
    let run_id = required("run_id", run_id)?;
    let run = load_run(&manager, &owner_user_id, &run_id).await?;
    let completed_tool_events =
        process_events(&manager, &owner_user_id, &run_id, "tool_batch_completed").await?;
    let page_limit = event_page_limit(event_offset, visible_events);
    let requested_count = event_offset
        .saturating_add(page_limit + 1)
        .min(MAX_EVENT_WINDOW);
    let result = manager
        .execute(HostCommand::ListEvents(ListEventsCommand {
            owner_user_id,
            after_cursor: 0,
            limit: requested_count as u32,
            run_id: Some(run_id),
            event_type: None,
            newest_first: true,
            payload_mode: LocalAgentEventPayloadMode::Process,
        }))
        .await?;
    let HostResult::Events { events, .. } = result else {
        return Err("Local Agent Host 返回了错误的执行记录响应。".into());
    };
    let selected = events
        .iter()
        .skip(event_offset)
        .take(page_limit)
        .map(projection::event)
        .collect::<Vec<_>>();
    let next_offset = event_offset + selected.len();
    let mut projected = RunInspectorRun::from_record(&run);
    if projected.error_message.is_none() {
        projected.error_message = review_error(&manager, &run).await;
    }
    Ok(RunInspectorDetail {
        run: projected,
        events: selected,
        tool_calls: projection::tool_calls(&completed_tool_events),
        events_has_more: events.len() > next_offset,
        next_offset,
    })
}

#[tauri::command]
pub async fn start_task_without_terminal(
    manager: State<'_, HostManager>,
    terminal_worker: State<'_, TerminalToolWorker>,
    input: TaskMutationInput,
) -> Result<TaskMutationReceipt, String> {
    let input = validate_mutation(input)?;
    let result = manager
        .execute(HostCommand::StartTaskWithoutTerminal(
            StartTaskWithoutTerminalCommand {
                owner_user_id: input.owner_user_id,
                task_id: input.task_id.clone(),
                expected_version: input.expected_version,
            },
        ))
        .await?;
    let receipt = mutation_receipt(result, &input.task_id)?;
    terminal_worker.wake();
    Ok(receipt)
}

#[tauri::command]
pub async fn retry_task_inspector(
    manager: State<'_, HostManager>,
    terminal_worker: State<'_, TerminalToolWorker>,
    input: TaskMutationInput,
) -> Result<TaskMutationReceipt, String> {
    let input = validate_mutation(input)?;
    let previous_run = latest_task_run(&manager, &input.owner_user_id, &input.task_id).await?;
    let result = manager
        .execute(HostCommand::RetryTask(RetryTaskCommand {
            owner_user_id: input.owner_user_id,
            task_id: input.task_id.clone(),
            expected_version: input.expected_version,
            retry_instruction: optional_text(input.instruction),
            coordinator_run_id: None,
            resume_message: None,
        }))
        .await?;
    let receipt = mutation_receipt(result, &input.task_id)?;
    if let Some(run) = previous_run.as_ref() {
        terminal_worker.release_run(&run.run_id).await;
    }
    terminal_worker.wake();
    Ok(receipt)
}

#[tauri::command]
pub async fn cancel_task_inspector(
    manager: State<'_, HostManager>,
    terminal_worker: State<'_, TerminalToolWorker>,
    input: TaskMutationInput,
) -> Result<TaskMutationReceipt, String> {
    let input = validate_mutation(input)?;
    let previous_run = latest_task_run(&manager, &input.owner_user_id, &input.task_id).await?;
    let result = manager
        .execute(HostCommand::CancelTask(CancelTaskCommand {
            owner_user_id: input.owner_user_id,
            task_id: input.task_id.clone(),
            expected_version: Some(input.expected_version),
            reason: optional_text(input.reason)
                .unwrap_or_else(|| "user requested cancellation from task inspector".to_owned()),
            replacement_task_ids: Vec::new(),
        }))
        .await?;
    let receipt = mutation_receipt(result, &input.task_id)?;
    if let Some(run) = previous_run.as_ref() {
        terminal_worker.release_run(&run.run_id).await;
    }
    Ok(receipt)
}

#[tauri::command]
pub async fn restart_task_inspector(
    manager: State<'_, HostManager>,
    terminal_worker: State<'_, TerminalToolWorker>,
    input: TaskMutationInput,
) -> Result<TaskMutationReceipt, String> {
    let input = validate_mutation(input)?;
    let previous_run = latest_task_run(&manager, &input.owner_user_id, &input.task_id).await?;
    let result = manager
        .execute(HostCommand::RestartTask(RestartTaskCommand {
            owner_user_id: input.owner_user_id,
            task_id: input.task_id.clone(),
            expected_version: input.expected_version,
            reason: optional_text(input.reason)
                .unwrap_or_else(|| "user requested recovery from task inspector".to_owned()),
        }))
        .await?;
    let receipt = mutation_receipt(result, &input.task_id)?;
    if let Some(run) = previous_run.as_ref() {
        terminal_worker.release_run(&run.run_id).await;
    }
    terminal_worker.wake();
    Ok(receipt)
}

async fn request_graph(
    manager: &HostManager,
    input: &MessageTaskGraphInput,
    summary_only: bool,
) -> Result<Option<HostResult>, String> {
    let result = manager
        .execute_detailed(HostCommand::GetMessageTaskGraph(
            GetMessageTaskGraphCommand {
                summary_only,
                owner_user_id: input.owner_user_id.clone(),
                source_conversation_id: input.conversation_id.clone(),
                source_turn_id: input.turn_id.clone(),
                source_user_message_id: Some(input.user_message_id.clone()),
            },
        ))
        .await;
    match result {
        Ok(result) => Ok(Some(result)),
        Err(error) if error.code.as_deref() == Some("not_found") => Ok(None),
        Err(error) => Err(error.message),
    }
}

fn validate_summary(
    summary: &LocalMessageTaskGraphSummary,
    lookup: &MessageTaskGraphInput,
) -> Result<(), String> {
    if summary.owner_user_id != lookup.owner_user_id
        || summary.source_conversation_id != lookup.conversation_id
        || summary.source_turn_id != lookup.turn_id
        || summary.source_user_message_id.as_deref() != Some(lookup.user_message_id.as_str())
    {
        return Err("Local Agent Host 返回了不匹配的任务摘要。".into());
    }
    Ok(())
}

fn validate_graph(
    graph: &LocalMessageTaskGraph,
    lookup: &MessageTaskGraphInput,
) -> Result<(), String> {
    if graph.source_conversation_id != lookup.conversation_id
        || graph.source_turn_id != lookup.turn_id
        || graph
            .source_user_message_id
            .as_deref()
            .is_some_and(|id| id != lookup.user_message_id)
        || graph
            .nodes
            .iter()
            .any(|node| node.task.owner_user_id != lookup.owner_user_id)
    {
        return Err("Local Agent Host 返回了不匹配的任务图。".into());
    }
    Ok(())
}

/// Match the two bounded lookups used by macOS when a review has no terminal error.
/// Only the selected error text crosses the frontend boundary.
async fn review_error(manager: &HostManager, run: &LocalAgentRunRecord) -> Option<String> {
    if run.status != LocalAgentRunStatus::NeedsReview
        || run
            .terminal_outcome
            .as_ref()
            .and_then(execution_error)
            .is_some()
    {
        return None;
    }
    let mut evidence = Vec::new();
    for kind in ["run_needs_review", "tool_invocation_completed"] {
        let HostResult::Events { events, .. } = manager
            .execute(HostCommand::ListEvents(ListEventsCommand {
                owner_user_id: run.owner_user_id.clone(),
                after_cursor: 0,
                limit: 20,
                run_id: Some(run.run_id.clone()),
                event_type: Some(kind.to_owned()),
                newest_first: true,
                payload_mode: LocalAgentEventPayloadMode::Full,
            }))
            .await
            .ok()?
        else {
            return None;
        };
        evidence.extend(events);
    }
    needs_review_error(&run.run_id, &evidence).map(str::to_owned)
}

fn validate_task_run(run: &LocalAgentRunRecord, owner: &str, task_id: &str) -> Result<(), String> {
    if run.owner_user_id != owner
        || run.owner_entity_type != "task"
        || run.owner_entity_id != task_id
    {
        return Err("Local Agent Host 返回了不匹配的任务运行记录。".into());
    }
    Ok(())
}

async fn load_run(
    manager: &HostManager,
    owner_user_id: &str,
    run_id: &str,
) -> Result<LocalAgentRunRecord, String> {
    let result = manager
        .execute(HostCommand::GetRun(GetRunCommand {
            owner_user_id: owner_user_id.to_owned(),
            run_id: run_id.to_owned(),
        }))
        .await?;
    let HostResult::Run { run } = result else {
        return Err("Local Agent Host 返回了错误的 Run 响应。".into());
    };
    if run.owner_user_id != owner_user_id || run.run_id != run_id {
        return Err("Local Agent Host 返回了不匹配的 Run。".into());
    }
    Ok(run)
}

async fn latest_task_run(
    manager: &HostManager,
    owner_user_id: &str,
    task_id: &str,
) -> Result<Option<LocalAgentRunRecord>, String> {
    let result = manager
        .execute(HostCommand::GetTaskRuns(GetTaskRunsCommand {
            owner_user_id: owner_user_id.to_owned(),
            task_id: task_id.to_owned(),
            limit: 1,
        }))
        .await?;
    let HostResult::TaskRuns {
        task_id: returned_task_id,
        runs,
    } = result
    else {
        return Err("Local Agent Host 返回了错误的 Task Runs 响应。".into());
    };
    if returned_task_id != task_id {
        return Err("Local Agent Host 返回了不匹配的 Task Runs。".into());
    }
    let run = runs.into_iter().next();
    if let Some(run) = &run {
        validate_task_run(run, owner_user_id, task_id)?;
    }
    Ok(run)
}

async fn process_events(
    manager: &HostManager,
    owner_user_id: &str,
    run_id: &str,
    event_type: &str,
) -> Result<Vec<LocalAgentEventRecord>, String> {
    let mut collected = Vec::new();
    let mut cursor = 0;
    for _ in 0..MAXIMUM_PROCESS_EVENT_PAGES {
        let result = manager
            .execute(HostCommand::ListEvents(ListEventsCommand {
                owner_user_id: owner_user_id.to_owned(),
                after_cursor: cursor,
                limit: PROCESS_EVENT_LIMIT,
                run_id: Some(run_id.to_owned()),
                event_type: Some(event_type.to_owned()),
                newest_first: false,
                payload_mode: LocalAgentEventPayloadMode::Full,
            }))
            .await?;
        let HostResult::Events {
            events,
            next_cursor,
        } = result
        else {
            return Err("Local Agent Host 返回了错误的过程记录响应。".into());
        };
        let count = events.len();
        collected.extend(events);
        if count < PROCESS_EVENT_LIMIT as usize || next_cursor <= cursor {
            break;
        }
        cursor = next_cursor;
    }
    Ok(collected)
}

fn mutation_receipt(result: HostResult, task_id: &str) -> Result<TaskMutationReceipt, String> {
    let HostResult::TaskGraph {
        graph: LocalTaskGraph { tasks, .. },
    } = result
    else {
        return Err("Local Agent Host 返回了错误的任务变更响应。".into());
    };
    tasks
        .into_iter()
        .find(|task| task.task_id == task_id)
        .map(TaskMutationReceipt::from_task)
        .ok_or_else(|| "任务变更响应缺少目标任务。".to_owned())
}

fn validate_lookup(mut input: MessageTaskGraphInput) -> Result<MessageTaskGraphInput, String> {
    input.owner_user_id = required("owner_user_id", input.owner_user_id)?;
    input.conversation_id = required("conversation_id", input.conversation_id)?;
    input.turn_id = required("turn_id", input.turn_id)?;
    input.user_message_id = required("user_message_id", input.user_message_id)?;
    Ok(input)
}

fn validate_mutation(mut input: TaskMutationInput) -> Result<TaskMutationInput, String> {
    input.owner_user_id = required("owner_user_id", input.owner_user_id)?;
    input.task_id = required("task_id", input.task_id)?;
    if input.expected_version == 0 {
        return Err("expected_version must be greater than zero".to_owned());
    }
    Ok(input)
}

fn optional_text(value: Option<String>) -> Option<String> {
    value
        .map(|value| value.trim().to_owned())
        .filter(|value| !value.is_empty())
}

fn required(field: &str, value: String) -> Result<String, String> {
    let value = value.trim().to_owned();
    if value.is_empty() || value.chars().any(char::is_control) {
        Err(format!("{field} is required"))
    } else {
        Ok(value)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn inspector_graph_is_scoped_before_selecting_a_node() {
        let fixture: serde_json::Value = serde_json::from_str(include_str!(
            "../../../../contracts/local-agent/v54/fixtures/message-task-graph-success.json"
        ))
        .unwrap();
        let mut graph: LocalMessageTaskGraph =
            serde_json::from_value(fixture["result"]["graph"].clone()).unwrap();
        let lookup = MessageTaskGraphInput {
            owner_user_id: "user-1".into(),
            conversation_id: "conversation-1".into(),
            turn_id: "turn-1".into(),
            user_message_id: "message-user-1".into(),
        };
        assert!(validate_graph(&graph, &lookup).is_ok());
        let summary = chatos_local_agent_domain::task_presentation::message_graph_summary(
            lookup.owner_user_id.clone(),
            &graph,
        );
        assert!(validate_summary(&summary, &lookup).is_ok());
        let projection = MessageTaskGraphProjection::from_graph(graph.clone());
        assert_eq!(projection.preferred_task_id, summary.preferred_task_id);
        assert!(projection
            .nodes
            .iter()
            .all(|node| summary.display_statuses.contains(&node.display_status)));
        assert_eq!(projection.preferred_task_id.as_deref(), Some("task-4"));
        for field in ["conversation", "turn", "message", "owner"] {
            let mut other = lookup.clone();
            match field {
                "conversation" => other.conversation_id.push('x'),
                "turn" => other.turn_id.push('x'),
                "message" => other.user_message_id.push('x'),
                _ => other.owner_user_id.push('x'),
            }
            assert!(validate_graph(&graph, &other).is_err());
            assert!(validate_summary(&summary, &other).is_err());
        }
        graph.nodes[1].task.owner_user_id = "other".into();
        assert!(validate_graph(&graph, &lookup).is_err());
    }

    #[test]
    fn event_limits_match_macos_application_use_case() {
        assert_eq!(LATEST_EVENT_LIMIT, 40);
        assert_eq!(OLDER_EVENT_LIMIT, 50);
        assert_eq!(event_page_limit(0, None), 40);
        assert_eq!(event_page_limit(0, Some(5)), 40);
        assert_eq!(event_page_limit(0, Some(90)), 90);
        assert_eq!(event_page_limit(0, Some(usize::MAX)), 100);
        assert_eq!(event_page_limit(40, Some(90)), 50);
    }

    #[test]
    fn mutation_identity_and_version_are_required() {
        let invalid = TaskMutationInput {
            owner_user_id: "user-1".to_owned(),
            task_id: "task-1".to_owned(),
            expected_version: 0,
            instruction: None,
            reason: None,
        };
        assert!(validate_mutation(invalid).is_err());
    }
}
