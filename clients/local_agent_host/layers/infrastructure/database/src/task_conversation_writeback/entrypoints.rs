pub(super) async fn write_back_task_run_started(
    connection: &mut PgConnection,
    run: &LocalAgentRunRecord,
    now_unix_ms: i64,
) -> Result<bool, ClientStorageError> {
    if run.owner_entity_type != "task" || run.status.is_terminal() {
        return Ok(false);
    }
    let Some(source) = callback_source(connection, &run.owner_entity_id).await? else {
        return Ok(false);
    };
    if !should_write_task_callback(connection, &source, "task.run.started").await? {
        return Ok(false);
    }
    write_callback(
        connection,
        &source,
        Some(run),
        "task.run.started",
        "running",
        None,
        now_unix_ms,
    )
    .await
}

pub(super) async fn write_back_terminal_task_run(
    connection: &mut PgConnection,
    run: &LocalAgentRunRecord,
    now_unix_ms: i64,
) -> Result<bool, ClientStorageError> {
    if run.owner_entity_type != "task"
        || (!run.status.is_terminal() && run.status != LocalAgentRunStatus::NeedsReview)
    {
        return Ok(false);
    }
    let Some(source) = callback_source(connection, &run.owner_entity_id).await? else {
        return Ok(false);
    };
    if source.terminal_run_id.as_deref() != Some(run.run_id.as_str()) {
        return Ok(false);
    }
    let changed = write_terminal_callback(connection, &source, Some(run), now_unix_ms).await?;
    // A single Run normally changes only its own callback. While siblings
    // are active avoid loading their inputs, checkpoints and prior deliveries.
    if graph_is_active(connection, &source.graph_id).await? {
        // A different graph may have blocked an external prerequisite.
        let blocked_changed =
            write_missing_blocked_callbacks(connection, &source, now_unix_ms).await?;
        return Ok(changed || blocked_changed);
    }
    let Some(graph) = fetch_graph(connection, &source.graph_id).await? else {
        return Ok(changed);
    };
    // Reconcile at the terminal boundary as well, covering legacy missing
    // callbacks and Tasks blocked without ever owning a Run.
    let graph_changed = reconcile_graph_writeback(connection, &graph, now_unix_ms).await?;
    let recovery_changed = schedule_graph_recovery(connection, &graph, now_unix_ms).await?;
    Ok(changed || graph_changed || recovery_changed)
}

pub(super) async fn recover_failed_graphs_for_finished_turn(
    connection: &mut PgConnection,
    turn_id: &str,
    now_unix_ms: i64,
) -> Result<(), ClientStorageError> {
    let graph_ids: Vec<String> = sqlx::query_scalar(
        "WITH related_graphs AS (\
           SELECT graph_id FROM local_task_graphs \
           WHERE source_entity_type = 'conversation_turn' AND source_entity_id = $1 \
           UNION \
           SELECT task.graph_id FROM local_agent_tool_invocations invocation \
           JOIN local_tasks task ON task.task_id = payload_field(invocation.arguments_json, '$.task_id') \
           WHERE invocation.run_id = (SELECT run_id FROM local_conversation_turns WHERE turn_id = $2) \
             AND invocation.tool_name = 'retry_task' \
             AND payload_field(task.input_json, '$.retry_coordinator_run_id') = invocation.run_id\
         ) \
         SELECT graph.graph_id FROM related_graphs related \
         JOIN local_task_graphs graph ON graph.graph_id = related.graph_id \
         WHERE EXISTS (SELECT 1::bigint FROM local_tasks task WHERE task.graph_id = graph.graph_id \
             AND task.status IN ('failed','blocked')) \
         ORDER BY graph.created_at_unix_ms, graph.graph_id",
    )
    .bind(turn_id)
    .bind(turn_id)
    .fetch_all(&mut *connection)
    .await
    .db()?;
    for graph_id in graph_ids {
        let Some(graph) = fetch_graph(connection, &graph_id).await? else {
            continue;
        };
        if schedule_graph_recovery(connection, &graph, now_unix_ms).await? {
            break;
        }
    }
    Ok(())
}

