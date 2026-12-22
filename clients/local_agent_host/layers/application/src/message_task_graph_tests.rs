// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use chatos_client_storage::PostgresClientStorage;
use chatos_local_agent_protocol::{
    CancelConversationTurnCommand, CreateConversationCommand, CreateTaskGraphCommand,
    GetMessageTaskGraphCommand, HostCommand, HostRequestEnvelope, HostResult,
    LocalConversationResourceBinding, LocalConversationResourceKind, LocalTaskDependency,
    LocalTaskSpec, StartConversationTurnCommand, LOCAL_AGENT_PROTOCOL_VERSION,
};
use serde_json::{json, Value};
use std::sync::Arc;

fn request(command_id: &str, command: HostCommand) -> HostRequestEnvelope {
    HostRequestEnvelope {
        protocol_version: LOCAL_AGENT_PROTOCOL_VERSION,
        command_id: command_id.to_string(),
        command,
    }
}

fn task(task_id: &str, conversation_id: &str, input: Value) -> LocalTaskSpec {
    let mut input = input.as_object().cloned().unwrap_or_default();
    input.insert(
        "source_conversation_id".to_string(),
        Value::String(conversation_id.to_string()),
    );
    input.insert("prompt".to_string(), Value::String(task_id.to_string()));
    LocalTaskSpec {
        task_id: task_id.to_string(),
        title: task_id.to_string(),
        profile_key: "task_execution".to_string(),
        model_config_ref: "model-1".to_string(),
        model_config_revision: "revision-1".to_string(),
        capability_policy_revision: "policy-1".to_string(),
        input: Value::Object(input),
        max_iterations: 8,
    }
}

async fn create_conversation(runtime: &LocalAgentRuntime, conversation_id: &str) {
    runtime
        .try_handle(request(
            &format!("create-{conversation_id}"),
            HostCommand::CreateConversation(CreateConversationCommand {
                conversation_id: conversation_id.to_string(),
                owner_user_id: "user-1".to_string(),
                title: conversation_id.to_string(),
                resource: Some(LocalConversationResourceBinding {
                    kind: LocalConversationResourceKind::Contact,
                    resource_id: conversation_id.to_string(),
                }),
            }),
        ))
        .await
        .expect("create conversation");
}

async fn start_turn(
    runtime: &LocalAgentRuntime,
    conversation_id: &str,
    turn_id: &str,
    expected_conversation_version: u64,
) -> chatos_local_agent_protocol::LocalConversationTurnStart {
    let result = runtime
        .try_handle(request(
            &format!("start-{turn_id}"),
            HostCommand::StartConversationTurn(StartConversationTurnCommand {
                owner_user_id: "user-1".to_string(),
                conversation_id: conversation_id.to_string(),
                expected_conversation_version,
                conversation_if_missing: None,
                turn_id: turn_id.to_string(),
                message_id: format!("message-{turn_id}"),
                run_id: format!("run-{turn_id}"),
                message: "make a plan".to_string(),
                message_metadata: json!({"agent_id": conversation_id}),
                attachments: Vec::new(),
                model_config_ref: "model-1".to_string(),
                model_config_revision: "revision-1".to_string(),
                capability_policy_revision: "policy-1".to_string(),
                max_iterations: 8,
            }),
        ))
        .await
        .expect("start turn");
    let HostResult::ConversationTurnStarted { result } = result else {
        panic!("expected turn start");
    };
    *result
}

async fn cancel_turn(
    runtime: &LocalAgentRuntime,
    start: &chatos_local_agent_protocol::LocalConversationTurnStart,
) -> u64 {
    let result = runtime
        .try_handle(request(
            &format!("cancel-{}", start.turn.turn_id),
            HostCommand::CancelConversationTurn(CancelConversationTurnCommand {
                owner_user_id: start.conversation.owner_user_id.clone(),
                conversation_id: start.conversation.conversation_id.clone(),
                expected_conversation_version: start.conversation.version,
                turn_id: start.turn.turn_id.clone(),
                expected_run_version: Some(start.run.version),
                reason: "next message".to_string(),
            }),
        ))
        .await
        .expect("cancel turn");
    let HostResult::ConversationTurnUpdated { result } = result else {
        panic!("expected turn update");
    };
    result.conversation.version
}

