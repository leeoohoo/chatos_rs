// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use chatos_local_agent_protocol::LocalTaskSpec;
use serde_json::json;

fn task(task_id: &str) -> LocalTaskSpec {
    LocalTaskSpec {
        task_id: task_id.to_string(),
        title: format!("Task {task_id}"),
        profile_key: "task_execution".to_string(),
        model_config_ref: "model-1".to_string(),
        model_config_revision: "revision-1".to_string(),
        capability_policy_revision: "policy-1".to_string(),
        input: json!({"prompt": task_id}),
        max_iterations: 6,
    }
}

fn graph(graph_id: &str, task_ids: &[&str]) -> CreateTaskGraphCommand {
    CreateTaskGraphCommand {
        graph_id: graph_id.to_string(),
        owner_user_id: "user-1".to_string(),
        source_entity_type: "conversation".to_string(),
        source_entity_id: "conversation-1".to_string(),
        tasks: task_ids.iter().map(|task_id| task(task_id)).collect(),
        dependencies: vec![LocalTaskDependency {
            task_id: task_ids[1].to_string(),
            prerequisite_task_id: task_ids[0].to_string(),
        }],
    }
}

fn command(command_id: &str, fingerprint: &str) -> IdempotentCommand {
    IdempotentCommand {
        command_id: command_id.to_string(),
        request_fingerprint: fingerprint.to_string(),
        persist_receipt: true,
    }
}

#[tokio::test]
async fn creates_and_replays_complete_task_graph() {
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    let spec = graph("graph-1", &["task-root", "task-child"]);
    let created = storage
        .create_task_graph(&command("create-1", "graph-1"), &spec, 10_000)
        .await
        .expect("create graph");
    let replay = storage
        .create_task_graph(&command("create-1", "graph-1"), &spec, 20_000)
        .await
        .expect("replay graph");
    assert_eq!(created, replay);
    assert_eq!(created.tasks[0].task_id, "task-child");
    assert_eq!(created.tasks[0].status, LocalTaskStatus::Pending);
    assert_eq!(created.tasks[1].task_id, "task-root");
    assert_eq!(created.tasks[1].status, LocalTaskStatus::Ready);
    assert_eq!(created.status, LocalTaskGraphStatus::Pending);
    assert_eq!(created.dependencies, spec.dependencies);
    assert_eq!(created.created_at_unix_ms, 10_000);

    let loaded = storage
        .get_task_graph("user-1", "graph-1")
        .await
        .expect("get graph")
        .expect("stored graph");
    assert_eq!(loaded, created);

    storage
        .start_next_task_run("user-1", "run-root", "event-run-root", 30_000)
        .await
        .expect("start task")
        .expect("ready task");
    let running = storage
        .get_task_graph("user-1", "graph-1")
        .await
        .expect("get graph")
        .expect("stored graph");
    assert_eq!(running.status, LocalTaskGraphStatus::Running);
}

#[tokio::test]
async fn graph_scoped_dispatch_never_starts_an_unrelated_ready_task() {
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    storage
        .create_task_graph(
            &command("create-1", "graph-1"),
            &graph("graph-1", &["task-1-root", "task-1-child"]),
            10_000,
        )
        .await
        .expect("create first graph");
    storage
        .create_task_graph(
            &command("create-2", "graph-2"),
            &graph("graph-2", &["task-2-root", "task-2-child"]),
            20_000,
        )
        .await
        .expect("create second graph");

    let run = storage
        .start_next_task_run_for_graph("user-1", "graph-2", "run-graph-2", "event-graph-2", 30_000)
        .await
        .expect("dispatch graph")
        .expect("ready graph root");

    assert_eq!(run.owner_entity_id, "task-2-root");
    let first = storage
        .get_task_graph("user-1", "graph-1")
        .await
        .expect("load first graph")
        .expect("first graph");
    let second = storage
        .get_task_graph("user-1", "graph-2")
        .await
        .expect("load second graph")
        .expect("second graph");
    assert_eq!(first.tasks[1].status, LocalTaskStatus::Ready);
    assert_eq!(second.tasks[1].status, LocalTaskStatus::Ready);
    assert_eq!(
        second.tasks[1].active_run_id.as_deref(),
        Some("run-graph-2")
    );
}

