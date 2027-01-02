// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{LocalAgentRuntime, LocalAgentRuntimeError};
use chatos_local_agent_ports::{ClientStorageError, IdempotentCommand, LocalTaskListFilter};
use chatos_local_agent_protocol::{
    CancelTaskCommand, CreateTaskGraphCommand, GetTaskRunsCommand, HostCommand, HostResult,
    ListTaskGraphsCommand, LocalAgentRunRecord, LocalTaskGraph, LocalTaskGraphPage,
    LocalTaskRecord, LocalTaskStatus, LocalTaskWriteLockBlocker, RestartTaskCommand,
    RetryTaskCommand,
};
use std::collections::HashMap;
use uuid::Uuid;

impl LocalAgentRuntime {
    pub(super) async fn handle_task_command(
        &self,
        idempotency: &IdempotentCommand,
        command: HostCommand,
    ) -> Result<HostResult, LocalAgentRuntimeError> {
        use chatos_local_agent_domain::task_presentation::{
            message_graph_summary, project_message_graph, project_task,
        };

        let result: Result<HostResult, LocalAgentRuntimeError> = match command {
            HostCommand::CreateTaskGraph(command) => Ok(HostResult::TaskGraph {
                graph: self.create_task_graph(idempotency, command).await?,
            }),
            HostCommand::CreateDirectProjectTaskGraph(mut command) => {
                for task in &mut command.tasks {
                    if let Some(options) = task.input["tool_options"].as_object_mut() {
                        // Older clients omitted this empty field in durable private Task requests.
                        options
                            .entry("plugin_release_snapshots")
                            .or_insert_with(|| serde_json::json!([]));
                    }
                }
                Ok(HostResult::TaskGraph {
                    graph: self.create_task_graph(idempotency, command).await?,
                })
            }
            HostCommand::ListTaskGraphs(command) => Ok(HostResult::TaskGraphs {
                page: self.list_task_graphs(command).await?,
            }),
            HostCommand::GetTaskGraph(command) => Ok(HostResult::TaskGraph {
                graph: self
                    .get_task_graph(&command.owner_user_id, &command.graph_id)
                    .await?,
            }),
            HostCommand::GetTaskGraphForTask(command) => Ok(HostResult::TaskGraph {
                graph: self
                    .store
                    .get_task_graph_for_task(&command.owner_user_id, &command.task_id)
                    .await?
                    .ok_or(ClientStorageError::NotFound(command.task_id))?,
            }),
            HostCommand::BatchDirectActivity(command) => Ok(HostResult::DirectActivities {
                items: self.store.batch_direct_activity(&command).await?,
            }),
            HostCommand::GetDeliveryTarget(command) => Ok(HostResult::DeliveryTarget {
                target: self.store.get_delivery_target(&command).await?,
            }),
            HostCommand::RequestTaskChange(command) => Ok(HostResult::TaskChange {
                receipt: self
                    .store
                    .request_task_change(&command, idempotency, self.now()?)
                    .await?,
            }),
            HostCommand::LocateTaskMessage(command) => Ok(HostResult::TaskMessageLocation {
                location: self.store.locate_task_message(&command).await?,
            }),
            HostCommand::ListProjectDeliveries(command) => Ok(HostResult::ProjectDeliveries {
                page: self.store.list_project_deliveries(&command).await?,
            }),
            HostCommand::ListTaskReviews(command) => Ok(HostResult::TaskReviews {
                page: self.store.list_task_reviews(&command).await?,
            }),
            HostCommand::ReviewTaskDelivery(command) => Ok(HostResult::TaskDeliveryReviewed {
                review: self
                    .store
                    .review_task_delivery(idempotency, &command, self.now()?)
                    .await?,
            }),
            HostCommand::GetMessageTaskGraph(command) => {
                let summary_owner = command.summary_only.then(|| command.owner_user_id.clone());
                let graph = self.message_task_graph(command).await?;
                Ok(match summary_owner {
                    Some(owner) => HostResult::MessageTaskGraphSummary {
                        summary: message_graph_summary(owner, &graph),
                    },
                    None => HostResult::MessageTaskGraph { graph },
                })
            }
            HostCommand::GetTaskRuns(command) => {
                let task_id = command.task_id.clone();
                let runs = self.get_task_runs(command).await?;
                Ok(HostResult::TaskRuns { task_id, runs })
            }
            HostCommand::CancelTask(command) => Ok(HostResult::TaskGraph {
                graph: self.cancel_task(idempotency, command).await?,
            }),
            HostCommand::ResolveTaskFollowup(command) => Ok(HostResult::TaskFollowupReview {
                review: self
                    .store
                    .resolve_task_followup(idempotency, &command, self.now()?)
                    .await?,
            }),
            HostCommand::GuideTask(command) => Ok(HostResult::TaskGraph {
                graph: self
                    .store
                    .guide_task(idempotency, &command, self.now()?)
                    .await?,
            }),
            HostCommand::RetryTask(command) => Ok(HostResult::TaskGraph {
                graph: self.retry_task(idempotency, command).await?,
            }),
            HostCommand::RestartTask(command) => Ok(HostResult::TaskGraph {
                graph: self.restart_task(idempotency, command).await?,
            }),
            HostCommand::StartTaskWithoutTerminal(command) => {
                let graph = self
                    .store
                    .remove_task_terminal(idempotency, &command, self.now()?)
                    .await?;
                self.start_ready_task_runs_for_graph(&command.owner_user_id, &graph.graph_id)
                    .await?;
                Ok(HostResult::TaskGraph {
                    graph: self
                        .get_task_graph(&command.owner_user_id, &graph.graph_id)
                        .await?,
                })
            }
            _ => unreachable!("non-task command routed to task runtime"),
        };
        let mut response = result?;
        match &mut response {
            HostResult::TaskGraph { graph } => {
                graph.tasks.iter_mut().for_each(project_task);
                if graph.source_entity_type == "agent_direct_message"
                    && graph
                        .tasks
                        .iter()
                        .any(|t| t.status == LocalTaskStatus::Ready && t.active_run_id.is_none())
                {
                    // Presentation is best-effort. A lookup failure after creation
                    // must never turn a committed dispatch into an uncertain write.
                    if let Ok(blockers) = self
                        .task_write_lock_blockers(&graph.owner_user_id, &graph.tasks)
                        .await
                    {
                        for task in &mut graph.tasks {
                            if blockers.contains_key(&task.task_id) {
                                task.display_status = Some("waiting_for_project".into());
                            }
                        }
                    }
                }
            }
            HostResult::MessageTaskGraph { graph } => project_message_graph(graph),
            _ => {}
        }
        Ok(response)
    }