async fn create_graph(
    runtime: &LocalAgentRuntime,
    command_id: &str,
    graph: CreateTaskGraphCommand,
) {
    let HostResult::TaskGraph { graph } = runtime
        .try_handle(request(command_id, HostCommand::CreateTaskGraph(graph)))
        .await
        .expect("create graph")
    else {
        panic!("expected Task graph")
    };
    assert!(graph.tasks.iter().all(|task| task.display_status.is_some()));
}

#[tokio::test]
async fn message_graph_restores_server_task_runner_root_and_cross_turn_semantics() {
    let storage = Arc::new(
        PostgresClientStorage::connect_isolated()
            .await
            .expect("storage"),
    );
    let runtime = LocalAgentRuntime::new(storage);
    create_conversation(&runtime, "conversation-1").await;
    let old_turn = start_turn(&runtime, "conversation-1", "turn-old", 1).await;
    create_graph(
        &runtime,
        "graph-old",
        CreateTaskGraphCommand {
            graph_id: "graph-old".to_string(),
            owner_user_id: "user-1".to_string(),
            source_entity_type: "conversation_turn".to_string(),
            source_entity_id: "turn-old".to_string(),
            tasks: vec![
                task("task-base", "conversation-1", json!({"client_ref": "base"})),
                task("task-old", "conversation-1", json!({
                    "client_ref": "old", "input_payload": {"dependency_context_refs": ["base", "base"]}
                })),
            ],
            dependencies: vec![LocalTaskDependency {
                task_id: "task-old".into(), prerequisite_task_id: "task-base".into(),
            }],
        },
    )
    .await;
    let version = cancel_turn(&runtime, &old_turn).await;
    let _current_turn = start_turn(&runtime, "conversation-1", "turn-current", version).await;
    runtime
        .try_handle(request(
            "review-current",
            HostCommand::ResolveTaskFollowup(
                chatos_local_agent_protocol::ResolveTaskFollowupCommand {
                    owner_user_id: "user-1".into(),
                    run_id: "run-turn-current".into(),
                    review_message_id: "message-turn-current".into(),
                    decisions: ["task-old", "task-base"]
                        .into_iter()
                        .map(|id| chatos_local_agent_protocol::TaskFollowupDecision {
                            task_id: id.into(),
                            action: chatos_local_agent_protocol::TaskFollowupAction::Continue,
                            reason: "Keep prior work as prerequisite".into(),
                        })
                        .collect(),
                },
            ),
        ))
        .await
        .expect("review old prerequisite before new work");

    create_conversation(&runtime, "conversation-2").await;
    let _other_turn = start_turn(&runtime, "conversation-2", "turn-other", 1).await;
    create_graph(
        &runtime,
        "graph-other",
        CreateTaskGraphCommand {
            graph_id: "graph-other".to_string(),
            owner_user_id: "user-1".to_string(),
            source_entity_type: "conversation_turn".to_string(),
            source_entity_id: "turn-other".to_string(),
            tasks: vec![task("task-other", "conversation-2", json!({}))],
            dependencies: Vec::new(),
        },
    )
    .await;

    create_graph(
        &runtime,
        "graph-current",
        CreateTaskGraphCommand {
            graph_id: "graph-current".to_string(),
            owner_user_id: "user-1".to_string(),
            source_entity_type: "conversation_turn".to_string(),
            source_entity_id: "turn-current".to_string(),
            tasks: vec![
                task(
                    "task-a",
                    "conversation-1",
                    json!({
                        "client_ref": "a",
                        "input_payload": {
                            "execution_client_ref": "a",
                            "dependency_context_refs": ["b"]
                        },
                        "prerequisite_task_ids": ["task-old", "task-other"]
                    }),
                ),
                task(
                    "task-b",
                    "conversation-1",
                    json!({
                        "client_ref": "b",
                        "input_payload": {
                            "execution_client_ref": "b",
                            "dependency_context_refs": []
                        },
                        "prerequisite_task_ids": ["task-old", "task-other"]
                    }),
                ),
            ],
            dependencies: vec![LocalTaskDependency {
                task_id: "task-b".to_string(),
                prerequisite_task_id: "task-a".to_string(),
            }],
        },
    )
    .await;

    let result = runtime
        .try_handle(request(
            "message-graph",
            HostCommand::GetMessageTaskGraph(GetMessageTaskGraphCommand {
                summary_only: false,
                owner_user_id: "user-1".to_string(),
                source_conversation_id: "conversation-1".to_string(),
                source_turn_id: "turn-current".to_string(),
                source_user_message_id: Some("message-turn-current".to_string()),
            }),
        ))
        .await
        .expect("message graph");
    let HostResult::MessageTaskGraph { graph } = result else {
        panic!("expected message Task Graph");
    };
    assert_eq!(graph.root_task_ids, vec!["task-a", "task-b"]);
    assert_eq!(graph.nodes.len(), 4);
    assert_eq!(graph.nodes[3].task.task_id, "task-base");
    assert_eq!(graph.nodes[3].depth, 2);
    let base_edges = graph
        .edges
        .iter()
        .filter(|edge| edge.source_task_id == "task-base")
        .map(|edge| (edge.target_task_id.as_str(), edge.kind.as_str()))
        .collect::<Vec<_>>();
    assert_eq!(
        base_edges,
        [("task-old", "prerequisite"), ("task-old", "context")]
    );
    assert!(!graph
        .nodes
        .iter()
        .any(|node| node.task.task_id == "task-other"));
    for task_id in ["task-a", "task-b"] {
        let node = graph
            .nodes
            .iter()
            .find(|node| node.task.task_id == task_id)
            .expect("current node");
        assert_eq!(node.depth, 0);
        assert!(node.is_root && node.is_current_message);
    }
    let old = graph
        .nodes
        .iter()
        .find(|node| node.task.task_id == "task-old")
        .expect("old prerequisite");
    assert_eq!(old.depth, 1);
    assert_eq!(
        graph
            .edges
            .iter()
            .filter(|edge| edge.source_task_id == "task-old" && edge.kind == "prerequisite")
            .map(|edge| edge.target_task_id.as_str())
            .collect::<Vec<_>>(),
        ["task-a", "task-b"],
        "a shared prerequisite has one node and keeps both dependents"
    );
    assert!(!old.is_root && !old.is_current_message);
    assert!(graph.edges.iter().any(|edge| {
        edge.source_task_id == "task-old"
            && edge.target_task_id == "task-a"
            && edge.kind == "prerequisite"
    }));
    assert!(graph.edges.iter().any(|edge| {
        edge.source_task_id == "task-a"
            && edge.target_task_id == "task-b"
            && edge.kind == "prerequisite"
    }));
    assert!(graph.edges.iter().any(|edge| {
        edge.source_task_id == "task-b" && edge.target_task_id == "task-a" && edge.kind == "context"
    }));
}