#[tokio::test]
async fn graph_conflicts_roll_back_atomically() {
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    let first = graph("graph-1", &["task-1", "task-2"]);
    storage
        .create_task_graph(&command("create-1", "graph-1"), &first, 10_000)
        .await
        .expect("create graph");
    let duplicate_graph = storage
        .create_task_graph(&command("create-2", "duplicate"), &first, 20_000)
        .await
        .expect_err("duplicate graph must conflict");
    assert!(matches!(duplicate_graph, ClientStorageError::Conflict(_)));

    let second = graph("graph-2", &["task-1", "task-3"]);
    let duplicate_task = storage
        .create_task_graph(&command("create-3", "graph-2"), &second, 30_000)
        .await
        .expect_err("duplicate task must conflict");
    assert!(matches!(duplicate_task, ClientStorageError::Conflict(_)));
    assert!(storage
        .get_task_graph("user-1", "graph-2")
        .await
        .expect("get graph")
        .is_none());
}

#[tokio::test]
async fn task_run_query_rejects_invalid_input() {
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    assert!(matches!(
        storage.list_task_runs("user-1", "missing-task", 10).await,
        Err(ClientStorageError::NotFound(_))
    ));
    assert!(matches!(
        storage.list_task_runs("user-1", "missing-task", 0).await,
        Err(ClientStorageError::InvalidState(_))
    ));
}

#[tokio::test]
async fn latest_task_run_batch_returns_one_run_per_requested_task() {
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    storage
        .create_task_graph(
            &command("create-latest-batch", "graph-latest-batch"),
            &graph(
                "graph-latest-batch",
                &["task-batch-root", "task-batch-child"],
            ),
            10_000,
        )
        .await
        .expect("create graph");
    storage
        .start_next_task_run("user-1", "run-batch-root", "event-batch-root", 20_000)
        .await
        .expect("start Task")
        .expect("root Run");

    let runs = storage
        .latest_task_runs(
            "user-1",
            &[
                "task-batch-root".to_string(),
                "task-batch-child".to_string(),
            ],
        )
        .await
        .expect("latest Runs");

    assert_eq!(runs.len(), 1);
    assert_eq!(runs[0].run_id, "run-batch-root");
    assert_eq!(runs[0].owner_entity_id, "task-batch-root");
    assert!(storage
        .latest_task_runs("user-1", &[])
        .await
        .expect("empty query")
        .is_empty());
    let oversized = vec!["task".to_string(); 201];
    assert!(matches!(
        storage.latest_task_runs("user-1", &oversized).await,
        Err(ClientStorageError::InvalidState(_))
    ));
}

#[tokio::test]
async fn evidence_uses_current_task_input_for_an_owner_scoped_historical_run() {
    let storage = PostgresClientStorage::connect_isolated().await.unwrap();
    storage
        .create_task_graph(
            &command("create-evidence", "graph-evidence"),
            &graph("graph-evidence", &["first", "second"]),
            10_000,
        )
        .await
        .unwrap();
    storage
        .start_next_task_run("user-1", "older", "start-older", 11_000)
        .await
        .unwrap()
        .unwrap();
    sqlx::query(
        "UPDATE local_tasks SET input_json = $1, active_run_id = NULL WHERE task_id = 'first'",
    )
    .bind(json!({"acceptance_criteria":["Current criterion"]}).to_string())
    .execute(&storage.pool)
    .await
    .unwrap();
    let source = storage
        .task_run_evidence_source("user-1", "older")
        .await
        .unwrap()
        .unwrap();
    assert_eq!(source.task_id, "first");
    assert_eq!(
        source.task_input["acceptance_criteria"][0],
        "Current criterion"
    );
    assert!(storage
        .task_run_evidence_source("user-2", "older")
        .await
        .unwrap()
        .is_none());
}

