// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

#[tokio::test]
async fn version_sixty_preserves_existing_graph_bindings_and_allows_additional_revisions() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
    let mut connection = storage.pool.acquire().await.unwrap();
    for statement in [
        "DROP INDEX local_tasks_project_graph",
        "DELETE FROM client_schema_migrations WHERE version >= 60",
        "DROP INDEX local_requirement_plans_confirmed_scope",
        "DROP TABLE local_plan_execution_bindings",
        "CREATE TABLE local_plan_execution_bindings (\
           graph_id TEXT PRIMARY KEY NOT NULL, owner_user_id TEXT NOT NULL,\
           source_run_id TEXT NOT NULL, plan_id TEXT NOT NULL, revision INTEGER NOT NULL,\
           confirmed_at_unix_ms INTEGER NOT NULL, markdown_sha256 TEXT NOT NULL,\
           created_at_unix_ms INTEGER NOT NULL)",
        "INSERT INTO local_plan_execution_bindings VALUES('graph','owner','run','plan',1,100,'old-hash',200)",
    ] {
        sqlx::query(statement).execute(&mut *connection).await.unwrap();
    }
    drop(connection);

    storage.migrate().await.unwrap();

    sqlx::query("INSERT INTO local_plan_execution_bindings VALUES('graph','owner','run','plan',2,300,'new-hash',400)")
        .execute(&storage.pool).await.unwrap();
    let bindings: Vec<(String, String, i64, i64, String, i64)> = sqlx::query_as(
        "SELECT owner_user_id, source_run_id, revision, confirmed_at_unix_ms, markdown_sha256, created_at_unix_ms \
         FROM local_plan_execution_bindings WHERE graph_id = 'graph' ORDER BY revision",
    ).fetch_all(&storage.pool).await.unwrap();
    assert_eq!(
        bindings,
        vec![
            ("owner".into(), "run".into(), 1, 100, "old-hash".into(), 200),
            ("owner".into(), "run".into(), 2, 300, "new-hash".into(), 400),
        ]
    );
}

#[tokio::test]
async fn version_fifty_four_backfills_one_cas_workflow_head_per_scope() {
    let storage = SqliteClientStorage::connect_memory().await.unwrap();
    let mut connection = storage.pool.acquire().await.unwrap();
    sqlx::query("PRAGMA foreign_keys = OFF")
        .execute(&mut *connection)
        .await
        .unwrap();
    sqlx::query(
        "INSERT INTO local_requirement_surveys(\
         owner_user_id,survey_id,project_resource_id,source_conversation_id,source_run_id,\
         source_task_id,title,questions_json,answers_json,status,version,created_at_unix_ms,\
         updated_at_unix_ms,resolved_at_unix_ms) VALUES(\
         'user-1','survey-v54','project-1','conversation-1','run-1','task-1',\
         'Plan','[]','{}','resolved',1,100,100,100)",
    )
    .execute(&mut *connection)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO local_requirement_plans(\
         owner_user_id,plan_id,revision,project_resource_id,source_conversation_id,\
         source_survey_id,source_run_id,title,markdown,created_at_unix_ms,\
         confirmed_at_unix_ms,consumed_at_unix_ms,workflow_id,lifecycle_status,markdown_sha256)\
         VALUES('user-1','plan-v54',1,'project-1','conversation-1','survey-v54','run-1',\
         'Plan','verified markdown',200,300,NULL,'workflow-v54','confirmed',NULL)",
    )
    .execute(&mut *connection)
    .await
    .unwrap();
    rewind_v54(&mut connection).await;
    drop(connection);

    storage.migrate().await.unwrap();

    let row = sqlx::query(
        "SELECT workflow_id, plan_id, plan_revision, markdown_sha256, source_task_id,\
                state, version FROM local_requirement_workflow_heads",
    )
    .fetch_one(&storage.pool)
    .await
    .unwrap();
    assert_eq!(row.get::<String, _>("workflow_id"), "workflow-v54");
    assert_eq!(row.get::<String, _>("plan_id"), "plan-v54");
    assert_eq!(row.get::<i64, _>("plan_revision"), 1);
    assert_eq!(row.get::<String, _>("source_task_id"), "task-1");
    assert_eq!(row.get::<String, _>("state"), "confirmed_ready");
    assert_eq!(row.get::<i64, _>("version"), 1);
    assert_eq!(row.get::<String, _>("markdown_sha256").len(), 64);
    let removed_at: Option<i64> = sqlx::query_scalar(
        "SELECT removed_at_unix_ms FROM local_requirement_surveys WHERE survey_id = 'survey-v54'",
    )
    .fetch_one(&storage.pool)
    .await
    .unwrap();
    assert_eq!(removed_at, None);
}