    pub async fn start_next_task_run(
        &self,
        owner_user_id: &str,
    ) -> Result<Option<LocalAgentRunRecord>, LocalAgentRuntimeError> {
        let now = self.now()?;
        Ok(self
            .store
            .start_next_task_run(
                owner_user_id,
                &format!("task-run-{}", Uuid::new_v4()),
                &format!("task-run-event-{}", Uuid::new_v4()),
                now,
            )
            .await?)
    }

    /// Materializes every currently-ready Task in one graph without touching
    /// unrelated graphs owned by the same account. This preserves the former
    /// Task Runner create-and-dispatch contract used by Main Chat tools.
    pub async fn start_ready_task_runs_for_graph(
        &self,
        owner_user_id: &str,
        graph_id: &str,
    ) -> Result<Vec<LocalAgentRunRecord>, LocalAgentRuntimeError> {
        let mut runs = Vec::new();
        loop {
            let now = self.now()?;
            let run = self
                .store
                .start_next_task_run_for_graph(
                    owner_user_id,
                    graph_id,
                    &format!("task-run-{}", Uuid::new_v4()),
                    &format!("task-run-event-{}", Uuid::new_v4()),
                    now,
                )
                .await?;
            let Some(run) = run else {
                break;
            };
            runs.push(run);
        }
        Ok(runs)
    }