#[tokio::test]
async fn latest_task_run_batch_returns_only_bounded_presentation_data() {
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    storage
        .create_task_graph(
            &command("create-bounded-batch", "graph-bounded-batch"),
            &graph(
                "graph-bounded-batch",
                &["task-bounded-root", "task-bounded-child"],
            ),
            10_000,
        )
        .await
        .expect("create graph");
    storage
        .start_next_task_run("user-1", "run-bounded-root", "event-bounded-root", 20_000)
        .await
        .expect("start Task")
        .expect("root Run");
    let hidden = "private-checkpoint".repeat(50_000);
    let visible = "v".repeat(20_000);
    let outcome = json!({
        "content": visible,
        "reason_code": "execution_interrupted",
        "private_internal_state": hidden,
        "task_acceptance": {
            "result_status": "blocked",
            "reason": "Waiting for an external decision",
            "acceptance_checks": []
        }
    });
    sqlx::query(
        "UPDATE local_agent_runs SET checkpoint_json = convert_to($1,'UTF8'), continuation_input_json = $2, \
         terminal_outcome_json = $3 WHERE run_id = $4",
    )
    .bind(json!({"hidden": hidden}).to_string())
    .bind(json!({"hidden": hidden}).to_string())
    .bind(outcome.to_string())
    .bind("run-bounded-root")
    .execute(&storage.pool)
    .await
    .expect("seed large operational state");

    let runs = storage
        .latest_task_runs("user-1", &["task-bounded-root".to_string()])
        .await
        .expect("latest Run presentation");
    let encoded = serde_json::to_vec(&runs).expect("encode presentation");
    let text = String::from_utf8(encoded).expect("UTF-8 JSON");
    assert!(
        text.len() < 10_000,
        "graph Run presentation must stay bounded"
    );
    assert!(!text.contains("private-checkpoint"));
    assert_eq!(
        runs[0].terminal_outcome.as_ref().unwrap()["reason_code"],
        "execution_interrupted"
    );
    assert_eq!(
        runs[0]
            .terminal_outcome
            .as_ref()
            .and_then(|value| value.get("content"))
            .and_then(serde_json::Value::as_str)
            .map(str::len),
        Some(4_096)
    );
    assert_eq!(
        runs[0]
            .terminal_outcome
            .as_ref()
            .and_then(|value| value.pointer("/task_acceptance/result_status"))
            .and_then(serde_json::Value::as_str),
        Some("blocked")
    );
}

#[tokio::test]
async fn latest_task_run_batch_isolates_a_corrupt_terminal_payload() {
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    storage
        .create_task_graph(
            &command("create-corrupt-batch", "graph-corrupt-batch"),
            &graph(
                "graph-corrupt-batch",
                &["task-corrupt-root", "task-corrupt-child"],
            ),
            10_000,
        )
        .await
        .expect("create graph");
    storage
        .start_next_task_run("user-1", "run-corrupt-root", "event-corrupt-root", 20_000)
        .await
        .expect("start Task")
        .expect("root Run");
    sqlx::query(
        "UPDATE local_agent_runs SET terminal_outcome_json = '{not-json' WHERE run_id = $1",
    )
    .bind("run-corrupt-root")
    .execute(&storage.pool)
    .await
    .expect("seed corrupt legacy payload");

    let runs = storage
        .latest_task_runs("user-1", &["task-corrupt-root".to_string()])
        .await
        .expect("corrupt outcome must not hide the whole Task graph");

    assert_eq!(runs.len(), 1);
    assert_eq!(runs[0].run_id, "run-corrupt-root");
    assert!(runs[0].terminal_outcome.is_none());
}

#[tokio::test]
async fn task_queries_use_the_linked_terminal_run() {
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    storage
        .create_task_graph(
            &command("create-result", "graph-result"),
            &graph("graph-result", &["task-result", "task-after-result"]),
            10_000,
        )
        .await
        .expect("create graph");
    storage
        .start_next_task_run("user-1", "run-result", "event-result", 20_000)
        .await
        .expect("start task")
        .expect("ready task");
    sqlx::query(
        "UPDATE local_agent_runs SET status = 'succeeded', terminal_outcome_json = $1 WHERE run_id = 'run-result'",
    )
    .bind(json!({"content": "Godot project; run with godot --path ."}).to_string())
    .execute(&storage.pool)
    .await
    .expect("store terminal outcome");

    sqlx::query("UPDATE local_tasks SET active_run_id = NULL, terminal_run_id = 'run-result', status = 'succeeded' WHERE task_id = 'task-result'")
        .execute(&storage.pool).await.unwrap();
    let graph = storage
        .get_task_graph("user-1", "graph-result")
        .await
        .expect("get graph")
        .expect("stored graph");
    let task = graph
        .tasks
        .iter()
        .find(|task| task.task_id == "task-result")
        .expect("result task");
    assert_eq!(task.terminal_run_id.as_deref(), Some("run-result"));
    assert_eq!(
        task.result_summary.as_deref(),
        Some("Godot project; run with godot --path .")
    );
}