#[tokio::test]
async fn version_fifty_three_collapses_plan_revisions_before_attaching_survey_evidence() {
    let mut connection = SqliteConnection::connect_with(
        &SqliteConnectOptions::from_str("sqlite::memory:")
            .unwrap()
            .foreign_keys(true),
    )
    .await
    .unwrap();
    sqlx::query(
        "CREATE TABLE local_requirement_surveys(\
           owner_user_id TEXT NOT NULL, survey_id TEXT NOT NULL, source_run_id TEXT NOT NULL,\
           PRIMARY KEY(owner_user_id, survey_id))",
    )
    .execute(&mut connection)
    .await
    .unwrap();
    sqlx::query(
        "CREATE TABLE local_requirement_plans(\
           owner_user_id TEXT NOT NULL, plan_id TEXT NOT NULL, revision INTEGER NOT NULL,\
           source_survey_id TEXT NOT NULL, created_at_unix_ms INTEGER NOT NULL,\
           confirmed_at_unix_ms INTEGER, PRIMARY KEY(owner_user_id, plan_id, revision))",
    )
    .execute(&mut connection)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO local_requirement_surveys VALUES\
           ('user-1', 'survey-a', 'planning-run'),\
           ('user-1', 'survey-b', 'planning-run')",
    )
    .execute(&mut connection)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO local_requirement_plans VALUES\
           ('user-1', 'plan-a', 1, 'survey-a', 100, NULL),\
           ('user-1', 'plan-a', 2, 'survey-a', 200, 300),\
           ('user-1', 'plan-b', 1, 'survey-b', 400, NULL)",
    )
    .execute(&mut connection)
    .await
    .unwrap();

    for statement in schema::SCHEMA_V53 {
        sqlx::query(sqlx::AssertSqlSafe(*statement))
            .execute(&mut connection)
            .await
            .unwrap();
    }

    let evidence = sqlx::query(
        "SELECT survey_id, plan_id, workflow_id, created_at_unix_ms \
         FROM local_plan_evidence ORDER BY survey_id",
    )
    .fetch_all(&mut connection)
    .await
    .unwrap();
    assert_eq!(evidence.len(), 2);
    for row in &evidence {
        assert_eq!(row.get::<String, _>("plan_id"), "plan-a");
        assert_eq!(row.get::<String, _>("workflow_id"), "plan-a");
    }
    assert_eq!(evidence[0].get::<i64, _>("created_at_unix_ms"), 100);
    assert_eq!(evidence[1].get::<i64, _>("created_at_unix_ms"), 400);
    let plans = sqlx::query(
        "SELECT plan_id, revision, workflow_id, lifecycle_status \
         FROM local_requirement_plans ORDER BY plan_id, revision",
    )
    .fetch_all(&mut connection)
    .await
    .unwrap();
    assert_eq!(plans[0].get::<String, _>("lifecycle_status"), "draft");
    assert_eq!(plans[1].get::<String, _>("lifecycle_status"), "confirmed");
    assert_eq!(plans[2].get::<String, _>("workflow_id"), "plan-a");
    assert_eq!(plans[2].get::<String, _>("lifecycle_status"), "superseded");
}