    pub async fn task_write_lock_blockers<'a>(
        &self,
        owner_user_id: &str,
        tasks: impl IntoIterator<Item = &'a LocalTaskRecord>,
    ) -> Result<HashMap<String, LocalTaskWriteLockBlocker>, LocalAgentRuntimeError> {
        let ready_task_ids = tasks
            .into_iter()
            .filter(|task| task.status == LocalTaskStatus::Ready && task.active_run_id.is_none())
            .map(|task| task.task_id.clone())
            .collect::<Vec<_>>();
        Ok(self
            .store
            .task_write_lock_blockers(owner_user_id, &ready_task_ids, self.now()?)
            .await?)
    }

    pub async fn list_tasks_for_conversation(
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
    ) -> Result<Vec<LocalTaskRecord>, LocalAgentRuntimeError> {
        Ok(self
            .store
            .list_tasks_for_conversation(
                owner_user_id,
                conversation_id,
                status,
                keyword,
                tag,
                scheduled_only,
                parent_task_id,
                source_run_id,
                limit,
                offset,
            )
            .await?)
    }

    pub async fn get_task_for_conversation(
        &self,
        owner_user_id: &str,
        conversation_id: &str,
        task_id: &str,
    ) -> Result<Option<LocalTaskRecord>, LocalAgentRuntimeError> {
        Ok(self
            .store
            .get_task_for_conversation(owner_user_id, conversation_id, task_id)
            .await?)
    }

    /// Find active work matching a retry's source turn and creation request.
    pub async fn find_active_task_graph_for_source(
        &self,
        owner_user_id: &str,
        source_entity_type: &str,
        source_entity_id: &str,
        matches_request: impl Fn(&LocalTaskGraph) -> bool + Send,
    ) -> Result<Option<LocalTaskGraph>, LocalAgentRuntimeError> {
        let mut before_updated_at = None;
        let mut before_graph_id = None;
        loop {
            let page = self
                .store
                .list_task_graphs(
                    owner_user_id,
                    chatos_local_agent_protocol::LocalTaskGraphListScope::Active,
                    None,
                    Some(source_entity_type),
                    Some(source_entity_id),
                    before_updated_at,
                    before_graph_id.as_deref(),
                    25,
                )
                .await?;
            for summary in page.graphs {
                if let Some(graph) = self
                    .store
                    .get_task_graph(owner_user_id, &summary.graph_id)
                    .await?
                {
                    if matches_request(&graph) {
                        return Ok(Some(graph));
                    }
                }
            }
            before_updated_at = page.next_before_updated_at_unix_ms;
            before_graph_id = page.next_before_graph_id;
            if before_updated_at.is_none() || before_graph_id.is_none() {
                return Ok(None);
            }
        }
    }

    pub async fn task_graph_by_id(
        &self,
        owner_user_id: &str,
        graph_id: &str,
    ) -> Result<Option<LocalTaskGraph>, LocalAgentRuntimeError> {
        Ok(self.store.get_task_graph(owner_user_id, graph_id).await?)
    }

    pub(super) async fn create_task_graph(
        &self,
        idempotency: &IdempotentCommand,
        command: CreateTaskGraphCommand,
    ) -> Result<LocalTaskGraph, LocalAgentRuntimeError> {
        Ok(self
            .store
            .create_task_graph(idempotency, &command, self.now()?)
            .await?)
    }

    pub(super) async fn get_task_graph(
        &self,
        owner_user_id: &str,
        graph_id: &str,
    ) -> Result<LocalTaskGraph, LocalAgentRuntimeError> {
        Ok(self
            .store
            .get_task_graph(owner_user_id, graph_id)
            .await?
            .ok_or_else(|| ClientStorageError::NotFound(graph_id.to_string()))?)
    }

    pub(super) async fn list_task_graphs(
        &self,
        command: ListTaskGraphsCommand,
    ) -> Result<LocalTaskGraphPage, LocalAgentRuntimeError> {
        Ok(self
            .store
            .list_task_graphs(
                &command.owner_user_id,
                command.scope,
                command.project_id.as_deref(),
                command.source_entity_type.as_deref(),
                command.source_entity_id.as_deref(),
                command.before_updated_at_unix_ms,
                command.before_graph_id.as_deref(),
                command.limit,
            )
            .await?)
    }

    pub(super) async fn get_task_runs(
        &self,
        command: GetTaskRunsCommand,
    ) -> Result<Vec<LocalAgentRunRecord>, LocalAgentRuntimeError> {
        Ok(self
            .store
            .list_task_runs(&command.owner_user_id, &command.task_id, command.limit)
            .await?)
    }

    pub(super) async fn cancel_task(
        &self,
        idempotency: &IdempotentCommand,
        command: CancelTaskCommand,
    ) -> Result<LocalTaskGraph, LocalAgentRuntimeError> {
        Ok(self
            .store
            .cancel_task(
                idempotency,
                &command.owner_user_id,
                &command.task_id,
                command.expected_version,
                &command.reason,
                &command.replacement_task_ids,
                &format!("task-cancel-event-{}", Uuid::new_v4()),
                self.now()?,
            )
            .await?)
    }

    pub(super) async fn retry_task(
        &self,
        idempotency: &IdempotentCommand,
        command: RetryTaskCommand,
    ) -> Result<LocalTaskGraph, LocalAgentRuntimeError> {
        Ok(self
            .store
            .retry_task_command(idempotency, &command, self.now()?)
            .await?)
    }

    pub(super) async fn restart_task(
        &self,
        idempotency: &IdempotentCommand,
        command: RestartTaskCommand,
    ) -> Result<LocalTaskGraph, LocalAgentRuntimeError> {
        Ok(self
            .store
            .restart_task(
                idempotency,
                &command.owner_user_id,
                &command.task_id,
                command.expected_version,
                &command.reason,
                &format!("task-restart-event-{}", Uuid::new_v4()),
                self.now()?,
            )
            .await?)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use chatos_client_storage::PostgresClientStorage;
    use chatos_local_agent_ports::LocalAgentTaskStore;
    use chatos_local_agent_protocol::{
        CancelTaskCommand, GetTaskGraphCommand, GetTaskGraphForTaskCommand, GetTaskRunsCommand,
        HostRequestEnvelope, LocalTaskDependency, LocalTaskGraphStatus, LocalTaskSpec,
        LocalTaskStatus, RestartTaskCommand, RetryTaskCommand, LOCAL_AGENT_PROTOCOL_VERSION,
    };
    use serde_json::json;
    use std::sync::Arc;

    fn request(command_id: &str, command: HostCommand) -> HostRequestEnvelope {
        HostRequestEnvelope {
            protocol_version: LOCAL_AGENT_PROTOCOL_VERSION,
            command_id: command_id.to_string(),
            command,
        }
    }

    fn graph_command() -> CreateTaskGraphCommand {
        let task = |task_id: &str| LocalTaskSpec {
            task_id: task_id.to_string(),
            title: task_id.to_string(),
            profile_key: "task_execution".to_string(),
            model_config_ref: "model-1".to_string(),
            model_config_revision: "revision-1".to_string(),
            capability_policy_revision: "policy-1".to_string(),
            input: json!({"prompt": task_id}),
            max_iterations: 4,
        };
        CreateTaskGraphCommand {
            graph_id: "graph-1".to_string(),
            owner_user_id: "user-1".to_string(),
            source_entity_type: "conversation".to_string(),
            source_entity_id: "conversation-1".to_string(),
            tasks: vec![task("task-1"), task("task-2")],
            dependencies: vec![LocalTaskDependency {
                task_id: "task-2".to_string(),
                prerequisite_task_id: "task-1".to_string(),
            }],
        }
    }

    #[tokio::test]
    async fn host_routes_create_and_get_task_graph() {
        let storage = Arc::new(
            PostgresClientStorage::connect_isolated()
                .await
                .expect("storage"),
        );
        let runtime = LocalAgentRuntime::with_clock(storage.clone(), Arc::new(|| Ok(10_000)));
        runtime.initialize("user-1").await.expect("initialize");
        let created = runtime
            .handle(request(
                "create-graph-1",
                HostCommand::CreateTaskGraph(graph_command()),
            ))
            .await;
        assert!(created.ok);
        let loaded = runtime
            .handle(request(
                "get-graph-1",
                HostCommand::GetTaskGraph(GetTaskGraphCommand {
                    owner_user_id: "user-1".to_string(),
                    graph_id: "graph-1".to_string(),
                }),
            ))
            .await;
        assert_eq!(created.result, loaded.result);
        let loaded_by_task = runtime
            .handle(request(
                "get-graph-for-task-2",
                HostCommand::GetTaskGraphForTask(GetTaskGraphForTaskCommand {
                    owner_user_id: "user-1".to_string(),
                    task_id: "task-2".to_string(),
                }),
            ))
            .await;
        assert_eq!(loaded_by_task.result, loaded.result);
        assert!(storage
            .get_task_graph_for_task("user-2", "task-2")
            .await
            .expect("other owner lookup")
            .is_none());
        let missing = runtime
            .handle(request(
                "get-graph-for-missing-task",
                HostCommand::GetTaskGraphForTask(GetTaskGraphForTaskCommand {
                    owner_user_id: "user-1".to_string(),
                    task_id: "missing-task".to_string(),
                }),
            ))
            .await;
        assert_eq!(missing.error.expect("missing task error").code, "not_found");
        let graph = match loaded.result.expect("task graph result") {
            HostResult::TaskGraph { graph } => graph,
            result => panic!("unexpected result: {result:?}"),
        };
        assert_eq!(graph.tasks[0].status, LocalTaskStatus::Ready);
        assert_eq!(graph.tasks[1].status, LocalTaskStatus::Pending);
        assert_eq!(graph.status, LocalTaskGraphStatus::Pending);

        let runs = runtime
            .handle(request(
                "get-task-runs-1",
                HostCommand::GetTaskRuns(GetTaskRunsCommand {
                    owner_user_id: "user-1".to_string(),
                    task_id: "task-1".to_string(),
                    limit: 10,
                }),
            ))
            .await;
        assert_eq!(
            runs.result,
            Some(HostResult::TaskRuns {
                task_id: "task-1".to_string(),
                runs: Vec::new(),
            })
        );
    }

    #[tokio::test]
    async fn host_routes_idempotent_task_cancel_and_retry() {
        let storage = Arc::new(
            PostgresClientStorage::connect_isolated()
                .await
                .expect("storage"),
        );
        let runtime = LocalAgentRuntime::with_clock(storage, Arc::new(|| Ok(10_000)));
        runtime.initialize("user-1").await.expect("initialize");
        runtime
            .handle(request(
                "create-graph-1",
                HostCommand::CreateTaskGraph(graph_command()),
            ))
            .await;
        let cancel = request(
            "cancel-task-1",
            HostCommand::CancelTask(CancelTaskCommand {
                owner_user_id: "user-1".to_string(),
                task_id: "task-1".to_string(),
                expected_version: Some(1),
                reason: "stop".to_string(),
                replacement_task_ids: Vec::new(),
            }),
        );
        let cancelled = runtime.handle(cancel.clone()).await;
        assert_eq!(runtime.handle(cancel).await, cancelled);
        let graph = match cancelled.result.expect("cancel result") {
            HostResult::TaskGraph { graph } => graph,
            result => panic!("unexpected result: {result:?}"),
        };
        assert_eq!(graph.tasks[0].status, LocalTaskStatus::Cancelled);
        assert_eq!(graph.tasks[1].status, LocalTaskStatus::Cancelled);

        let retried = runtime
            .handle(request(
                "retry-task-1",
                HostCommand::RetryTask(RetryTaskCommand {
                    owner_user_id: "user-1".to_string(),
                    task_id: "task-1".to_string(),
                    expected_version: 2,
                    retry_instruction: None,
                    coordinator_run_id: None,
                    resume_message: None,
                }),
            ))
            .await;
        let graph = match retried.result.expect("retry result") {
            HostResult::TaskGraph { graph } => graph,
            result => panic!("unexpected result: {result:?}"),
        };
        assert_eq!(graph.tasks[0].status, LocalTaskStatus::Ready);
        assert_eq!(graph.tasks[1].status, LocalTaskStatus::Cancelled);

        runtime
            .start_next_task_run("user-1")
            .await
            .expect("start task")
            .expect("task Run");
        let running = runtime
            .get_task_graph("user-1", "graph-1")
            .await
            .expect("running graph");
        let root = running
            .tasks
            .iter()
            .find(|task| task.task_id == "task-1")
            .expect("root task");
        let restart = request(
            "restart-task-1",
            HostCommand::RestartTask(RestartTaskCommand {
                owner_user_id: "user-1".to_string(),
                task_id: "task-1".to_string(),
                expected_version: root.version,
                reason: "restart active task".to_string(),
            }),
        );
        let restarted = runtime.handle(restart.clone()).await;
        assert_eq!(runtime.handle(restart).await, restarted);
        let graph = match restarted.result.expect("restart result") {
            HostResult::TaskGraph { graph } => graph,
            result => panic!("unexpected result: {result:?}"),
        };
        assert_eq!(graph.status, LocalTaskGraphStatus::Pending);
        assert_eq!(graph.tasks[0].status, LocalTaskStatus::Ready);
        assert_eq!(graph.tasks[1].status, LocalTaskStatus::Pending);
    }
}
