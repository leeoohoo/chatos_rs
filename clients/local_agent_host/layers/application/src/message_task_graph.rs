// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{LocalAgentRuntime, LocalAgentRuntimeError};
use chatos_local_agent_protocol::{
    GetMessageTaskGraphCommand, LocalMessageTaskGraph, LocalMessageTaskGraphEdge,
    LocalMessageTaskGraphNode, LocalTaskGraph, LocalTaskGraphListScope, LocalTaskRecord,
};
use serde_json::Value;
use std::collections::{HashMap, HashSet};

const MAX_MESSAGE_GRAPH_TASKS: usize = 200;

impl LocalAgentRuntime {
    pub(super) async fn message_task_graph(
        &self,
        command: GetMessageTaskGraphCommand,
    ) -> Result<LocalMessageTaskGraph, LocalAgentRuntimeError> {
        let current_graphs = self.current_turn_graphs(&command).await?;
        let mut root_task_ids = Vec::new();
        let mut ordered_ids = Vec::new();
        let mut tasks = HashMap::<String, LocalTaskRecord>::new();
        let mut depths = HashMap::<String, u32>::new();
        let mut dependencies = HashMap::<String, Vec<String>>::new();
        for graph in current_graphs {
            for edge in graph.dependencies {
                dependencies
                    .entry(edge.task_id)
                    .or_default()
                    .push(edge.prerequisite_task_id);
            }
            for task in graph.tasks {
                if task_conversation(&task) != Some(command.source_conversation_id.as_str()) {
                    continue;
                }
                let id = task.task_id.clone();
                if tasks.insert(id.clone(), task).is_none() {
                    depths.insert(id.clone(), 0);
                    root_task_ids.push(id.clone());
                    ordered_ids.push(id);
                }
            }
        }
        check_graph_size(tasks.len())?;

        // Resolve one breadth at a time. SQL row order must not change the
        // original graph order, shortest depths or shared prerequisite edges.
        let mut checked = HashSet::new();
        let mut visible = HashSet::new();
        let mut edges = Vec::new();
        let mut start = 0;
        while start < ordered_ids.len() {
            let end = ordered_ids.len();
            let mut candidates = Vec::new();
            let mut lookup = Vec::new();
            for target in &ordered_ids[start..end] {
                let local = dependencies.remove(target).unwrap_or_default();
                for id in direct_prerequisite_ids(&tasks[target], &local) {
                    // Even roots need the scoped prerequisite check. Cache misses
                    // too, so invisible tasks cannot cause repeated reads.
                    if checked.insert(id.clone()) {
                        lookup.push(id.clone());
                    }
                    candidates.push((id, target.clone()));
                }
            }
            for chunk in lookup.chunks(MAX_MESSAGE_GRAPH_TASKS) {
                let batch = self
                    .store
                    .message_graph_prerequisites(
                        &command.owner_user_id,
                        &command.source_conversation_id,
                        chunk,
                    )
                    .await?;
                for (task, local) in batch {
                    if task_conversation(&task) != Some(command.source_conversation_id.as_str()) {
                        continue;
                    }
                    visible.insert(task.task_id.clone());
                    dependencies.insert(task.task_id.clone(), local);
                    tasks.insert(task.task_id.clone(), task);
                    check_graph_size(tasks.len())?;
                }
            }
            for (source, target) in candidates {
                if !visible.contains(&source) {
                    continue;
                }
                if !depths.contains_key(&source) {
                    depths.insert(source.clone(), depths[&target] + 1);
                    ordered_ids.push(source.clone());
                }
                edges.push(LocalMessageTaskGraphEdge {
                    source_task_id: source,
                    target_task_id: target,
                    kind: "prerequisite".to_string(),
                });
            }
            start = end;
        }
        append_context_edges(&tasks, &mut edges);
        let mut latest_runs = self
            .store
            .latest_task_runs(&command.owner_user_id, &ordered_ids)
            .await?
            .into_iter()
            .map(|run| (run.owner_entity_id.clone(), run))
            .collect::<HashMap<_, _>>();
        let mut write_lock_blockers = self
            .task_write_lock_blockers(&command.owner_user_id, tasks.values())
            .await?;
        let root_set = root_task_ids.iter().cloned().collect::<HashSet<_>>();
        let nodes = ordered_ids
            .into_iter()
            .filter_map(|task_id| {
                let task = tasks.remove(&task_id)?;
                Some(LocalMessageTaskGraphNode {
                    presentation: None,
                    latest_run: latest_runs.remove(&task_id),
                    write_lock_blocker: write_lock_blockers.remove(&task_id),
                    depth: depths.get(&task_id).copied().unwrap_or(0),
                    is_root: root_set.contains(&task_id),
                    is_current_message: root_set.contains(&task_id),
                    task,
                })
            })
            .collect();
        Ok(LocalMessageTaskGraph {
            refresh_policy: None,
            root_task_ids,
            nodes,
            edges,
            source_conversation_id: command.source_conversation_id,
            source_turn_id: command.source_turn_id,
            source_user_message_id: command.source_user_message_id,
        })
    }

