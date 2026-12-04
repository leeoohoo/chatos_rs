// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
#[path = "task_followup_dispatch_tests.rs"]
mod dispatch;
#[path = "task_followup_memory_tests.rs"]
mod memory;
use crate::{LocalAgentTaskStore, LocalAgentToolStore};
use chatos_local_agent_protocol::{
    CreateTaskGraphCommand, LocalAgentRunClaim, LocalAgentToolBatch, LocalAgentToolCall,
    LocalAgentToolOutcome, LocalTaskDependency, LocalTaskSpec, LocalTaskStatus,
    ResolveTaskFollowupCommand, TaskFollowupAction, TaskFollowupDecision,
};

fn graph(id: &str, source: &str, ids: &[&str]) -> CreateTaskGraphCommand {
    CreateTaskGraphCommand {
        graph_id: id.into(),
        owner_user_id: "user-1".into(),
        source_entity_type: "conversation_turn".into(),
        source_entity_id: source.into(),
        tasks: ids
            .iter()
            .map(|id| LocalTaskSpec {
                task_id: (*id).into(),
                title: format!("Work {id}"),
                profile_key: "task_execution".into(),
                model_config_ref: "model-1".into(),
                model_config_revision: "revision-1".into(),
                capability_policy_revision: "policy-1".into(),
            input: json!({"objective": format!("Publish {id}"), "prompt": "Publish",
                "source_conversation_id": if source == "turn-other" { "conversation-2" } else { "conversation-1" }}),
                max_iterations: 8,
            })
            .collect(),
        dependencies: vec![],
    }
}

async fn fixture(storage: &SqliteClientStorage) -> LocalAgentRunClaim {
    create(storage, "conversation-1").await;
    start(storage, &turn("conversation-1", 1, "original"), 2_000)
        .await
        .unwrap();
    let main = claim(storage, "main-original", 3_000).await.unwrap();
    assert_eq!(main.run.run_id, "run-original");
    let mut work = graph(
        "graph-original",
        "turn-original",
        &["root", "child", "spare"],
    );
    work.dependencies.push(LocalTaskDependency {
        task_id: "child".into(),
        prerequisite_task_id: "root".into(),
    });
    storage
        .create_task_graph(&idempotency("create-work"), &work, 4_000)
        .await
        .unwrap();
    storage
        .start_next_task_run("user-1", "run-task", "task-start", 5_000)
        .await
        .unwrap()
        .unwrap();
    let task = claim(storage, "task-original", 6_000).await.unwrap();
    assert_eq!(task.run.owner_entity_id, "root");
    task
}

async fn claim(storage: &SqliteClientStorage, id: &str, now: i64) -> Option<LocalAgentRunClaim> {
    storage
        .claim_next_run(
            &idempotency(&format!("claim-{id}")),
            "user-1",
            "worker",
            &format!("token-{id}"),
            now,
            now + 100_000,
            &format!("event-{id}"),
        )
        .await
        .unwrap()
}

fn transition(claim: &LocalAgentRunClaim, status: LocalAgentRunStatus, id: &str) -> RunTransition {
    RunTransition {
        run_id: claim.run.run_id.clone(),
        claim_token: claim.claim_token.clone(),
        expected_version: claim.run.version,
        expected_status: LocalAgentRunStatus::ModelRunning,
        next_status: status,
        next_model_attempt: 1,
        next_attempt_at_unix_ms: None,
        pending_tool_batch: None,
        tool_batch: None,
        checkpoint: Some(json!({"history": "preserved"})),
        clear_continuation_input: true,
        terminal_outcome: Some(json!({"answer": "Done"})),
        event_id: format!("event-{id}"),
        event_type: "run_succeeded".into(),
        event_payload: json!({"answer": "Done"}),
        occurred_at_unix_ms: 20_000,
    }
}

async fn guide(storage: &SqliteClientStorage, id: &str) {
    let detail = storage
        .get_conversation("user-1", "conversation-1")
        .await
        .unwrap()
        .unwrap();
    let main = storage.get_run("run-original").await.unwrap().unwrap();
    storage
        .guide_conversation_turn(
            &idempotency(id),
            &GuideConversationTurnCommand {
                owner_user_id: "user-1".into(),
                conversation_id: "conversation-1".into(),
                expected_conversation_version: detail.conversation.version,
                turn_id: "turn-original".into(),
                expected_run_version: Some(main.version),
                message_id: id.into(),
                message: "Stop publishing; inspect only".into(),
                message_metadata: json!({}),
                attachments: vec![],
            },
            &format!("event-{id}"),
            10_000,
        )
        .await
        .unwrap();
}

