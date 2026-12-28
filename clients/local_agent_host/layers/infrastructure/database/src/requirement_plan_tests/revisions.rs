// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

#[tokio::test]
async fn newer_draft_does_not_fence_an_already_confirmed_binding() {
    let (storage, confirmed_source) = fixture().await;
    storage
        .confirm_requirement_plan(&idempotency("confirm-bound"), &confirmation(1), 8_000)
        .await
        .unwrap();
    sqlx::query(
        "INSERT INTO local_requirement_surveys(\
        owner_user_id,survey_id,project_resource_id,source_conversation_id,source_run_id,\
        source_task_id,title,questions_json,answers_json,status,version,created_at_unix_ms,\
        updated_at_unix_ms,resolved_at_unix_ms) VALUES(\
        'user-1','survey-newer','project-1','project-chat','run-proposal',NULL,\
        'newer evidence','[]','{}','resolved',2,8500,8500,8500)",
    )
    .execute(&storage.pool)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO local_requirement_plans(\
        owner_user_id,plan_id,revision,project_resource_id,source_conversation_id,\
        source_survey_id,source_run_id,title,markdown,created_at_unix_ms,confirmed_at_unix_ms,\
        consumed_at_unix_ms,workflow_id,lifecycle_status,markdown_sha256) VALUES(\
        'user-1','requirement-plan:newer',1,'project-1','project-chat','survey-newer',\
        'run-proposal','newer draft','do not execute this draft',9000,NULL,NULL,\
        'run-proposal','draft','unused')",
    )
    .execute(&storage.pool)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO local_plan_evidence(\
        owner_user_id,survey_id,plan_id,workflow_id,created_at_unix_ms) VALUES(\
        'user-1','survey-newer','requirement-plan:newer','run-proposal',9000)",
    )
    .execute(&storage.pool)
    .await
    .unwrap();
    sqlx::query(
        "UPDATE local_requirement_workflow_heads SET \
         workflow_id='run-proposal', plan_id='requirement-plan:newer', plan_revision=1, \
         markdown_sha256='unused', source_survey_id='survey-newer', \
         source_run_id='run-proposal', state='pending_draft', version=version+1, \
         updated_at_unix_ms=9000 \
         WHERE owner_user_id='user-1' AND project_resource_id='project-1' \
           AND source_conversation_id='project-chat'",
    )
    .execute(&storage.pool)
    .await
    .unwrap();

    let graph = storage
        .create_task_graph(
            &idempotency("graph-with-newer-draft"),
            &plan_graph("turn-proposal", "bound", &confirmed_source),
            10_000,
        )
        .await
        .unwrap();
    assert_eq!(
        graph.tasks[0].input["requirement_plan"]["snapshot"]["markdown"],
        confirmed_source.markdown
    );
    let head: String = sqlx::query_scalar(
        "SELECT state FROM local_requirement_workflow_heads WHERE plan_id='requirement-plan:newer'",
    )
    .fetch_one(&storage.pool)
    .await
    .unwrap();
    assert_eq!(head, "pending_draft");

    let resumed = claim(&storage, "run-proposal", "finish-before-new-turn", 11_000).await;
    finish(
        &storage,
        resumed,
        true,
        "Dispatched",
        "finish-before-new-turn",
        12_000,
    )
    .await;
    let next = start_project_turn(&storage, "project-chat", "select-historical-plan", 13_000).await;
    assert!(next.run.input.get("requirement_plan").is_none());
    let references = next.run.input["recent_confirmed_plan_refs"]
        .as_array()
        .unwrap();
    assert_eq!(references.len(), 1);
    assert_eq!(references[0]["plan_id"], confirmed_source.plan_id);
    let created = storage
        .create_task_graph(
            &idempotency("new-turn-historical-plan"),
            &plan_graph(&next.turn.turn_id, "new-turn-historical", &confirmed_source),
            14_000,
        )
        .await
        .unwrap();
    assert_eq!(
        created.tasks[0].input["requirement_plan"]["snapshot"]["markdown"],
        confirmed_source.markdown
    );
}