    async fn current_turn_graphs(
        &self,
        command: &GetMessageTaskGraphCommand,
    ) -> Result<Vec<LocalTaskGraph>, LocalAgentRuntimeError> {
        let mut graphs = Vec::new();
        let mut before_timestamp = None;
        let mut before_graph_id = None;
        loop {
            let page = self
                .store
                .list_task_graphs(
                    &command.owner_user_id,
                    LocalTaskGraphListScope::All,
                    None,
                    Some("conversation_turn"),
                    Some(&command.source_turn_id),
                    before_timestamp,
                    before_graph_id.as_deref(),
                    100,
                )
                .await?;
            for summary in page.graphs {
                if let Some(graph) = self
                    .store
                    .get_task_graph(&command.owner_user_id, &summary.graph_id)
                    .await?
                {
                    graphs.push(graph);
                }
            }
            match (
                page.next_before_updated_at_unix_ms,
                page.next_before_graph_id,
            ) {
                (Some(timestamp), Some(graph_id)) => {
                    before_timestamp = Some(timestamp);
                    before_graph_id = Some(graph_id);
                }
                _ => break,
            }
        }
        Ok(graphs)
    }
}

fn check_graph_size(count: usize) -> Result<(), LocalAgentRuntimeError> {
    if count > MAX_MESSAGE_GRAPH_TASKS {
        return Err(LocalAgentRuntimeError::InvalidRequest(format!(
            "message Task Graph exceeds the {MAX_MESSAGE_GRAPH_TASKS} Task limit"
        )));
    }
    Ok(())
}

fn task_conversation(task: &LocalTaskRecord) -> Option<&str> {
    task.input
        .get("source_conversation_id")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|value| !value.is_empty())
}

fn direct_prerequisite_ids(task: &LocalTaskRecord, local: &[String]) -> Vec<String> {
    let mut seen = HashSet::new();
    local
        .iter()
        .map(String::as_str)
        .chain(
            task.input
                .get("prerequisite_task_ids")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter_map(Value::as_str),
        )
        .map(str::trim)
        .filter(|value| !value.is_empty() && seen.insert((*value).to_string()))
        .map(str::to_string)
        .collect()
}

fn append_context_edges(
    tasks: &HashMap<String, LocalTaskRecord>,
    edges: &mut Vec<LocalMessageTaskGraphEdge>,
) {
    let mut ordered = tasks.values().collect::<Vec<_>>();
    ordered.sort_by_key(|task| (&task.graph_id, &task.task_id));
    let by_ref = ordered
        .iter()
        .filter_map(|task| {
            task_client_ref(task).map(|key| ((task.graph_id.as_str(), key), &task.task_id))
        })
        .collect::<HashMap<_, _>>();
    for task in &ordered {
        let mut seen = HashSet::new();
        for context_ref in task_context_refs(task) {
            let Some(&source) = by_ref.get(&(task.graph_id.as_str(), context_ref)) else {
                continue;
            };
            if source != &task.task_id && seen.insert(source) {
                edges.push(LocalMessageTaskGraphEdge {
                    source_task_id: source.clone(),
                    target_task_id: task.task_id.clone(),
                    kind: "context".to_string(),
                });
            }
        }
    }
}

fn task_client_ref(task: &LocalTaskRecord) -> Option<&str> {
    task.input
        .get("input_payload")
        .and_then(|payload| payload.get("execution_client_ref"))
        .and_then(Value::as_str)
        .or_else(|| task.input.get("client_ref").and_then(Value::as_str))
        .map(str::trim)
        .filter(|value| !value.is_empty())
}

fn task_context_refs(task: &LocalTaskRecord) -> impl Iterator<Item = &str> {
    task.input
        .get("input_payload")
        .and_then(|payload| payload.get("dependency_context_refs"))
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .map(str::trim)
        .filter(|value| !value.is_empty())
}