async fn schedule_graph_recovery(
    connection: &mut PgConnection,
    graph: &LocalTaskGraph,
    now_unix_ms: i64,
) -> Result<bool, ClientStorageError> {
    let graph_id = &graph.graph_id;
    if graph.status != LocalTaskGraphStatus::Failed
        || graph.source_entity_type != "conversation_turn"
    {
        return Ok(false);
    }
    let has_unreviewed_side_effects: bool = sqlx::query_scalar(
        "SELECT EXISTS(SELECT 1 FROM local_agent_runs run \
         JOIN local_tasks task ON task.task_id = run.owner_entity_id \
         WHERE task.graph_id = $1 AND run.owner_entity_type = 'task' \
           AND run.status = 'needs_review')",
    )
    .bind(graph_id)
    .fetch_one(&mut *connection)
    .await
    .db()?;
    if has_unreviewed_side_effects {
        return Ok(false);
    }
    let source = sqlx::query(
        "SELECT turn.conversation_id, turn.turn_id, turn.run_id, turn.status AS turn_status, \
         conversation.owner_user_id, message.content_json AS source_message_content \
         FROM local_conversation_turns turn \
         JOIN local_conversations conversation \
           ON conversation.conversation_id = turn.conversation_id \
         JOIN local_conversation_messages message \
           ON message.message_id = turn.user_message_id \
         WHERE (turn.turn_id = $1 OR turn.run_id IN (\
             SELECT payload_field(task.input_json, '$.retry_coordinator_run_id') \
             FROM local_tasks task WHERE task.graph_id = $2\
         )) \
         ORDER BY turn.created_at_unix_ms DESC, turn.insertion_order DESC LIMIT 1",
    )
    .bind(&graph.source_entity_id)
    .bind(graph_id)
    .fetch_optional(&mut *connection)
    .await
    .db()?;
    let Some(source) = source else {
        return Ok(false);
    };
    let turn_status: String = source.try_get("turn_status").db()?;
    if !matches!(turn_status.as_str(), "succeeded" | "failed") {
        return Ok(false);
    }
    let owner_user_id: String = source.try_get("owner_user_id").db()?;
    if owner_user_id != graph.owner_user_id {
        return Err(ClientStorageError::InvalidState(format!(
            "Task Graph owner does not match source Conversation: {graph_id}"
        )));
    }
    let conversation_id: String = source.try_get("conversation_id").db()?;
    let turn_id: String = source.try_get("turn_id").db()?;
    let source_run_id: String = source.try_get("run_id").db()?;
    let latest_turn_id: Option<String> = sqlx::query_scalar(
        "SELECT turn_id FROM local_conversation_turns WHERE conversation_id = $1 \
         ORDER BY created_at_unix_ms DESC, insertion_order DESC LIMIT 1",
    )
    .bind(&conversation_id)
    .fetch_optional(&mut *connection)
    .await
    .db()?;
    if latest_turn_id.as_deref() != Some(turn_id.as_str()) {
        return Ok(false);
    }
    let Some(mut source_run) =
        PostgresClientStorage::fetch_run_on(connection, &source_run_id).await?
    else {
        return Ok(false);
    };
    if source_run.profile_key != "main_chat"
        || source_run.iteration >= source_run.max_iterations
        || !matches!(
            source_run.status,
            LocalAgentRunStatus::Succeeded | LocalAgentRunStatus::Failed
        )
    {
        return Ok(false);
    }
    let terminal_signature = graph_terminal_signature(graph)?;
    if source_run
        .input
        .pointer("/task_graph_recovery/terminal_signature")
        .and_then(Value::as_str)
        == Some(terminal_signature.as_str())
    {
        return Ok(false);
    }
    let already_scheduled: bool = sqlx::query_scalar(
        "SELECT EXISTS(SELECT 1 FROM local_agent_events WHERE run_id = $1 \
             AND event_type = 'task_graph_recovery_scheduled' \
             AND payload_field(payload_json, '$.graph_id') = $2 \
             AND payload_field(payload_json, '$.terminal_signature') = $3)",
    )
    .bind(&source_run_id)
    .bind(graph_id)
    .bind(&terminal_signature)
    .fetch_one(&mut *connection)
    .await
    .db()?;
    if already_scheduled {
        return Ok(false);
    }
    let source_message_content: String = source.try_get("source_message_content").db()?;
    let source_message_content: Value = serde_json::from_str(&source_message_content)?;
    let summaries =
        graph_task_summaries(connection, graph_id, !contains_cjk(&source_message_content)).await?;
    let recovery_generation = source_run
        .input
        .pointer("/task_graph_recovery/recovery_generation")
        .and_then(Value::as_u64)
        .unwrap_or(0)
        .saturating_add(1);
    let mut recovery = chatos_local_agent_domain::recovery::graph_recovery(
        graph,
        &summaries,
        &terminal_signature,
        recovery_generation,
    );
    // One bounded reminder across the whole graph. The conversation remains
    // authoritative for later corrections, attachments and longer requests.
    if let Some(text) = source_run.input.get("message").and_then(Value::as_str) {
        recovery["original_request_excerpt"] = Value::String(text.chars().take(2000).collect());
        recovery["request_truncated"] = Value::Bool(text.chars().nth(2000).is_some());
    }
    source_run.input["task_graph_recovery"] = recovery.clone();
    let continuation =
        crate::run_continuation::for_resume(connection, &source_run, &recovery).await?;
    let updated = sqlx::query(
        "UPDATE local_agent_runs SET input_json = $1, status = 'continuation_ready', \
         version = version + 1, continuation_input_json = $2, \
         updated_at_unix_ms = $3 WHERE run_id = $4 AND status IN ('succeeded','failed') \
         AND version = $5",
    )
    .bind(serde_json::to_string(&source_run.input)?)
    .bind(serde_json::to_string(&continuation)?)
    .bind(now_unix_ms)
    .bind(&source_run_id)
    .bind(source_run.version as i64)
    .execute(&mut *connection)
    .await
    .db()?;
    if updated.rows_affected() != 1 {
        return Err(ClientStorageError::Conflict(format!(
            "source Main Chat changed while scheduling Task recovery: {source_run_id}"
        )));
    }
    PostgresClientStorage::insert_event(
        connection,
        &Uuid::new_v4().to_string(),
        &source_run_id,
        "task_graph_recovery_scheduled",
        &json!({
            "conversation_id": conversation_id,
            "turn_id": turn_id,
            "graph_id": graph_id,
            "recovery_generation": recovery_generation,
            "terminal_signature": terminal_signature,
        }),
        now_unix_ms,
    )
    .await?;
    Ok(true)
}