#[tokio::test]
async fn multiple_surveys_from_one_planning_run_share_one_plan_stream() {
    let (storage, original) = fixture().await;
    sqlx::query(
        "INSERT INTO local_requirement_surveys(\
        owner_user_id,survey_id,project_resource_id,source_conversation_id,source_run_id,\
        source_task_id,title,questions_json,answers_json,status,version,created_at_unix_ms,\
        updated_at_unix_ms,resolved_at_unix_ms) VALUES(\
        'user-1','survey-evidence-2','project-1','project-chat','run-proposal',NULL,\
        'second evidence','[]','{}','resolved',2,3500,3500,3500)",
    )
    .execute(&storage.pool)
    .await
    .unwrap();
    let run = storage.get_run("run-proposal").await.unwrap().unwrap();
    let mut connection = storage.pool.acquire().await.unwrap();
    crate::requirement_plan_store::link_survey_evidence_for_saved_plan(
        &mut connection,
        &run,
        4_500,
    )
    .await
    .unwrap();
    drop(connection);

    let evidence_plan = storage
        .get_requirement_plan("user-1", "survey-evidence-2", None)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(evidence_plan.plan_id, original.plan_id);
    let mut q = inbox::query();
    let page = storage.list_requirement_items(&q).await.unwrap();
    assert_eq!(page.pending_count, 1);
    assert_eq!(page.items.len(), 1);
    q.survey_id = Some("survey-evidence-2".into());
    let selected = storage.list_requirement_items(&q).await.unwrap();
    assert_eq!(selected.items[0].survey_id, "survey-evidence-2");
    assert_eq!(selected.items[0].evidence_ids.len(), 2);
    assert_eq!(selected.items[0].plan_id.as_ref(), Some(&original.plan_id));
    let count: i64 = sqlx::query_scalar(
        "SELECT COUNT(DISTINCT plan_id) FROM local_requirement_plans WHERE source_run_id = 'run-proposal'",
    )
    .fetch_one(&storage.pool).await.unwrap();
    assert_eq!(count, 1);
}

#[tokio::test]
async fn explicit_save_from_sibling_survey_revises_the_canonical_plan() {
    let (storage, original) = fixture().await;
    sqlx::query(
        "INSERT INTO local_requirement_surveys(\
        owner_user_id,survey_id,project_resource_id,source_conversation_id,source_run_id,\
        source_task_id,title,questions_json,answers_json,status,version,created_at_unix_ms,\
        updated_at_unix_ms,resolved_at_unix_ms) VALUES(\
        'user-1','survey-sibling','project-1','project-chat','run-proposal',NULL,\
        'sibling evidence','[]','{}','resolved',2,4500,4500,4500)",
    )
    .execute(&storage.pool)
    .await
    .unwrap();
    let revise = start_project_turn(&storage, "project-chat", "sibling-revise", 5_000).await;
    let _claim = claim(&storage, &revise.run.run_id, "sibling-revise", 5_500).await;
    let revised = storage
        .save_requirement_plan(
            &idempotency("save-sibling-revision"),
            &SaveRequirementPlanCommand {
                owner_user_id: "user-1".into(),
                survey_id: "survey-sibling".into(),
                source_run_id: revise.run.run_id,
                expected_revision: 1,
                markdown: "## Canonical revision 2\nUse all survey evidence.".into(),
            },
            6_000,
        )
        .await
        .unwrap();
    assert_eq!(revised.plan_id, original.plan_id);
    assert_eq!(revised.revision, 2);
    assert_eq!(
        storage
            .get_requirement_plan("user-1", "survey-1", None)
            .await
            .unwrap()
            .unwrap()
            .revision,
        2
    );
}