#[tokio::test]
async fn idle_task_materialization_does_not_wait_for_the_postgres_writer() {
    let root = tempfile::tempdir().expect("temporary database root");
    let storage = PostgresClientStorage::connect_local(&root.path().join("agent.pgstore"))
        .await
        .expect("storage");
    let mut writer = storage.acquire_write().await.expect("writer connection");
    PostgresClientStorage::begin_write(&mut writer)
        .await
        .expect("hold write reservation");

    let result = tokio::time::timeout(
        std::time::Duration::from_millis(250),
        storage.start_next_task_run("user-1", "run-idle", "event-idle", 10_000),
    )
    .await
    .expect("idle scheduler must stay read-only")
    .expect("idle task lookup");
    assert!(result.is_none());

    PostgresClientStorage::finish_write(&mut writer, Ok(()))
        .await
        .expect("release writer");
}

#[tokio::test]
async fn regression_graph_list_matches_detail_after_run_creation() {
    let storage = PostgresClientStorage::connect_isolated().await.unwrap();
    storage
        .create_task_graph(&command("audit", "g"), &graph("g", &["a", "b"]), 10000)
        .await
        .unwrap();
    storage
        .start_next_task_run("user-1", "run-a", "event-a", 20000)
        .await
        .unwrap()
        .unwrap();
    let graph = storage
        .get_task_graph("user-1", "g")
        .await
        .unwrap()
        .unwrap();
    let list = storage
        .list_task_graphs(
            "user-1",
            LocalTaskGraphListScope::All,
            None,
            None,
            None,
            None,
            None,
            10,
        )
        .await
        .unwrap();
    assert_eq!(graph.status, LocalTaskGraphStatus::Running);
    assert_eq!(graph.status, list.graphs[0].status);
}

#[tokio::test]
async fn graph_index_and_detail_agree_for_every_status_pair_and_scope() {
    use LocalTaskStatus::*;
    let storage = PostgresClientStorage::connect_isolated().await.unwrap();
    storage
        .create_task_graph(
            &command("statuses", "all"),
            &graph("all", &["a", "b"]),
            1000,
        )
        .await
        .unwrap();
    let states = [
        Pending, Ready, Running, Succeeded, Failed, Cancelled, Blocked,
    ];
    for a in states {
        for b in states {
            sqlx::query(
                "UPDATE local_tasks SET status = CASE task_id WHEN 'a' THEN $1 ELSE $2 END",
            )
            .bind(a.as_str())
            .bind(b.as_str())
            .execute(&storage.pool)
            .await
            .unwrap();
            let status = storage
                .get_task_graph("user-1", "all")
                .await
                .unwrap()
                .unwrap()
                .status;
            let active = matches!(
                status,
                LocalTaskGraphStatus::Pending | LocalTaskGraphStatus::Running
            );
            for (scope, included) in [
                (LocalTaskGraphListScope::Active, active),
                (LocalTaskGraphListScope::Terminal, !active),
            ] {
                let list = storage
                    .list_task_graphs("user-1", scope, None, None, None, None, None, 10)
                    .await
                    .unwrap();
                assert_eq!(
                    list.graphs.first().map(|g| g.status),
                    included.then_some(status),
                    "{a:?} + {b:?}"
                );
            }
        }
    }
}

async fn guidance_fixture(storage: &PostgresClientStorage) -> CreateTaskGraphCommand {
    use crate::LocalConversationStore;
    use chatos_local_agent_protocol::{
        CreateConversationCommand, LocalConversationResourceBinding, LocalConversationResourceKind,
    };
    storage
        .create_conversation(
            &command("conversation", "conversation"),
            &CreateConversationCommand {
                owner_user_id: "user-1".into(),
                conversation_id: "source".into(),
                title: "Project".into(),
                resource: Some(LocalConversationResourceBinding {
                    kind: LocalConversationResourceKind::Project,
                    resource_id: "alpha".into(),
                }),
            },
            50,
        )
        .await
        .unwrap();
    let mut spec = graph("graph-1", &["task-root", "task-child"]);
    spec.tasks.truncate(1);
    spec.dependencies.clear();
    spec.source_entity_type = "agent_direct_message".into();
    spec.tasks[0].input = json!({
        "prompt":"original", "agent_direct_room_id":"room", "agent_id":"agent",
        "agent_work":{"work_ref":"work-1"},
        "agent_direct_message_id":"conversation-1", "source_conversation_id":"source", "project_id":"alpha"
    });
    storage
        .create_task_graph(&command("create", "create"), &spec, 100)
        .await
        .unwrap();
    spec
}