#[tokio::test]
async fn history_observes_local_graphs_for_only_the_visible_turns_and_owner() {
    use chatos_local_agent_ports::LocalAgentTaskStore;
    let storage = Arc::new(PostgresClientStorage::connect_isolated().await.unwrap());
    let runtime = LocalAgentRuntime::new(storage.clone());
    create_conversation(&runtime, "conv").await;
    let first = start_turn(&runtime, "conv", "turn", 1).await;
    let history = |id: &'static str, ids: Vec<String>| {
        let runtime = &runtime;
        async move {
            let result = runtime
                .try_handle(request(
                    id,
                    HostCommand::GetConversationHistory(
                        chatos_local_agent_protocol::GetConversationHistoryCommand {
                            owner_user_id: "user-1".into(),
                            conversation_id: "conv".into(),
                            before_cursor: None,
                            limit: 10,
                            local_turn_ids: Some(ids),
                        },
                    ),
                ))
                .await
                .unwrap();
            let HostResult::ConversationHistory { page } = result else {
                panic!("history")
            };
            let visible = page.task_graph_turn_ids.expect("availability");
            assert_eq!(page.active_task_turn_ids.as_ref(), Some(&visible));
            visible
        }
    };
    assert!(history("empty", vec![]).await.is_empty());
    for id in ["first", "second"] {
        create_graph(
            &runtime,
            id,
            CreateTaskGraphCommand {
                graph_id: id.into(),
                owner_user_id: "user-1".into(),
                source_entity_type: "conversation_turn".into(),
                source_entity_id: "turn".into(),
                tasks: vec![task(&format!("task-{id}"), "conv", json!({}))],
                dependencies: vec![],
            },
        )
        .await;
        assert_eq!(history("after-create", vec![]).await, ["turn"]);
    }
    let version = cancel_turn(&runtime, &first).await;
    start_turn(&runtime, "conv", "next", version).await;
    assert_eq!(history("page", vec![]).await, ["turn"]);
    assert!(history("target", vec!["next".into()]).await.is_empty());
    for (owner, conversation) in [("user-2", "conv"), ("user-1", "other")] {
        assert!(storage
            .task_graph_presence(owner, conversation, &["turn"])
            .await
            .unwrap()
            .is_empty());
    }
}