#[tokio::test]
async fn revision_change_requires_new_confirmation_and_old_task_retries_keep_v1() {
    let (storage, original) = fixture().await;
    storage
        .confirm_requirement_plan(&idempotency("confirm-1"), &confirmation(1), 5_000)
        .await
        .unwrap();
    let dispatch_claim = claim(&storage, "run-proposal", "dispatch-v1", 6_000).await;
    let created = storage
        .create_task_graph(
            &idempotency("graph-v1"),
            &plan_graph("turn-proposal", "v1", &original),
            7_000,
        )
        .await
        .unwrap();
    finish(
        &storage,
        dispatch_claim,
        true,
        "Task arranged",
        "dispatch-v1",
        9_000,
    )
    .await;
    let task_run = storage
        .start_next_task_run_for_graph(
            "user-1",
            &created.graph_id,
            "run-task-v1",
            "task-start-v1",
            10_000,
        )
        .await
        .unwrap()
        .unwrap();
    assert_eq!(
        task_run.input["requirement_plan"]["snapshot"]["markdown"],
        original.markdown
    );
    finish(
        &storage,
        claim(&storage, &task_run.run_id, "task-fail", 11_000).await,
        false,
        "simulated review failure",
        "task-fail",
        12_000,
    )
    .await;
    let revise = start_project_turn(&storage, "project-chat", "revise", 13_000).await;
    let revise_claim = claim(&storage, &revise.run.run_id, "revise", 14_000).await;
    let save = SaveRequirementPlanCommand {
        owner_user_id: "user-1".into(),
        survey_id: "survey-1".into(),
        source_run_id: revise.run.run_id.clone(),
        expected_revision: 1,
        markdown: "## Proposal v2\nFictional reconciliation checks. Still no real bookkeeping."
            .into(),
    };
    let v2 = storage
        .save_requirement_plan(&idempotency("save-2"), &save, 15_000)
        .await
        .unwrap();
    assert_eq!(v2.revision, 2);
    let mut query = inbox::query();
    query.survey_id = Some("survey-1".into());
    let detail = storage.list_requirement_items(&query).await.unwrap();
    assert_eq!(detail.items[0].revision, Some(2));
    assert_eq!(detail.items[0].tasks.len(), 1);
    assert_eq!(detail.items[0].tasks[0].revision, 1);
    assert_eq!(detail.items[0].tasks[0].task_id, "task-v1");
    assert!(v2.confirmed_at_unix_ms.is_none());
    let mut mixed = plan_graph(&revise.turn.turn_id, "v1-in-batch", &original);
    mixed
        .tasks
        .extend(plan_graph(&revise.turn.turn_id, "v2-in-batch", &v2).tasks);
    mixed
        .tasks
        .extend(graph(&revise.turn.turn_id, "independent-in-batch").tasks);
    let error = storage
        .create_task_graph(&idempotency("before-confirmation"), &mixed, 15_500)
        .await
        .unwrap_err();
    assert!(error.to_string().contains("has not been confirmed"));
    let partial_bindings: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM local_plan_execution_bindings WHERE graph_id = $1",
    )
    .bind(&mixed.graph_id)
    .fetch_one(&storage.pool)
    .await
    .unwrap();
    assert_eq!(partial_bindings, 0);
    assert_eq!(
        storage
            .save_requirement_plan(&idempotency("save-2"), &save, 16_000)
            .await
            .unwrap(),
        v2
    );
    assert!(storage
        .confirm_requirement_plan(
            &idempotency("confirm-before-complete"),
            &confirmation(2),
            16_000
        )
        .await
        .is_err());
    assert!(storage
        .save_requirement_plan(&idempotency("stale-save"), &save, 16_000)
        .await
        .is_err());
    finish(
        &storage,
        revise_claim,
        true,
        &save.markdown,
        "revise",
        17_000,
    )
    .await;
    assert!(storage
        .confirm_requirement_plan(&idempotency("confirm-old"), &confirmation(1), 18_000)
        .await
        .is_err());
    storage
        .confirm_requirement_plan(&idempotency("confirm-2"), &confirmation(2), 19_000)
        .await
        .unwrap();
    let pinned = storage
        .create_task_graph(
            &idempotency("pinned-main-v1"),
            &plan_graph("turn-proposal", "pinned", &original),
            20_000,
        )
        .await
        .unwrap();
    assert_eq!(
        pinned.tasks[0].input["requirement_plan"]["snapshot"]["revision"],
        1
    );
    let current = storage.get_run(&revise.run.run_id).await.unwrap().unwrap();
    assert_eq!(current.status, LocalAgentRunStatus::ContinuationReady);
    assert_eq!(current.input["requirement_plan"]["revision"], 2);
    let new = storage
        .create_task_graph(
            &idempotency("graph-mixed-confirmed-revisions"),
            &mixed,
            22_000,
        )
        .await
        .unwrap();
    for (task_id, markdown) in [
        ("task-v1-in-batch", &original.markdown),
        ("task-v2-in-batch", &v2.markdown),
    ] {
        let task = new
            .tasks
            .iter()
            .find(|task| task.task_id == task_id)
            .unwrap();
        assert_eq!(
            task.input["requirement_plan"]["snapshot"]["markdown"],
            *markdown
        );
    }
    let independent = new
        .tasks
        .iter()
        .find(|task| task.task_id == "task-independent-in-batch")
        .unwrap();
    assert!(independent.input.get("requirement_plan").is_none());
    let revisions: Vec<i64> = sqlx::query_scalar(
        "SELECT revision FROM local_plan_execution_bindings WHERE graph_id = $1 ORDER BY revision",
    )
    .bind(&mixed.graph_id)
    .fetch_all(&storage.pool)
    .await
    .unwrap();
    assert_eq!(revisions, vec![1, 2]);
    assert_eq!(
        storage
            .create_task_graph(
                &idempotency("graph-mixed-confirmed-revisions"),
                &mixed,
                22_100
            )
            .await
            .unwrap(),
        new
    );
    let old = storage
        .get_task_graph("user-1", &created.graph_id)
        .await
        .unwrap()
        .unwrap();
    let retried = storage
        .retry_task(
            &idempotency("retry-v1"),
            "user-1",
            &old.tasks[0].task_id,
            old.tasks[0].version,
            Some("review again"),
            None,
            23_000,
        )
        .await
        .unwrap();
    assert_eq!(
        retried.tasks[0].input["requirement_plan"]["snapshot"]["revision"],
        1
    );
    let retry_run = storage
        .start_next_task_run_for_graph(
            "user-1",
            &created.graph_id,
            "run-retry-v1",
            "retry-start-v1",
            24_000,
        )
        .await
        .unwrap()
        .unwrap();
    assert_eq!(
        retry_run.input["requirement_plan"]["snapshot"]["markdown"],
        original.markdown
    );
    assert_eq!(
        retry_run.input["retry_instructions"],
        json!(["review again"])
    );
}