fn graph_terminal_signature(graph: &LocalTaskGraph) -> Result<String, ClientStorageError> {
    serde_json::to_string(
        &graph
            .tasks
            .iter()
            .map(|task| {
                json!({
                    "task_id": task.task_id,
                    "status": task.status,
                    "version": task.version,
                })
            })
            .collect::<Vec<_>>(),
    )
    .map_err(Into::into)
}

#[cfg(test)]
pub(super) async fn write_back_graph(
    connection: &mut PgConnection,
    graph_id: &str,
    now_unix_ms: i64,
) -> Result<bool, ClientStorageError> {
    let Some(graph) = fetch_graph(connection, graph_id).await? else {
        return Ok(false);
    };
    reconcile_graph_writeback(connection, &graph, now_unix_ms).await
}

pub(super) async fn reconcile_graph_writeback(
    connection: &mut PgConnection,
    graph: &LocalTaskGraph,
    now_unix_ms: i64,
) -> Result<bool, ClientStorageError> {
    let graph_id = &graph.graph_id;
    let notification_policy = resolve_local_task_graph_notification_policy(
        graph.tasks.iter().map(|task| &task.input),
        graph.tasks.len(),
    )
    .map_err(ClientStorageError::InvalidState)?;
    let task_callbacks_changed =
        write_back_terminal_task_callbacks(connection, graph_id, now_unix_ms).await?;
    if notification_policy == LocalTaskGraphNotificationPolicy::AllTasks
        || matches!(
            graph.status,
            LocalTaskGraphStatus::Pending | LocalTaskGraphStatus::Running
        )
        || graph.source_entity_type != "conversation_turn"
    {
        return Ok(task_callbacks_changed);
    }
    let terminal_signature = graph_terminal_signature(graph)?;
    let already_written: bool = sqlx::query_scalar(
        "SELECT EXISTS(SELECT 1 FROM local_task_graph_writebacks \
         WHERE graph_id = $1 AND terminal_signature = $2)",
    )
    .bind(graph_id)
    .bind(&terminal_signature)
    .fetch_one(&mut *connection)
    .await
    .db()?;
    if already_written {
        return Ok(task_callbacks_changed);
    }
    let source = sqlx::query(
        "SELECT turn.conversation_id, turn.turn_id, turn.run_id, conversation.owner_user_id, \
         source_run.input_json AS source_run_input_json, \
         message.content_json AS source_message_content \
         FROM local_conversation_turns turn \
         JOIN local_conversations conversation \
           ON conversation.conversation_id = turn.conversation_id \
         JOIN local_agent_runs source_run ON source_run.run_id = turn.run_id \
         JOIN local_conversation_messages message \
           ON message.message_id = turn.user_message_id \
         WHERE turn.turn_id = $1",
    )
    .bind(&graph.source_entity_id)
    .fetch_optional(&mut *connection)
    .await
    .db()?;
    let Some(source) = source else {
        return Ok(task_callbacks_changed);
    };
    let owner_user_id: String = source.try_get("owner_user_id").db()?;
    if owner_user_id != graph.owner_user_id {
        return Err(ClientStorageError::InvalidState(format!(
            "Task Graph owner does not match source Conversation: {graph_id}"
        )));
    }
    let conversation_id: String = source.try_get("conversation_id").db()?;
    let turn_id: String = source.try_get("turn_id").db()?;
    let source_run_id: String = source.try_get("run_id").db()?;
    let source_message_content: String = source.try_get("source_message_content").db()?;
    let source_message_content: Value = serde_json::from_str(&source_message_content)?;
    let source_run_input_json: String = source.try_get("source_run_input_json").db()?;
    let source_run_input: Value = serde_json::from_str(&source_run_input_json)?;
    let english = !contains_cjk(&source_message_content);
    let generation: i64 = sqlx::query_scalar(
        "SELECT COALESCE(MAX(generation), 0) + 1 FROM local_task_graph_writebacks \
         WHERE graph_id = $1",
    )
    .bind(graph_id)
    .fetch_one(&mut *connection)
    .await
    .db()?;
    let message_id = format!("task-graph:{graph_id}:{generation}");
    let tasks = graph_task_summaries(connection, graph_id, english).await?;
    let summary = graph_summary_text(graph.status, &tasks, english);
    let delivery_text = (notification_policy == LocalTaskGraphNotificationPolicy::ProgressSummary)
        .then_some(summary.as_str());
    let content = json!({
        "type": "task_graph_terminal",
        "graph_id": graph_id,
        "status": graph.status,
        "notification_policy": notification_policy,
        "summary": summary,
        "delivery_text": delivery_text,
        "tasks": tasks,
    });
    let ordinal = next_message_ordinal(connection, &conversation_id).await?;
    sqlx::query(
        "INSERT INTO local_conversation_messages(\
         message_id, conversation_id, turn_id, ordinal, role, content_json, metadata_json, \
         created_at_unix_ms) VALUES($1, $2, $3, $4, 'assistant', $5, $6, $7)",
    )
    .bind(&message_id)
    .bind(&conversation_id)
    .bind(&turn_id)
    .bind(ordinal)
    .bind(serde_json::to_string(&content)?)
    .bind(serde_json::to_string(&json!({
        "kind": "task_graph_terminal",
        "graph_id": graph_id,
        "generation": generation,
        "notification_policy": notification_policy,
    }))?)
    .bind(now_unix_ms)
    .execute(&mut *connection)
    .await
    .db()?;
    project_program_message_to_memory(
        connection,
        &owner_user_id,
        &source_run_id,
        &source_run_input,
        &conversation_id,
        &turn_id,
        &message_id,
        &content,
        &json!({
            "kind": "task_graph_terminal",
            "graph_id": graph_id,
            "generation": generation,
            "notification_policy": notification_policy,
        }),
        now_unix_ms,
    )
    .await?;
    sqlx::query(
        "INSERT INTO local_task_graph_writebacks(\
         graph_id, generation, terminal_signature, message_id, terminal_status, \
         created_at_unix_ms) VALUES($1, $2, $3, $4, $5, $6)",
    )
    .bind(graph_id)
    .bind(generation)
    .bind(&terminal_signature)
    .bind(&message_id)
    .bind(graph.status.as_str())
    .bind(now_unix_ms)
    .execute(&mut *connection)
    .await
    .db()?;
    sqlx::query(
        "UPDATE local_conversations SET version = version + 1, updated_at_unix_ms = $1 \
         WHERE conversation_id = $2",
    )
    .bind(now_unix_ms)
    .bind(&conversation_id)
    .execute(&mut *connection)
    .await
    .db()?;
    PostgresClientStorage::insert_event(
        connection,
        &format!("task-writeback:{graph_id}:{generation}"),
        &source_run_id,
        "task_graph_written_back",
        &json!({
            "conversation_id": conversation_id,
            "turn_id": turn_id,
            "graph_id": graph_id,
            "status": graph.status,
            "notification_policy": notification_policy,
            "message_id": message_id,
            "generation": generation,
        }),
        now_unix_ms,
    )
    .await?;
    Ok(true)
}