#[tokio::test]
async fn task_guidance_resume_binds_the_original_sender_before_claim() {
    use crate::LocalAgentRunStore;
    use chatos_local_agent_protocol::{RetryTaskCommand, TaskGuidanceSource, TaskResumeMessage};
    let db = PostgresClientStorage::connect_isolated().await.unwrap();
    guidance_fixture(&db).await;
    sqlx::query("UPDATE local_tasks SET status='blocked' WHERE task_id='task-root'")
        .execute(&db.pool)
        .await
        .unwrap();
    let mut retry = RetryTaskCommand {
        owner_user_id: "user-1".into(),
        task_id: "task-root".into(),
        expected_version: 1,
        coordinator_run_id: None,
        retry_instruction: Some("verify checksum".into()),
        resume_message: Some(TaskResumeMessage {
            agent_id: "other".into(),
            room_id: "room".into(),
            message_id: "continue".into(),
            source_order: 30,
            source: TaskGuidanceSource {
                sender_kind: "human".into(),
                content: "only publish staging".into(),
            },
        }),
    };
    assert!(db
        .retry_task_command(&command("wrong", "wrong"), &retry, 105)
        .await
        .is_err());
    retry.resume_message.as_mut().unwrap().agent_id = "agent".into();
    for _ in 0..2 {
        db.retry_task_command(&command("right", "right"), &retry, 106)
            .await
            .unwrap();
    }
    db.start_next_task_run_for_graph("user-1", "graph-1", "retry-1", "start", 120)
        .await
        .unwrap()
        .unwrap();
    let claimed = db
        .claim_next_run(
            &command("claimed", "claimed"),
            "user-1",
            "worker",
            "token",
            121,
            10000,
            "claimed",
        )
        .await
        .unwrap()
        .unwrap()
        .run;
    assert_eq!(
        claimed.input["retry_instructions"],
        json!(["verify checksum"])
    );
    let events = claimed.continuation_input.unwrap();
    let guidance = events["guidance"].as_array().unwrap();
    assert_eq!(guidance.len(), 1);
    assert_eq!(guidance[0]["source"]["content"], "only publish staging");
    assert_eq!(guidance[0]["source"]["sender_kind"], "human");
}