fn review(
    run: &str,
    message: &str,
    actions: &[(&str, TaskFollowupAction)],
) -> ResolveTaskFollowupCommand {
    ResolveTaskFollowupCommand {
        owner_user_id: "user-1".into(),
        run_id: run.into(),
        review_message_id: message.into(),
        decisions: actions
            .iter()
            .map(|(id, action)| TaskFollowupDecision {
                task_id: (*id).into(),
                action: *action,
                reason: "Latest user requirement reviewed".into(),
            })
            .collect(),
    }
}

fn unchanged(message: &str) -> ResolveTaskFollowupCommand {
    review(
        "run-original",
        message,
        &[
            ("root", TaskFollowupAction::Continue),
            ("child", TaskFollowupAction::Continue),
            ("spare", TaskFollowupAction::Continue),
        ],
    )
}

async fn blocked(storage: &SqliteClientStorage) {
    assert!(storage
        .start_next_task_run("user-1", "must-not-start", "no-start", 11_000)
        .await
        .unwrap()
        .is_none());
    // Main Chat remains runnable while explicitly held Tasks stay paused.
    let main = claim(storage, "review-main", 11_000).await.unwrap();
    assert_eq!(main.run.profile_key, "main_chat");
    assert_eq!(main.run.input["task_followup_review"]["pending"], false);
    assert!(claim(storage, "blocked-task", 12_000).await.is_none());
}

async fn hold_all(storage: &SqliteClientStorage, message: &str, now: i64) {
    storage.resolve_task_followup(
        &idempotency(&format!("hold-{message}")),
        &review("run-original", message, &[
            ("root", TaskFollowupAction::Clarify),
            ("child", TaskFollowupAction::Clarify),
            ("spare", TaskFollowupAction::Clarify),
        ]),
        now,
    ).await.unwrap();
}

#[tokio::test]
async fn advisory_candidates_do_not_pause_existing_work_or_block_a_new_graph() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
    let old_claim = fixture(&storage).await;
    guide(&storage, "followup-1").await;
    let current = storage.get_run("run-task").await.unwrap().unwrap();
    assert_eq!(current.status, LocalAgentRunStatus::ModelRunning);
    assert_eq!(current.claim_token, Some(old_claim.claim_token.clone()));

    let new = graph("independent", "turn-original", &["new"]);
    let created = storage.create_task_graph(&idempotency("independent"), &new, 12_000)
        .await.unwrap();
    assert_eq!(created.tasks[0].status, LocalTaskStatus::Ready);
    let main = claim(&storage, "review-main", 12_100).await.unwrap();
    let review_state = &main.run.input["task_followup_review"];
    assert_eq!(review_state["pending"], true);
    assert!(review_state["tasks"].as_array().unwrap().iter().all(|task| task["needs_decision"] == true));

    let output = storage.resolve_task_followup(
        &idempotency("hold-root"),
        &review("run-original", "followup-1", &[("root", TaskFollowupAction::Clarify)]),
        13_000,
    ).await.unwrap();
    assert_eq!(output["tasks"][0]["state"], "held");
    let stale = storage.apply_transition(
        &idempotency("stale"), &transition(&old_claim, LocalAgentRunStatus::Succeeded, "stale"),
    ).await;
    assert!(matches!(stale, Err(ClientStorageError::Conflict(_))));
    let original = storage.get_task_graph("user-1", "graph-original").await.unwrap().unwrap();
    assert_eq!(original.tasks.iter().find(|task| task.task_id == "root").unwrap().input["followup_review_state"], "held");
    assert!(original.tasks.iter().filter(|task| task.task_id != "root").all(|task| task.input.get("followup_review_state").is_none()));
    let ready = storage.start_next_task_run("user-1", "run-spare", "spare-start", 15_000)
        .await.unwrap().unwrap();
    assert_eq!(ready.owner_entity_id, "spare");
}