#[tokio::test]
async fn version_fifty_two_recovers_orphaned_task_route_calls() {
    let mut connection = SqliteConnection::connect_with(
        &SqliteConnectOptions::from_str("sqlite::memory:")
            .unwrap()
            .foreign_keys(true),
    )
    .await
    .unwrap();
    sqlx::query(
        "CREATE TABLE local_agent_tool_invocations(\
           tool_name TEXT NOT NULL, execution_route TEXT NOT NULL)",
    )
    .execute(&mut connection)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO local_agent_tool_invocations VALUES\
           ('decide_task_route', 'platform'), ('read_file', 'platform')",
    )
    .execute(&mut connection)
    .await
    .unwrap();

    for statement in schema::SCHEMA_V52 {
        sqlx::query(sqlx::AssertSqlSafe(*statement))
            .execute(&mut connection)
            .await
            .unwrap();
    }

    let routes = sqlx::query(
        "SELECT tool_name, execution_route FROM local_agent_tool_invocations ORDER BY tool_name",
    )
    .fetch_all(&mut connection)
    .await
    .unwrap()
    .into_iter()
    .map(|row| {
        (
            row.get::<String, _>("tool_name"),
            row.get::<String, _>("execution_route"),
        )
    })
    .collect::<Vec<_>>();
    assert_eq!(
        routes,
        vec![
            ("decide_task_route".to_string(), "shared".to_string()),
            ("read_file".to_string(), "platform".to_string()),
        ]
    );
}

#[tokio::test]
async fn version_fifty_one_marks_plans_already_frozen_into_tasks_as_consumed() {
    let mut connection = SqliteConnection::connect_with(
        &SqliteConnectOptions::from_str("sqlite::memory:")
            .unwrap()
            .foreign_keys(true),
    )
    .await
    .unwrap();
    sqlx::query(
        "CREATE TABLE local_requirement_plans(\
           owner_user_id TEXT NOT NULL, plan_id TEXT NOT NULL, revision INTEGER NOT NULL)",
    )
    .execute(&mut connection)
    .await
    .unwrap();
    sqlx::query(
        "CREATE TABLE local_tasks(input_json TEXT NOT NULL, created_at_unix_ms INTEGER NOT NULL)",
    )
    .execute(&mut connection)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO local_requirement_plans VALUES\
           ('user-1', 'consumed-plan', 1), ('user-1', 'unused-plan', 1)",
    )
    .execute(&mut connection)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO local_tasks VALUES(\
           '{\"requirement_plan\":{\"snapshot\":{\"plan_id\":\"consumed-plan\",\"revision\":1}}}',\
           1234)",
    )
    .execute(&mut connection)
    .await
    .unwrap();

    for statement in schema::SCHEMA_V51 {
        sqlx::query(sqlx::AssertSqlSafe(*statement))
            .execute(&mut connection)
            .await
            .unwrap();
    }

    let rows = sqlx::query(
        "SELECT plan_id, consumed_at_unix_ms FROM local_requirement_plans ORDER BY plan_id",
    )
    .fetch_all(&mut connection)
    .await
    .unwrap();
    assert_eq!(rows[0].get::<String, _>("plan_id"), "consumed-plan");
    assert_eq!(
        rows[0].get::<Option<i64>, _>("consumed_at_unix_ms"),
        Some(1234)
    );
    assert_eq!(rows[1].get::<String, _>("plan_id"), "unused-plan");
    assert_eq!(rows[1].get::<Option<i64>, _>("consumed_at_unix_ms"), None);
}