#[tokio::test]
async fn task_guidance_changes_queued_steps_atomically_and_retires_only_unissued_calls() {
    use crate::LocalAgentRunStore;
    use chatos_local_agent_protocol::{GuideTaskCommand, TaskGuidanceSource, TaskGuidanceTarget};
    let db = PostgresClientStorage::connect_isolated().await.unwrap();
    let mut spec = guidance_fixture(&db).await;
    spec.graph_id = "graph-2".into();
    spec.tasks[0].task_id = "second".into();
    spec.tasks[0].input["agent_work"]["revision"] = json!(42);
    assert!(matches!(
        db.create_task_graph(&command("fresh", "fresh"), &spec, 101)
            .await,
        Err(ClientStorageError::Conflict(_))
    ));
    spec.tasks[0].input["prompt"] = json!("another step");
    db.create_task_graph(&command("two", "two"), &spec, 101)
        .await
        .unwrap();
    let mut change = GuideTaskCommand {
        owner_user_id: "user-1".into(),
        graph_id: "graph-1".into(),
        task_id: "task-root".into(),
        agent_id: "agent".into(),
        room_id: "room".into(),
        run_id: String::new(),
        source_message_id: "conversation-1".into(),
        message_id: "next".into(),
        expected_version: 1,
        instruction: "check locally".into(),
        source_order: Some(20),
        source: Some(TaskGuidanceSource {
            sender_kind: "human".into(),
            content: "no production writes".into(),
        }),
        also: vec![TaskGuidanceTarget {
            graph_id: "graph-2".into(),
            task_id: "second".into(),
            source_message_id: "conversation-1".into(),
            run_id: String::new(),
            expected_version: 9,
        }],
    };
    assert!(db
        .guide_task(&command("stale", "stale"), &change, 110)
        .await
        .is_err());
    let n: i64 = sqlx::query_scalar("SELECT count(*) FROM local_task_work_updates")
        .fetch_one(&db.pool)
        .await
        .unwrap();
    assert_eq!(n, 0);
    change.also[0].expected_version = 1;
    for id in ["both", "both", "duplicate"] {
        db.guide_task(&command(id, id), &change, 115).await.unwrap();
    }
    let late = GuideTaskCommand {
        source_order: Some(19),
        message_id: "earlier".into(),
        ..change.clone()
    };
    assert!(matches!(
        db.guide_task(&command("late", "late"), &late, 116).await,
        Err(ClientStorageError::Conflict(_))
    ));
    let n: i64 = sqlx::query_scalar("SELECT count(*) FROM local_task_work_updates")
        .fetch_one(&db.pool)
        .await
        .unwrap();
    assert_eq!(n, 2);
    db.start_next_task_run_for_graph("user-1", "graph-1", "run-1", "start", 120)
        .await
        .unwrap()
        .unwrap();
    let claimed = db
        .claim_next_run(
            &command("claim", "claim"),
            "user-1",
            "worker",
            "token",
            121,
            10000,
            "claimed",
        )
        .await
        .unwrap()
        .unwrap();
    assert_eq!(
        claimed.run.continuation_input.unwrap()["guidance"][0]["source"]["content"],
        "no production writes"
    );
    sqlx::query(
        "UPDATE local_agent_runs SET status='waiting_tool_result',claim_token=NULL,
                 claim_until_unix_ms=NULL WHERE run_id='run-1'",
    )
    .execute(&db.pool)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO local_agent_tool_invocations(invocation_id,run_id,batch_id,call_id,tool_name,
        arguments_json,side_effecting,status,version,created_at_unix_ms,updated_at_unix_ms)
        VALUES ('pending','run-1','b','pending','execute_command','{}',true,'pending',1,122,122),
               ('issued','run-1','b','issued','execute_command','{}',true,'running',1,122,122)",
    )
    .execute(&db.pool)
    .await
    .unwrap();
    change.also.clear();
    change.expected_version = db
        .get_task_graph("user-1", "graph-1")
        .await
        .unwrap()
        .unwrap()
        .tasks[0]
        .version;
    change.run_id = "run-1".into();
    change.message_id = "changed".into();
    change.source_order = Some(21);
    change.source.as_mut().unwrap().content = "do not publish".into();
    db.guide_task(&command("stop", "stop"), &change, 125)
        .await
        .unwrap();
    let evidence = db
        .task_run_evidence_source("user-1", "run-1")
        .await
        .unwrap()
        .unwrap();
    assert_eq!(evidence.queued_context_revision, Some(21));
    assert_eq!(evidence.claimed_context_revision, Some(20));
    let rows: Vec<(String, String, Option<String>)> = sqlx::query_as(
        "SELECT invocation_id,status,result_json
        FROM local_agent_tool_invocations ORDER BY invocation_id",
    )
    .fetch_all(&db.pool)
    .await
    .unwrap();
    assert_eq!(rows[0], ("issued".into(), "running".into(), None));
    assert_eq!(rows[1].1, "failed");
    assert_eq!(
        serde_json::from_str::<serde_json::Value>(rows[1].2.as_ref().unwrap()).unwrap()["executed"],
        false
    );
    assert_eq!(
        db.get_run("run-1").await.unwrap().unwrap().status.as_str(),
        "waiting_tool_result"
    );
}

