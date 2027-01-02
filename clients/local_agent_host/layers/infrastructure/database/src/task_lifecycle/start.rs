pub(super) struct ReportedTaskOutcome {
    pub result_status: String,
    pub reason: String,
    pub blocker: Option<serde_json::Value>,
    pub final_response: Option<String>,
    pub report: Value,
}

pub(super) async fn start_next_task_run(
    connection: &mut PgConnection,
    owner_user_id: &str,
    graph_id: Option<&str>,
    run_id: &str,
    event_id: &str,
    now_unix_ms: i64,
    isolated_project_terminals: bool,
) -> Result<Option<LocalAgentRunRecord>, ClientStorageError> {
    // Recover pending Tasks whose external prerequisites had already completed
    // before creation (including records left by older Hosts).
    let owner_graph: Option<String> = sqlx::query_scalar(
        "SELECT graph_id FROM local_task_graphs WHERE owner_user_id = $1 LIMIT 1",
    )
    .bind(owner_user_id)
    .fetch_optional(&mut *connection)
    .await
    .db()?;
    if let Some(owner_graph) = owner_graph {
        propagate_blocked(connection, &owner_graph, now_unix_ms).await?;
        unlock_satisfied(connection, &owner_graph, now_unix_ms).await?;
    }
    let sql = format!(
        "SELECT t.task_id, t.graph_id, g.owner_user_id, t.profile_key, \
         t.model_config_ref, t.model_config_revision, t.capability_policy_revision, \
         t.input_json, t.max_iterations, t.version, \
         {TASK_WRITE_SCOPE_FROM} \
         WHERE g.owner_user_id = $1 AND ($3 IS NULL OR t.graph_id = $3) \
         {READY_TO_START} \
         ORDER BY t.created_at_unix_ms, t.task_id"
    );
    let candidates = sqlx::query(sqlx::AssertSqlSafe(sql))
        .bind(owner_user_id)
        .bind(now_unix_ms)
        .bind(graph_id)
        .fetch_all(&mut *connection)
        .await
        .db()?;
    let active_write_scopes =
        active_write_scopes(connection, owner_user_id, isolated_project_terminals).await?;
    let mut candidate = None;
    for row in candidates {
        let task_id: String = row.try_get("task_id").db()?;
        let input_json: String = row.try_get("input_json").db()?;
        let input: Value = serde_json::from_str(&input_json)?;
        let write_scope =
            scheduled_task_write_scope(&row, &task_id, &input, isolated_project_terminals)?;
        let scope_key: String = row.try_get("write_scope_key").db()?;
        let blocked = write_scope.as_ref().is_some_and(|scope| {
            find_write_lock_blocker(&active_write_scopes, &scope_key, scope).is_some()
        });
        if !blocked {
            candidate = Some(row);
            break;
        }
    }
    let Some(candidate) = candidate else {
        return Ok(None);
    };
    let task_id: String = candidate.try_get("task_id").db()?;
    let graph_id: String = candidate.try_get("graph_id").db()?;
    let task_version: i64 = candidate.try_get("version").db()?;
    let input_json: String = candidate.try_get("input_json").db()?;
    let input_json =
        task_input_with_prerequisites(connection, &graph_id, &task_id, &input_json).await?;
    let input_json = super::delivery_changes::bind_run(connection, &task_id, run_id, input_json).await?;
    sqlx::query(
        "INSERT INTO local_agent_runs(\
         run_id, owner_user_id, owner_entity_type, owner_entity_id, profile_key, \
         model_config_ref, model_config_revision, capability_policy_revision, input_json, \
         status, iteration, model_attempt, max_iterations, version, claim_token, \
         claim_until_unix_ms, next_attempt_at_unix_ms, pending_tool_batch_json, \
         terminal_outcome_json, checkpoint_json, continuation_input_json, \
         created_at_unix_ms, updated_at_unix_ms) \
         VALUES($1, $2, 'task', $3, $4, $5, $6, $7, $8, 'queued', 0, 1, $9, 1, NULL, NULL, NULL, \
         NULL, NULL, 'null', NULL, $10, $11)",
    )
    .bind(run_id)
    .bind(candidate.try_get::<String, _>("owner_user_id").db()?)
    .bind(&task_id)
    .bind(candidate.try_get::<String, _>("profile_key").db()?)
    .bind(candidate.try_get::<String, _>("model_config_ref").db()?)
    .bind(
        candidate
            .try_get::<String, _>("model_config_revision")
            .db()?,
    )
    .bind(
        candidate
            .try_get::<String, _>("capability_policy_revision")
            .db()?,
    )
    .bind(input_json)
    .bind(candidate.try_get::<i64, _>("max_iterations").db()?)
    .bind(now_unix_ms)
    .bind(now_unix_ms)
    .execute(&mut *connection)
    .await
    .db()?;
    super::task_guidance::bind_queued(connection, &task_id, run_id).await?;
    let updated = sqlx::query(
        "UPDATE local_tasks SET active_run_id = $1, \
         version = version + 1, updated_at_unix_ms = $2 \
         WHERE task_id = $3 AND graph_id = $4 AND status = 'ready' \
         AND active_run_id IS NULL AND version = $5",
    )
    .bind(run_id)
    .bind(now_unix_ms)
    .bind(&task_id)
    .bind(&graph_id)
    .bind(task_version)
    .execute(&mut *connection)
    .await
    .db()?;
    if updated.rows_affected() != 1 {
        return Err(ClientStorageError::Conflict(format!(
            "task changed while starting: {task_id}"
        )));
    }
    PostgresClientStorage::insert_event(
        connection,
        event_id,
        run_id,
        "task_run_created",
        &serde_json::json!({"graph_id": graph_id, "task_id": task_id}),
        now_unix_ms,
    )
    .await
    .db()?;
    PostgresClientStorage::fetch_run_on(connection, run_id).await
}