#[tokio::test]
async fn message_graph_embeds_latest_task_runs_in_one_snapshot() {
    let storage = Arc::new(
        PostgresClientStorage::connect_isolated()
            .await
            .expect("storage"),
    );
    let runtime = LocalAgentRuntime::new(storage);
    create_conversation(&runtime, "conversation-batch").await;
    let _turn = start_turn(&runtime, "conversation-batch", "turn-batch", 1).await;
    create_graph(
        &runtime,
        "graph-batch",
        CreateTaskGraphCommand {
            graph_id: "graph-batch".to_string(),
            owner_user_id: "user-1".to_string(),
            source_entity_type: "conversation_turn".to_string(),
            source_entity_id: "turn-batch".to_string(),
            tasks: vec![task(
                "task-batch",
                "conversation-batch",
                json!({"acceptance_criteria":["Build"]}),
            )],
            dependencies: Vec::new(),
        },
    )
    .await;
    let runs = runtime
        .start_ready_task_runs_for_graph("user-1", "graph-batch")
        .await
        .expect("materialize ready Task");
    assert_eq!(runs.len(), 1);

    let result = runtime
        .try_handle(request(
            "message-graph-batch",
            HostCommand::GetMessageTaskGraph(GetMessageTaskGraphCommand {
                summary_only: false,
                owner_user_id: "user-1".to_string(),
                source_conversation_id: "conversation-batch".to_string(),
                source_turn_id: "turn-batch".to_string(),
                source_user_message_id: Some("message-turn-batch".to_string()),
            }),
        ))
        .await
        .expect("message graph");
    let HostResult::MessageTaskGraph { graph } = result else {
        panic!("expected message Task Graph");
    };
    let node = graph.nodes.first().expect("Task node");
    assert_eq!(node.task.task_id, "task-batch");
    assert_eq!(node.task.display_status.as_deref(), Some("queued"));
    assert_eq!(node.task.run_evidence_version, Some(1));
    let evidence_request = |owner: &str, run_id: &str| {
        HostCommand::GetTaskRunEvidence(chatos_local_agent_protocol::GetRunCommand {
            owner_user_id: owner.into(),
            run_id: run_id.into(),
        })
    };
    let evidence = runtime
        .try_handle(request(
            "evidence",
            evidence_request("user-1", &runs[0].run_id),
        ))
        .await
        .expect("evidence");
    let HostResult::TaskRunEvidence { evidence } = evidence else {
        panic!("expected evidence")
    };
    assert_eq!(evidence.task_id, node.task.task_id);
    assert_eq!(evidence.run_id, runs[0].run_id);
    assert_eq!(evidence.acceptance.checks[0].criterion, "Build");
    assert_eq!(evidence.acceptance.checks[0].status, "pending");
    for (id, owner, run) in [
        ("other-owner", "user-2", runs[0].run_id.as_str()),
        ("non-task", "user-1", "run-turn-batch"),
    ] {
        assert!(runtime
            .try_handle(request(id, evidence_request(owner, run)))
            .await
            .is_err());
    }
    let presentation = node.presentation.as_ref().expect("Host presentation");
    assert_eq!(presentation.status, "queued");
    let summary = runtime
        .try_handle(request(
            "summary-batch",
            HostCommand::GetMessageTaskGraph(GetMessageTaskGraphCommand {
                summary_only: true,
                owner_user_id: "user-1".into(),
                source_conversation_id: "conversation-batch".into(),
                source_turn_id: "turn-batch".into(),
                source_user_message_id: Some("message-turn-batch".into()),
            }),
        ))
        .await
        .unwrap();
    let HostResult::MessageTaskGraphSummary { summary } = summary else {
        panic!("summary")
    };
    assert_eq!(summary.display_statuses, [presentation.status.as_str()]);
    assert_eq!(summary.run_ids, [runs[0].run_id.as_str()]);
    assert_eq!(Some(summary.refresh_policy), graph.refresh_policy);
    assert_eq!(summary.preferred_task_id.as_deref(), Some("task-batch"));
    assert!(presentation.can_cancel);
    assert!(!presentation.can_retry && !presentation.can_force_restart);
    assert_eq!(
        node.latest_run.as_ref().map(|run| run.run_id.as_str()),
        Some(runs[0].run_id.as_str())
    );
}