#[tokio::test]
async fn old_guarded_followup_failure_is_still_requeued_after_upgrade() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
    fixture(&storage).await;
    guide(&storage, "followup-recovery").await;
    let main = claim(&storage, "review-before-omission", 11_000)
        .await
        .unwrap();
    assert_eq!(main.run.profile_key, "main_chat");
    assert_eq!(main.run.input["task_followup_review"]["pending"], true);

    let mut legacy = transition(&main, LocalAgentRunStatus::Failed, "omitted-followup-review");
    legacy.event_type = "task_followup_review_required".into();
    legacy.event_payload = json!({"attempted_status":"succeeded"});
    legacy.terminal_outcome = Some(json!({"error":"A previous Host required review."}));
    let failed = storage.apply_transition(&idempotency("omitted-followup-review"), &legacy)
        .await.unwrap();
    assert_eq!(failed.status, LocalAgentRunStatus::Failed);
    assert_eq!(
        sqlx::query_scalar::<_, String>(
            "SELECT status FROM local_conversation_turns WHERE run_id = ?",
        )
        .bind(&main.run.run_id)
        .fetch_one(&storage.pool)
        .await
        .unwrap(),
        "failed"
    );
    assert_eq!(
        sqlx::query_scalar::<_, i64>(
            "SELECT COUNT(*) FROM local_conversation_messages WHERE message_id = ?",
        )
        .bind(format!("assistant:{}", main.run.run_id))
        .fetch_one(&storage.pool)
        .await
        .unwrap(),
        1
    );

    assert_eq!(
        storage
            .recover_expired_claims("user-1", 21_000)
            .await
            .unwrap(),
        1
    );
    let recovered = storage.get_run(&main.run.run_id).await.unwrap().unwrap();
    assert_eq!(recovered.status, LocalAgentRunStatus::ContinuationReady);
    assert!(recovered.terminal_outcome.is_none());
    assert_eq!(
        sqlx::query_scalar::<_, String>(
            "SELECT status FROM local_conversation_turns WHERE run_id = ?",
        )
        .bind(&main.run.run_id)
        .fetch_one(&storage.pool)
        .await
        .unwrap(),
        "running"
    );
    assert_eq!(
        sqlx::query_scalar::<_, i64>(
            "SELECT COUNT(*) FROM local_conversation_messages WHERE message_id = ?",
        )
        .bind(format!("assistant:{}", main.run.run_id))
        .fetch_one(&storage.pool)
        .await
        .unwrap(),
        0
    );

    let retried = claim(&storage, "review-after-omission", 22_000)
        .await
        .unwrap();
    assert_eq!(retried.run.run_id, main.run.run_id);
    assert_eq!(retried.run.input["task_followup_review"]["pending"], true);
    assert_eq!(storage.get_run("run-task").await.unwrap().unwrap().status, LocalAgentRunStatus::ModelRunning);
}

#[tokio::test]
async fn new_turn_review_is_exact_conversation_scoped_and_cancels_before_replacement() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
    fixture(&storage).await;
    create(&storage, "conversation-2").await;
    start(&storage, &turn("conversation-2", 1, "other"), 7_000)
        .await
        .unwrap();
    storage
        .create_task_graph(
            &idempotency("other-work"),
            &graph("graph-other", "turn-other", &["other"]),
            8_000,
        )
        .await
        .unwrap();
    let main = storage.get_run("run-original").await.unwrap().unwrap();
    storage
        .cancel_run(
            &idempotency("finish-original"),
            "run-original",
            Some(main.version),
            "finish original fixture",
            "finish-original",
            9_000,
        )
        .await
        .unwrap();
    let detail = storage
        .get_conversation("user-1", "conversation-1")
        .await
        .unwrap()
        .unwrap();
    start(
        &storage,
        &turn("conversation-1", detail.conversation.version, "new"),
        10_000,
    )
    .await
    .unwrap();
    let context = storage.get_run("run-new").await.unwrap().unwrap().input;
    assert_eq!(
        context["task_followup_review"]["tasks"]
            .as_array()
            .unwrap()
            .len(),
        3
    );
    let other = storage
        .get_task_graph("user-1", "graph-other")
        .await
        .unwrap()
        .unwrap();
    assert!(other.tasks[0].input.get("followup_review_state").is_none());
    let decisions = review(
        "run-new",
        "message-new",
        &[
            ("root", TaskFollowupAction::Cancel),
            ("child", TaskFollowupAction::Continue),
            ("spare", TaskFollowupAction::Continue),
        ],
    );
    let output = storage
        .resolve_task_followup(&idempotency("stop"), &decisions, 11_000)
        .await
        .unwrap();
    assert!(output["tasks"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|task| task["task_id"] != "spare")
        .all(|task| task["state"] == "cancelled"));
    let old = storage.get_run("run-task").await.unwrap().unwrap();
    assert_eq!(old.status, LocalAgentRunStatus::Cancelled);
    let unrelated = graph("separate", "turn-new", &["unrelated"]);
    storage.create_task_graph(&idempotency("unrelated"), &unrelated, 12_000)
        .await.unwrap();
    let mut replacement = graph("replacement", "turn-new", &["corrected"]);
    replacement.tasks[0].input["supersedes_task_ids"] = json!(["root", "child"]);
    storage
        .create_task_graph(&idempotency("replacement"), &replacement, 12_000)
        .await
        .unwrap();
    let replay = storage
        .resolve_task_followup(&idempotency("stop"), &decisions, 13_000)
        .await
        .unwrap();
    assert_eq!(replay, output);
}

