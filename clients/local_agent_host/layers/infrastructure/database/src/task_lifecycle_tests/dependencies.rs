// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

#[tokio::test]
async fn terminal_runs_unlock_or_block_the_remaining_dag() {
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    storage
        .create_task_graph(&command("create-graph"), &graph(), 1_000)
        .await
        .expect("create graph");

    finish_next(&storage, "run-a", LocalAgentRunStatus::Succeeded, 2_000).await;
    let after_success = storage
        .get_task_graph("user-1", "graph-lifecycle")
        .await
        .expect("get graph")
        .expect("graph");
    assert_eq!(after_success.status, LocalTaskGraphStatus::Running);
    assert_eq!(after_success.tasks[0].status, LocalTaskStatus::Succeeded);
    assert_eq!(after_success.tasks[1].status, LocalTaskStatus::Ready);
    assert_eq!(after_success.tasks[2].status, LocalTaskStatus::Pending);

    finish_next(&storage, "run-b", LocalAgentRunStatus::Failed, 3_000).await;
    let after_failure = storage
        .get_task_graph("user-1", "graph-lifecycle")
        .await
        .expect("get graph")
        .expect("graph");
    assert_eq!(after_failure.status, LocalTaskGraphStatus::Failed);
    assert_eq!(after_failure.tasks[1].status, LocalTaskStatus::Failed);
    assert_eq!(after_failure.tasks[2].status, LocalTaskStatus::Blocked);
    assert_eq!(after_failure.tasks[3].status, LocalTaskStatus::Blocked);
    assert!(storage
        .start_next_task_run("user-1", "run-none", "event-none", 4_000)
        .await
        .expect("start next")
        .is_none());
}

#[tokio::test]
async fn generic_run_cancellation_reconciles_its_task_graph() {
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    storage
        .create_task_graph(&command("create-cancel-graph"), &graph(), 1_000)
        .await
        .expect("create graph");
    let run = storage
        .start_next_task_run("user-1", "run-cancel", "event-start-cancel", 2_000)
        .await
        .expect("start task")
        .expect("ready task");
    storage
        .cancel_run(
            &command("cancel-run"),
            &run.run_id,
            Some(run.version),
            "user cancelled Run",
            "event-cancel-run",
            3_000,
        )
        .await
        .expect("cancel Run");

    let graph = storage
        .get_task_graph("user-1", "graph-lifecycle")
        .await
        .expect("get graph")
        .expect("graph");
    assert_eq!(graph.status, LocalTaskGraphStatus::Cancelled);
    assert_eq!(graph.tasks[0].status, LocalTaskStatus::Cancelled);
    assert!(graph.tasks[1..]
        .iter()
        .all(|task| task.status == LocalTaskStatus::Blocked));
}