#[tokio::test]
#[ignore = "run alone with --ignored --nocapture to count SQLx statements across PostgreSQL worker threads"]
async fn measure_message_graph_reads() {
    use std::sync::atomic::{AtomicUsize, Ordering};
    use tracing_subscriber::prelude::*;
    struct QueryCount;
    static COUNT: AtomicUsize = AtomicUsize::new(0);
    impl<S: tracing::Subscriber> tracing_subscriber::Layer<S> for QueryCount {
        fn on_event(
            &self,
            event: &tracing::Event<'_>,
            _: tracing_subscriber::layer::Context<'_, S>,
        ) {
            if event.metadata().target() == "sqlx::query" {
                COUNT.fetch_add(1, Ordering::Relaxed);
            }
        }
    }
    tracing::subscriber::set_global_default(tracing_subscriber::registry().with(QueryCount))
        .unwrap();
    for size in [10_usize, 50, 200] {
        let runtime = LocalAgentRuntime::new(Arc::new(
            PostgresClientStorage::connect_isolated().await.unwrap(),
        ));
        create_conversation(&runtime, "conv").await;
        start_turn(&runtime, "conv", "turn", 1).await;
        for chunk in (0..size).collect::<Vec<_>>().chunks(100) {
            let graph_id = format!("graph-{}", chunk[0]);
            create_graph(
                &runtime,
                &graph_id,
                CreateTaskGraphCommand {
                    graph_id: graph_id.clone(),
                    owner_user_id: "user-1".into(),
                    source_entity_type: "conversation_turn".into(),
                    source_entity_id: "turn".into(),
                    tasks: chunk
                        .iter()
                        .map(|i| task(&format!("task-{i}"), "conv", json!({})))
                        .collect(),
                    dependencies: chunk
                        .windows(2)
                        .map(|w| LocalTaskDependency {
                            task_id: format!("task-{}", w[1]),
                            prerequisite_task_id: format!("task-{}", w[0]),
                        })
                        .collect(),
                },
            )
            .await;
        }
        let history = HostCommand::GetConversationHistory(
            chatos_local_agent_protocol::GetConversationHistoryCommand {
                owner_user_id: "user-1".into(),
                conversation_id: "conv".into(),
                before_cursor: None,
                limit: 10,
                local_turn_ids: Some(Vec::new()),
            },
        );
        let graph = |summary_only| {
            HostCommand::GetMessageTaskGraph(GetMessageTaskGraphCommand {
                summary_only,
                owner_user_id: "user-1".into(),
                source_conversation_id: "conv".into(),
                source_turn_id: "turn".into(),
                source_user_message_id: Some("message-turn".into()),
            })
        };
        for (name, command) in [
            ("history", history),
            ("graph", graph(false)),
            ("summary", graph(true)),
        ] {
            COUNT.store(0, Ordering::Relaxed);
            let response = runtime.handle(request(name, command)).await;
            let reads = COUNT.load(Ordering::Relaxed);
            let bytes = serde_json::to_vec(&response).unwrap().len();
            let value = serde_json::to_value(response).unwrap();
            assert_eq!(value["ok"], true, "{value}");
            let max_queries = if size == 200 { 12 } else { 8 };
            match name {
                "graph" => {
                    let graph = &value["result"]["graph"];
                    assert_eq!(graph["nodes"].as_array().unwrap().len(), size);
                    assert_eq!(
                        graph["edges"].as_array().unwrap().len(),
                        size - size.div_ceil(100)
                    );
                }
                "summary" => {
                    let summary = &value["result"]["summary"];
                    assert_eq!(summary["task_turn_ids"], json!(["turn"]));
                    assert!(summary["preferred_task_id"].is_string());
                    assert!(bytes < 1024);
                }
                _ => assert_eq!(
                    value["result"]["page"]["task_graph_turn_ids"],
                    json!(["turn"])
                ),
            }
            assert!(
                reads > 0 && reads <= max_queries,
                "{reads} queries for {name}"
            );
            println!("nodes={size} {name} statements={reads} response_bytes={bytes}");
        }
    }
}