#[tokio::test]
async fn version_fifty_allows_team_conversations_to_share_contact_identity() {
    let mut connection = SqliteConnection::connect_with(
        &SqliteConnectOptions::from_str("sqlite::memory:")
            .unwrap()
            .foreign_keys(true),
    )
    .await
    .unwrap();
    sqlx::query(
        "CREATE TABLE local_conversations(\
           conversation_id TEXT PRIMARY KEY NOT NULL, owner_user_id TEXT NOT NULL,\
           resource_kind TEXT, resource_id TEXT)",
    )
    .execute(&mut connection)
    .await
    .unwrap();
    sqlx::query(
        "CREATE UNIQUE INDEX local_conversations_owner_resource ON local_conversations(\
           owner_user_id, resource_kind, resource_id)\
         WHERE resource_kind IS NOT NULL AND resource_id IS NOT NULL",
    )
    .execute(&mut connection)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO local_conversations VALUES(\
           'agent-direct-v2-room-1', 'user-1', 'contact', 'agent-1')",
    )
    .execute(&mut connection)
    .await
    .unwrap();

    for statement in schema::SCHEMA_V50 {
        sqlx::query(sqlx::AssertSqlSafe(*statement))
            .execute(&mut connection)
            .await
            .unwrap();
    }

    sqlx::query(
        "INSERT INTO local_conversations VALUES(\
           'agent-team-v2-team-1-agent-1', 'user-1', 'contact', 'agent-1')",
    )
    .execute(&mut connection)
    .await
    .expect("contact identity can be shared across conversations");
    sqlx::query(
        "INSERT INTO local_conversations VALUES(\
           'project-conversation-1', 'user-1', 'project', 'project-1')",
    )
    .execute(&mut connection)
    .await
    .unwrap();
    assert!(sqlx::query(
        "INSERT INTO local_conversations VALUES(\
               'project-conversation-2', 'user-1', 'project', 'project-1')",
    )
    .execute(&mut connection)
    .await
    .is_err());
}

#[tokio::test]
async fn version_forty_eight_discards_runtime_settings_before_referenced_snapshots() {
    let mut connection = SqliteConnection::connect_with(
        &SqliteConnectOptions::from_str("sqlite::memory:")
            .unwrap()
            .foreign_keys(true),
    )
    .await
    .unwrap();
    sqlx::query(
        "CREATE TABLE local_model_config_snapshots(\
           owner_user_id TEXT NOT NULL, model_config_ref TEXT NOT NULL,\
           model_config_revision TEXT NOT NULL, responses_compaction_threshold INTEGER,\
           PRIMARY KEY(owner_user_id, model_config_ref, model_config_revision))",
    )
    .execute(&mut connection)
    .await
    .unwrap();
    sqlx::query(
        "CREATE TABLE local_conversation_runtime_settings(\
           owner_user_id TEXT NOT NULL, conversation_id TEXT NOT NULL,\
           selected_model_config_ref TEXT NOT NULL, selected_model_config_revision TEXT NOT NULL,\
           PRIMARY KEY(owner_user_id, conversation_id),\
           FOREIGN KEY(owner_user_id, selected_model_config_ref, selected_model_config_revision)\
             REFERENCES local_model_config_snapshots(\
               owner_user_id, model_config_ref, model_config_revision))",
    )
    .execute(&mut connection)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO local_model_config_snapshots VALUES('user-1', 'model-1', 'revision-1', NULL)",
    )
    .execute(&mut connection)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO local_conversation_runtime_settings VALUES(\
           'user-1', 'conversation-1', 'model-1', 'revision-1')",
    )
    .execute(&mut connection)
    .await
    .unwrap();

    for statement in schema::SCHEMA_V48 {
        sqlx::query(sqlx::AssertSqlSafe(*statement))
            .execute(&mut connection)
            .await
            .unwrap();
    }

    for table in [
        "local_conversation_runtime_settings",
        "local_model_config_snapshots",
    ] {
        let count: i64 =
            sqlx::query_scalar(sqlx::AssertSqlSafe(format!("SELECT COUNT(*) FROM {table}")))
                .fetch_one(&mut connection)
                .await
                .unwrap();
        assert_eq!(count, 0);
    }
}