#[tokio::test]
async fn foreign_duplicate_and_stale_decisions_do_not_change_candidates() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
    fixture(&storage).await;
    guide(&storage, "review-old").await;
    for (name, actions) in [
        (
            "foreign",
            vec![
                ("root", TaskFollowupAction::Continue),
                ("child", TaskFollowupAction::Continue),
                ("foreign", TaskFollowupAction::Continue),
            ],
        ),
        (
            "duplicate",
            vec![
                ("root", TaskFollowupAction::Continue),
                ("root", TaskFollowupAction::Cancel),
                ("spare", TaskFollowupAction::Continue),
            ],
        ),
    ] {
        assert!(storage
            .resolve_task_followup(
                &idempotency(name),
                &review("run-original", "review-old", &actions),
                11_000
            )
            .await
            .is_err());
    }
    guide(&storage, "review-new").await;
    assert!(storage
        .resolve_task_followup(
            &idempotency("stale-review"),
            &unchanged("review-old"),
            12_000
        )
        .await
        .is_err());
    let tasks = storage
        .get_task_graph("user-1", "graph-original")
        .await
        .unwrap()
        .unwrap()
        .tasks;
    assert!(tasks.iter().all(|task| task.input.get("followup_review_state").is_none()));
    assert!(tasks
        .iter()
        .all(|task| task.status != LocalTaskStatus::Cancelled));
    storage
        .resolve_task_followup(
            &idempotency("current-review"),
            &unchanged("review-new"),
            13_000,
        )
        .await
        .unwrap();
}

#[tokio::test]
async fn direct_cancellation_reconciles_review_and_remaining_candidates_can_be_resolved() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
    fixture(&storage).await;
    guide(&storage, "followup").await;

    storage
        .cancel_task(
            &idempotency("direct-cancel"),
            "user-1",
            "root",
            None,
            "Latest requirement replaces this work",
            &[],
            "direct-cancel-event",
            11_000,
        )
        .await
        .unwrap();

    let tasks = storage
        .get_task_graph("user-1", "graph-original")
        .await
        .unwrap()
        .unwrap()
        .tasks;
    let status = |id: &str| tasks.iter().find(|task| task.task_id == id).unwrap().status;
    assert_eq!(status("root"), LocalTaskStatus::Cancelled);
    assert_eq!(status("child"), LocalTaskStatus::Cancelled);
    assert_eq!(status("spare"), LocalTaskStatus::Ready);

    let main = claim(&storage, "review-after-direct-cancel", 11_500)
        .await
        .unwrap();
    let reviews = main.run.input["task_followup_review"]["tasks"]
        .as_array()
        .unwrap();
    let review_state = |id: &str| {
        reviews.iter().find(|task| task["task_id"] == id).unwrap()["review_state"].clone()
    };
    assert_eq!(review_state("root"), "cancelled");
    assert_eq!(review_state("child"), "cancelled");
    assert_eq!(review_state("spare"), "pending");

    let output = storage
        .resolve_task_followup(
            &idempotency("resolve-remaining"),
            &review(
                "run-original",
                "followup",
                &[("spare", TaskFollowupAction::Continue)],
            ),
            12_000,
        )
        .await
        .unwrap();
    assert_eq!(output["reviewed"], true);
    assert_eq!(output["tasks"].as_array().unwrap().len(), 1);
    assert_eq!(output["tasks"][0]["task_id"], "spare");
    assert_eq!(output["tasks"][0]["state"], "released");
}