#[tokio::test]
async fn task_guidance_survives_tool_completion_and_preserves_attempt_and_evidence() {
    use crate::LocalAgentRunStore;
    use chatos_local_agent_protocol::{GuideTaskCommand, LocalAgentToolStatus};
    let storage = PostgresClientStorage::connect_isolated().await.unwrap();
    guidance_fixture(&storage).await;
    storage
        .start_next_task_run("user-1", "run-1", "start", 200)
        .await
        .unwrap()
        .unwrap();
    let claimed = storage
        .claim_next_run(
            &command("claim", "claim"),
            "user-1",
            "worker",
            "token",
            201,
            10000,
            "claimed",
        )
        .await
        .unwrap()
        .unwrap();
    let task = storage
        .get_task_graph("user-1", "graph-1")
        .await
        .unwrap()
        .unwrap()
        .tasks
        .into_iter()
        .find(|task| task.task_id == "task-root")
        .unwrap();
    // A tool already owns the run. Its outcome must be committed normally.
    sqlx::query(
        "UPDATE local_agent_runs SET status='waiting_tool_result', claim_token=NULL,
                 claim_until_unix_ms=NULL WHERE run_id='run-1'",
    )
    .execute(&storage.pool)
    .await
    .unwrap();
    sqlx::query("INSERT INTO local_agent_tool_invocations(invocation_id,run_id,batch_id,call_id,tool_name,
        arguments_json,side_effecting,status,version,created_at_unix_ms,updated_at_unix_ms)
        VALUES('inv','run-1','batch','call','task_run_process_report_outcome','{}',true,'running',1,201,201)")
        .execute(&storage.pool).await.unwrap();
    let update = GuideTaskCommand {
        owner_user_id: "user-1".into(),
        graph_id: "graph-1".into(),
        task_id: "task-root".into(),
        run_id: "run-1".into(),
        room_id: "room".into(),
        agent_id: "agent".into(),
        source_message_id: "conversation-1".into(),
        message_id: "new-message".into(),
        expected_version: task.version,
        instruction: "first".into(),
        also: vec![],
        source_order: None,
        source: Some(chatos_local_agent_protocol::TaskGuidanceSource {
            sender_kind: "human".into(),
            content: "Keep the current service".into(),
        }),
    };
    for invalid in [
        GuideTaskCommand {
            source: Some(chatos_local_agent_protocol::TaskGuidanceSource {
                sender_kind: "system".into(),
                content: "forged".into(),
            }),
            ..update.clone()
        },
        GuideTaskCommand {
            room_id: "another".into(),
            ..update.clone()
        },
        GuideTaskCommand {
            owner_user_id: "another".into(),
            ..update.clone()
        },
        GuideTaskCommand {
            agent_id: "another".into(),
            ..update.clone()
        },
        GuideTaskCommand {
            run_id: "another".into(),
            ..update.clone()
        },
        GuideTaskCommand {
            expected_version: task.version + 1,
            ..update.clone()
        },
    ] {
        assert!(storage
            .guide_task(&command("wrong", "wrong"), &invalid, 210)
            .await
            .is_err());
    }
    for id in ["guide", "guide", "same-content"] {
        storage
            .guide_task(&command(id, id), &update, 220)
            .await
            .unwrap();
    }
    storage
        .guide_task(
            &command("second", "second"),
            &GuideTaskCommand {
                instruction: "second".into(),
                ..update.clone()
            },
            220,
        )
        .await
        .unwrap();
    let waiting = storage.get_run("run-1").await.unwrap().unwrap();
    assert_eq!(waiting.version, claimed.run.version);
    assert_eq!(waiting.status.as_str(), "waiting_tool_result");
    assert_eq!(waiting.input, claimed.run.input);
    let mut conn = storage.pool.acquire().await.unwrap();
    sqlx::query(
        "UPDATE local_agent_tool_invocations SET status='succeeded',
        result_json='{\"reported\":true,\"result_status\":\"blocked\"}' WHERE invocation_id='inv'",
    )
    .execute(&mut *conn)
    .await
    .unwrap();
    crate::tool_store_execution::advance_run_after_tool(
        &mut conn,
        "run-1",
        "batch",
        LocalAgentToolStatus::Succeeded,
        "tool-event",
        230,
    )
    .await
    .unwrap();
    assert!(
        crate::task_lifecycle::reported_task_outcome(&mut conn, "run-1")
            .await
            .unwrap()
            .is_none()
    );
    drop(conn);
    let next = storage
        .claim_next_run(
            &command("claim2", "claim2"),
            "user-1",
            "worker",
            "token2",
            240,
            10000,
            "claimed2",
        )
        .await
        .unwrap()
        .unwrap();
    assert_eq!(next.run.run_id, "run-1");
    let input = next.run.continuation_input.unwrap();
    assert_eq!(input["type"], "tool_results");
    assert_eq!(
        input["invocations"][0]["result"]["result_status"],
        "blocked"
    );
    assert_eq!(
        input["guidance"],
        json!([
            {"message_id":"new-message","role":"agent","message":"first",
             "source":{"sender_kind":"human","content":"Keep the current service"}},
            {"message_id":"new-message","role":"agent","message":"second"}
        ])
    );
    assert!(chatos_local_agent_protocol::completed_task_acceptance_report(Some(&input)).is_none());
    // Repeating an already incorporated supplement cannot supersede a later model claim.
    storage
        .guide_task(&command("again", "again"), &update, 250)
        .await
        .unwrap();
    let current = storage.get_run("run-1").await.unwrap().unwrap();
    assert_eq!(current.version, next.run.version);
    assert_eq!(current.status.as_str(), "model_running");
}