#[tokio::test]
async fn dependent_task_receives_only_user_visible_prerequisite_results() {
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    let mut context_graph = graph();
    context_graph.tasks[0].input["acceptance_report_version"] = json!(1);
    context_graph.tasks[0].input["acceptance_criteria"] = json!(["Model defined"]);
    context_graph.tasks[0].input["final_response_max_chars"] = json!(100);
    context_graph.tasks[0].input["graph_goal"] = json!("Ship identity support");
    context_graph.tasks[0].input["decomposition_rationale"] =
        json!("Separate the data model from integration");
    context_graph.tasks[0].input["requirements"] =
        json!([{"requirement_id":"R1","source_quote":"support identity"}]);
    context_graph.tasks[0].input["requirement_refs"] = json!(["R1"]);
    context_graph.tasks[1].input["graph_goal"] = json!("Ship identity support");
    context_graph.tasks[1].input["decomposition_rationale"] =
        json!("Separate the data model from integration");
    context_graph.tasks[1].input["requirements"] = json!([
        {"requirement_id":"R1","source_quote":"support identity"},
        {"requirement_id":"R2","source_quote":"wire the UI"}
    ]);
    context_graph.tasks[1].input["requirement_refs"] = json!(["R2"]);
    context_graph.tasks[1].input["owned_paths"] =
        json!(["apps/web/src/features/identity", "apps/web/tests/identity"]);
    storage
        .create_task_graph(&command("create-context-graph"), &context_graph, 1_000)
        .await
        .expect("create graph");
    finish_next_with_outcome(
        &storage,
        "run-prerequisite",
        LocalAgentRunStatus::Succeeded,
        json!({
            "content": "Implemented the data model.",
            "report": {"content": "Tests: 12 passed"},
            "task_acceptance":{"status":"succeeded","final_response":"Implemented the data model.","final_response_chars":999,"acceptance_checks":[{"criterion_index":0,"status":"passed","evidence":"Checked result"}]},
            "reasoning": "hidden chain of thought must never be forwarded"
        }),
        Some("succeeded"),
        2_000,
    )
    .await;

    let dependent = storage
        .start_next_task_run("user-1", "run-dependent", "event-start-dependent", 3_000)
        .await
        .expect("start dependent")
        .expect("dependent run");
    let prompt = dependent.input["prompt"].as_str().expect("Task prompt");
    assert!(prompt.contains("Task Acceptance Facts"));
    assert_eq!(
        dependent.input["resolved_prerequisites"][0]["acceptance_summary"]["final_response_chars"],
        27
    );
    assert_eq!(
        dependent.input["resolved_prerequisites"][0]["acceptance_summary"]
            ["final_response_max_chars"],
        100
    );

    assert!(prompt.contains("[Prerequisite Task Results]"));
    assert!(prompt.contains("do not repeat a broad audit"));
    assert!(prompt.contains("batch independent read-only checks"));
    assert!(prompt.contains("Implemented the data model."));
    assert!(prompt.contains("Tests: 12 passed"));
    assert!(prompt.contains("[Current Task]"));
    assert!(prompt.contains("[Task Write Boundary]"));
    assert!(prompt.contains("`apps/web/src/features/identity`"));
    assert!(prompt.contains("`apps/web/tests/identity`"));
    assert!(!prompt.contains("hidden chain of thought"));
    assert_eq!(
        dependent.input["resolved_prerequisites"][0]["run_id"],
        "run-prerequisite"
    );
    let graph_context = &dependent.input["task_graph_context"];
    assert_eq!(graph_context["graph_goal"], "Ship identity support");
    assert_eq!(
        graph_context["decomposition_rationale"],
        "Separate the data model from integration"
    );
    assert_eq!(
        graph_context["requirements"].as_array().map(Vec::len),
        Some(2)
    );
    assert_eq!(graph_context["tasks"][0]["status"], "succeeded");
    assert_eq!(graph_context["tasks"][1]["current_task"], true);
    assert_eq!(graph_context["tasks"][1]["requirement_refs"], json!(["R2"]));
}

#[tokio::test]
async fn existing_task_ids_preserve_cross_graph_dependency_execution_and_context() {
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    let task = |task_id: &str, prerequisites: Value| LocalTaskSpec {
        task_id: task_id.to_string(),
        title: task_id.to_string(),
        profile_key: "task_execution".to_string(),
        model_config_ref: "model-1".to_string(),
        model_config_revision: "revision-1".to_string(),
        capability_policy_revision: "policy-1".to_string(),
        input: json!({
            "objective": format!("Complete {task_id}"),
            "prompt": format!("Task Objective:\nComplete {task_id}"),
            "prerequisite_task_ids": prerequisites,
        }),
        max_iterations: 4,
    };
    storage
        .create_task_graph(
            &command("create-existing-prerequisite"),
            &CreateTaskGraphCommand {
                graph_id: "graph-existing-prerequisite".to_string(),
                owner_user_id: "user-1".to_string(),
                source_entity_type: "conversation".to_string(),
                source_entity_id: "conversation-1".to_string(),
                tasks: vec![task("existing-prerequisite", json!([]))],
                dependencies: Vec::new(),
            },
            1_000,
        )
        .await
        .expect("create prerequisite graph");
    let dependent = storage
        .create_task_graph(
            &command("create-cross-graph-dependent"),
            &CreateTaskGraphCommand {
                graph_id: "graph-cross-dependent".to_string(),
                owner_user_id: "user-1".to_string(),
                source_entity_type: "conversation".to_string(),
                source_entity_id: "conversation-2".to_string(),
                tasks: vec![task("cross-dependent", json!(["existing-prerequisite"]))],
                dependencies: Vec::new(),
            },
            1_100,
        )
        .await
        .expect("create dependent graph");
    assert_eq!(dependent.tasks[0].status, LocalTaskStatus::Pending);

    finish_next_with_outcome(
        &storage,
        "run-existing-prerequisite",
        LocalAgentRunStatus::Succeeded,
        json!({"content": "Existing prerequisite result"}),
        None,
        2_000,
    )
    .await;

    let dependent = storage
        .start_next_task_run(
            "user-1",
            "run-cross-dependent",
            "event-start-cross-dependent",
            3_000,
        )
        .await
        .expect("start cross-graph dependent")
        .expect("dependent is ready");
    assert_eq!(dependent.owner_entity_id, "cross-dependent");
    assert!(dependent.input["prompt"]
        .as_str()
        .is_some_and(|prompt| prompt.contains("Existing prerequisite result")));
    assert_eq!(
        dependent.input["resolved_prerequisites"][0]["task_id"],
        "existing-prerequisite"
    );
}