#[tokio::test]
async fn replacement_holds_old_work_until_graph_creation_commits_both_changes() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
    fixture(&storage).await;
    guide(&storage, "replace-followup").await;
    storage
        .resolve_task_followup(
            &idempotency("mark-replace"),
            &review(
                "run-original",
                "replace-followup",
                &[
                    ("root", TaskFollowupAction::Replace),
                    ("child", TaskFollowupAction::Replace),
                    ("spare", TaskFollowupAction::Replace),
                ],
            ),
            11_000,
        )
        .await
        .unwrap();

    let held = storage
        .get_task_graph("user-1", "graph-original")
        .await
        .unwrap()
        .unwrap();
    assert_eq!(
        held.tasks
            .iter()
            .find(|task| task.task_id == "root")
            .unwrap()
            .status,
        LocalTaskStatus::Running
    );
    assert!(held
        .tasks
        .iter()
        .all(|task| task.input["followup_review_state"] == "held"));

    let mut replacement = graph("replacement", "turn-original", &["corrected"]);
    replacement.tasks[0].input["supersedes_task_ids"] = json!(["root", "child", "spare"]);
    replacement.tasks[0].input["followup_message_id"] = json!("replace-followup");
    storage
        .create_task_graph(&idempotency("create-replacement"), &replacement, 12_000)
        .await
        .unwrap();

    let old = storage
        .get_task_graph("user-1", "graph-original")
        .await
        .unwrap()
        .unwrap();
    assert!(old
        .tasks
        .iter()
        .all(|task| task.status == LocalTaskStatus::Cancelled));
    assert!(old
        .tasks
        .iter()
        .all(|task| { task.replacement_task_ids.iter().any(|id| id == "corrected") }));
    let created = storage
        .get_task_graph("user-1", "replacement")
        .await
        .unwrap()
        .unwrap();
    assert_eq!(created.tasks[0].status, LocalTaskStatus::Ready);
}

#[tokio::test]
async fn replacement_stops_only_selected_tasks_and_checks_the_review_message() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
    fixture(&storage).await;
    guide(&storage, "selected-review").await;
    storage.resolve_task_followup(
        &idempotency("select-two"),
        &review("run-original", "selected-review", &[
            ("root", TaskFollowupAction::Replace),
            ("spare", TaskFollowupAction::Replace),
        ]),
        11_000,
    ).await.unwrap();

    let unrelated = graph("unrelated", "turn-original", &["unrelated"]);
    storage.create_task_graph(&idempotency("unrelated"), &unrelated, 12_000)
        .await.unwrap();
    let mut replacement = graph("replacement", "turn-original", &["new-spare"]);
    replacement.tasks[0].input["supersedes_task_ids"] = json!(["spare"]);
    replacement.tasks[0].input["followup_message_id"] = json!("stale-review");
    let error = storage.create_task_graph(&idempotency("stale"), &replacement, 13_000)
        .await.unwrap_err();
    assert!(error.to_string().contains("without a current replacement decision"), "{error}");
    replacement.tasks[0].input["followup_message_id"] = json!("selected-review");
    storage.create_task_graph(&idempotency("replace-spare"), &replacement, 14_000)
        .await.unwrap();

    let old = storage.get_task_graph("user-1", "graph-original").await.unwrap().unwrap();
    let root = old.tasks.iter().find(|task| task.task_id == "root").unwrap();
    assert_eq!(root.status, LocalTaskStatus::Running);
    assert_eq!(root.input["followup_review_state"], "held");
    assert!(root.replacement_task_ids.is_empty());
    let spare = old.tasks.iter().find(|task| task.task_id == "spare").unwrap();
    assert_eq!(spare.status, LocalTaskStatus::Cancelled);
    assert_eq!(spare.replacement_task_ids, ["new-spare"]);
}

#[tokio::test]
async fn failed_replacement_insert_rolls_back_old_task_cancellation() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
    fixture(&storage).await;
    guide(&storage, "replace-followup").await;
    storage
        .resolve_task_followup(
            &idempotency("mark-replace"),
            &review(
                "run-original",
                "replace-followup",
                &[
                    ("root", TaskFollowupAction::Replace),
                    ("child", TaskFollowupAction::Replace),
                    ("spare", TaskFollowupAction::Replace),
                ],
            ),
            11_000,
        )
        .await
        .unwrap();

    let mut invalid = graph("graph-original", "turn-original", &["corrected"]);
    invalid.tasks[0].input["supersedes_task_ids"] = json!(["root", "child", "spare"]);
    invalid.tasks[0].input["followup_message_id"] = json!("replace-followup");
    assert!(storage
        .create_task_graph(&idempotency("duplicate-replacement"), &invalid, 12_000)
        .await
        .is_err());

    let old = storage
        .get_task_graph("user-1", "graph-original")
        .await
        .unwrap()
        .unwrap();
    assert_eq!(
        old.tasks
            .iter()
            .find(|task| task.task_id == "root")
            .unwrap()
            .status,
        LocalTaskStatus::Running
    );
    assert!(old
        .tasks
        .iter()
        .all(|task| task.input["followup_review_state"] == "held"));
}

#[tokio::test]
async fn status_reply_does_not_end_a_clarification_hold_or_block_independent_creation() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
    fixture(&storage).await;
    guide(&storage, "followup").await;
    let main = claim(&storage, "unreviewed", 11_000).await.unwrap();
    let final_run = storage
        .apply_transition(
            &idempotency("false-success"),
            &transition(&main, LocalAgentRunStatus::Succeeded, "false-success"),
        )
        .await
        .unwrap();
    assert_eq!(final_run.status, LocalAgentRunStatus::Succeeded);
    let detail = storage
        .get_conversation("user-1", "conversation-1")
        .await
        .unwrap()
        .unwrap();
    start(
        &storage,
        &turn("conversation-1", detail.conversation.version, "clarify"),
        21_000,
    )
    .await
    .unwrap();
    let decisions = review(
        "run-clarify",
        "message-clarify",
        &[
            ("root", TaskFollowupAction::Clarify),
            ("child", TaskFollowupAction::Clarify),
            ("spare", TaskFollowupAction::Continue),
        ],
    );
    storage
        .resolve_task_followup(&idempotency("clarify"), &decisions, 22_000)
        .await
        .unwrap();
    let main = claim(&storage, "ask-question", 23_000).await.unwrap();
    assert_eq!(main.run.input["task_followup_review"]["pending"], false);
    assert_eq!(
        main.run.input["task_followup_review"]["tasks"][0]["review_state"],
        "held"
    );
    storage
        .apply_transition(
            &idempotency("question"),
            &transition(&main, LocalAgentRunStatus::Succeeded, "question"),
        )
        .await
        .unwrap();
    assert!(claim(&storage, "held-root", 24_000).await.is_none());
    let detail = storage
        .get_conversation("user-1", "conversation-1")
        .await
        .unwrap()
        .unwrap();
    start(
        &storage,
        &turn("conversation-1", detail.conversation.version, "confirmed"),
        25_000,
    )
    .await
    .unwrap();
    let state = storage.get_run("run-confirmed").await.unwrap().unwrap().input;
    assert!(state["task_followup_review"]["tasks"].as_array().unwrap().iter()
        .any(|task| task["task_id"] == "root" && task["review_state"] == "held" && task["needs_decision"] == true));
    let independent = graph("independent-while-held", "turn-confirmed", &["independent-task"]);
    storage.create_task_graph(&idempotency("independent-while-held"), &independent, 25_100)
        .await.unwrap();
    let confirm = review(
        "run-confirmed",
        "message-confirmed",
        &[
            ("root", TaskFollowupAction::Continue),
            ("child", TaskFollowupAction::Continue),
            ("spare", TaskFollowupAction::Continue),
        ],
    );
    storage
        .resolve_task_followup(&idempotency("confirmed"), &confirm, 26_000)
        .await
        .unwrap();
    // Finish Main Chat first, then the original task is claimable again.
    let main = claim(&storage, "confirm-main", 27_000).await.unwrap();
    let task = claim(&storage, "confirmed-root", 28_000).await.unwrap();
    let ids = [main.run.run_id.as_str(), task.run.run_id.as_str()];
    assert!(ids.contains(&"run-confirmed") && ids.contains(&"run-task"));
}