#[tokio::test]
async fn root_task_receives_graph_context_without_rewriting_its_prompt() {
    let storage = PostgresClientStorage::connect_isolated()
        .await
        .expect("storage");
    storage
        .create_task_graph(&command("create-root-graph"), &graph(), 1_000)
        .await
        .expect("create graph");

    let root = storage
        .start_next_task_run("user-1", "run-root", "event-start-root", 2_000)
        .await
        .expect("start root")
        .expect("root run");

    assert_eq!(root.input["prompt"], "Task Objective:\nComplete task-a");
    assert!(root.input.get("resolved_prerequisites").is_none());
    let context = &root.input["task_graph_context"];
    assert_eq!(context["graph_id"], "graph-lifecycle");
    assert_eq!(context["tasks"].as_array().map(Vec::len), Some(4));
    assert_eq!(context["tasks"][0]["current_task"], true);
    assert_eq!(context["tasks"][0]["status"], "ready");
    assert_eq!(context["tasks"][1]["current_task"], false);
    assert_eq!(context["tasks"][1]["status"], "pending");
    assert_eq!(
        context["tasks"][1]["prerequisite_task_ids"],
        json!(["task-a"])
    );
}

#[tokio::test]
async fn completed_external_dependencies_are_ready_on_creation_and_old_pending_is_owner_scoped() {
    let storage = PostgresClientStorage::connect_isolated().await.unwrap();
    for owner in ["user-1", "user-2"] {
        let mut source = graph();
        source.graph_id = format!("source-{owner}");
        source.owner_user_id = owner.into();
        source.tasks.truncate(1);
        source.tasks[0].task_id = format!("source-task-{owner}");
        source.dependencies.clear();
        storage
            .create_task_graph(&command(&format!("create-source-{owner}")), &source, 1000)
            .await
            .unwrap();
        // Isolated fixture terminal state; never used on the real database.
        sqlx::query("UPDATE local_tasks SET status='succeeded' WHERE task_id=$1")
            .bind(&source.tasks[0].task_id)
            .execute(&storage.pool)
            .await
            .unwrap();
        let mut dependent = source.clone();
        dependent.graph_id = format!("dependent-{owner}");
        dependent.tasks[0].task_id = format!("dependent-task-{owner}");
        dependent.tasks[0].input["prerequisite_task_ids"] = json!([source.tasks[0].task_id]);
        let created = storage
            .create_task_graph(
                &command(&format!("create-dependent-{owner}")),
                &dependent,
                2000,
            )
            .await
            .unwrap();
        assert_eq!(created.tasks[0].status, LocalTaskStatus::Ready);
        sqlx::query("UPDATE local_tasks SET status='pending' WHERE task_id=$1")
            .bind(&dependent.tasks[0].task_id)
            .execute(&storage.pool)
            .await
            .unwrap();
    }
    let started = storage
        .start_next_task_run("user-1", "recovered-run", "recovered-event", 3000)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(started.owner_entity_id, "dependent-task-user-1");
    let other = storage
        .get_task_graph("user-2", "dependent-user-2")
        .await
        .unwrap()
        .unwrap();
    assert_eq!(other.tasks[0].status, LocalTaskStatus::Pending);
}

#[test]
fn prerequisite_acceptance_facts_recount_delivery_not_worker_estimates() {
    let input = json!({"acceptance_report_version":1,"acceptance_criteria":["Review"],"final_response_max_chars":4});
    let outcome = json!({"content":"中文\n!","task_acceptance":{"status":"succeeded","final_response":"中文\n!","final_response_chars":999,"acceptance_checks":[{"criterion_index":0,"status":"passed","evidence":"Estimated 999 characters"}]}});
    let summary = prerequisite_acceptance_summary(&input, &outcome).unwrap();
    assert_eq!(summary["final_response_chars"], 4);
    assert_eq!(summary["explicit_length_limit_passed"], true);
    assert_eq!(summary["result_summary_is_complete_final_response"], true);
    assert_eq!(
        summary["content_verification"],
        "worker_reported_not_independently_certified"
    );
    assert!(prerequisite_acceptance_summary(&json!({}), &outcome).is_none());
    let mut rewritten = outcome.clone();
    rewritten["content"] = json!("Different text");
    assert_eq!(
        prerequisite_acceptance_summary(&input, &rewritten).unwrap()
            ["explicit_length_limit_passed"],
        false
    );
}
