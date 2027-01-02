// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{
    task_conversation_writeback::reconcile_graph_writeback,
    task_graph_store::fetch_graph,
    task_lifecycle::{propagate_blocked, reconcile_task_after_run, unlock_satisfied},
    task_replacement_validation::validate_replacement_tasks,
    ClientStorageError, IdempotentCommand, PgResultExt, PostgresClientStorage,
};
use chatos_local_agent_protocol::{
    task_input_without_terminal, LocalTaskGraph, LocalTaskStatus, StartTaskWithoutTerminalCommand,
};
use sqlx::{PgConnection, Row};
use std::{
    collections::{HashSet, VecDeque},
    str::FromStr,
};

const MAX_CASCADE_CANCEL_TASKS: usize = 500;

#[allow(clippy::too_many_arguments)]
pub(super) async fn cancel_task(
    connection: &mut PgConnection,
    command: &IdempotentCommand,
    owner_user_id: &str,
    task_id: &str,
    expected_version: Option<u64>,
    reason: &str,
    replacement_task_ids: &[String],
    run_event_id: &str,
    now_unix_ms: i64,
) -> Result<LocalTaskGraph, ClientStorageError> {
    if let Some(replay) = PostgresClientStorage::replay(connection, command).await? {
        return Ok(replay);
    }
    let row = sqlx::query(
        "SELECT t.graph_id, t.status, t.active_run_id, t.version FROM local_tasks t \
         JOIN local_task_graphs g ON g.graph_id = t.graph_id \
         WHERE t.task_id = $1 AND g.owner_user_id = $2",
    )
    .bind(task_id)
    .bind(owner_user_id)
    .fetch_optional(&mut *connection)
    .await
    .db()?
    .ok_or_else(|| ClientStorageError::NotFound(task_id.to_string()))?;
    let graph_id: String = row.try_get("graph_id").db()?;
    let status = LocalTaskStatus::from_str(&row.try_get::<String, _>("status").db()?)
        .map_err(ClientStorageError::InvalidState)?;
    let version = u64::try_from(row.try_get::<i64, _>("version").db()?)
        .map_err(|_| ClientStorageError::InvalidState("invalid task version".to_string()))?;
    if expected_version.is_some_and(|expected| expected != version) {
        return Err(ClientStorageError::Conflict(format!(
            "task version changed: {task_id}"
        )));
    }
    validate_replacement_tasks(connection, owner_user_id, task_id, replacement_task_ids).await?;
    if status == LocalTaskStatus::Failed {
        return Err(ClientStorageError::Conflict(format!(
            "terminal task cannot be cancelled: {task_id}"
        )));
    }
    if matches!(
        status,
        LocalTaskStatus::Pending
            | LocalTaskStatus::Ready
            | LocalTaskStatus::Running
            | LocalTaskStatus::Blocked
    ) {
        cancel_one_task(
            connection,
            task_id,
            version,
            status,
            row.try_get("active_run_id").db()?,
            reason,
            replacement_task_ids,
            None,
            None,
            run_event_id,
            now_unix_ms,
        )
        .await?;
    }
    cascade_cancel_dependents(
        connection,
        &graph_id,
        task_id,
        reason,
        run_event_id,
        now_unix_ms,
    )
    .await?;
    let graph = fetch_graph(connection, &graph_id)
        .await?
        .ok_or_else(|| ClientStorageError::NotFound(graph_id.clone()))?;
    reconcile_graph_writeback(connection, &graph, now_unix_ms).await?;
    PostgresClientStorage::record_receipt(connection, command, &graph, now_unix_ms).await?;
    Ok(graph)
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn cancel_one_task(
    connection: &mut PgConnection,
    task_id: &str,
    version: u64,
    status: LocalTaskStatus,
    active_run_id: Option<String>,
    reason: &str,
    replacement_task_ids: &[String],
    cancelled_because_task_id: Option<&str>,
    cascade_root_task_id: Option<&str>,
    run_event_id: &str,
    now_unix_ms: i64,
) -> Result<(), ClientStorageError> {
    // Abandoning a blocked Task cancels its workflow, not the historical uncertain
    // execution result. Keep needs_review and its diagnostic intact for inspection.
    let cancelled_run_id = if active_run_id.is_none() && status == LocalTaskStatus::Blocked {
        sqlx::query_scalar(
            "SELECT run_id FROM local_agent_runs WHERE owner_entity_type = 'task' \
             AND owner_entity_id = $1 ORDER BY created_at_unix_ms DESC, insertion_order DESC LIMIT 1",
        )
        .bind(task_id)
        .fetch_optional(&mut *connection)
        .await
        .db()?
    } else {
        active_run_id.clone()
    };
    if active_run_id.is_some() {
        cancel_active_run(
            connection,
            task_id,
            active_run_id.clone(),
            reason,
            run_event_id,
            now_unix_ms,
            false,
        )
        .await?;
    }
    let replacement_task_ids_json = serde_json::to_string(replacement_task_ids)?;
    let updated = sqlx::query(
        "UPDATE local_tasks SET status = 'cancelled', terminal_run_id = $1, active_run_id = NULL, \
         cancel_reason = $2, replacement_task_ids_json = $3, cancelled_because_task_id = $4, \
         cascade_root_task_id = $5, version = version + 1, updated_at_unix_ms = $6 \
         WHERE task_id = $7 AND version = $8 AND status IN ('pending','ready','running','blocked')",
    )
    .bind(&active_run_id)
    .bind(reason)
    .bind(replacement_task_ids_json)
    .bind(cancelled_because_task_id)
    .bind(cascade_root_task_id)
    .bind(now_unix_ms)
    .bind(task_id)
    .bind(
        i64::try_from(version)
            .map_err(|_| ClientStorageError::InvalidState("task version overflow".to_string()))?,
    )
    .execute(&mut *connection)
    .await
    .db()?;
    if updated.rows_affected() != 1 {
        return Err(ClientStorageError::Conflict(format!(
            "task changed while cancelling: {task_id}"
        )));
    }
    super::requirement_plan_store::release_cancelled_planning_head(
        connection,
        task_id,
        now_unix_ms,
    )
    .await?;
    // Reconcile any review candidate or hold for the Task being cancelled.
    sqlx::query(
        "UPDATE local_task_followup_reviews SET state = 'cancelled', \
         reason = $1, updated_at_unix_ms = $2 \
         WHERE task_id = $3 AND state IN ('pending','held')",
    )
    .bind(reason)
    .bind(now_unix_ms)
    .bind(task_id)
    .execute(&mut *connection)
    .await
    .db()?;
    if let Some(run_id) = cancelled_run_id {
        PostgresClientStorage::insert_event(
            connection,
            &format!("{run_event_id}:task-reconciled"),
            &run_id,
            if status == LocalTaskStatus::Blocked {
                "task_cancelled"
            } else {
                "task_state_reconciled"
            },
            &serde_json::json!({"task_id": task_id, "status": "cancelled"}),
            now_unix_ms,
        )
        .await?;
    }
    Ok(())
}

async fn cascade_cancel_dependents(
    connection: &mut PgConnection,
    _graph_id: &str,
    root_task_id: &str,
    root_reason: &str,
    run_event_prefix: &str,
    now_unix_ms: i64,
) -> Result<(), ClientStorageError> {
    let mut pending = VecDeque::from([root_task_id.to_string()]);
    let mut visited = HashSet::from([root_task_id.to_string()]);
    let mut cascade_count = 0_usize;
    while let Some(prerequisite_task_id) = pending.pop_front() {
        let rows = sqlx::query(
            "WITH dependents(task_id) AS (\
               SELECT task_id FROM local_task_dependencies WHERE prerequisite_task_id = $1 \
               UNION \
               SELECT task_id FROM local_task_external_dependencies \
               WHERE prerequisite_task_id = $2\
             ) SELECT task.task_id, task.status, task.active_run_id, task.version \
             FROM dependents dependency \
             JOIN local_tasks task ON task.task_id = dependency.task_id \
             ORDER BY task.created_at_unix_ms, task.task_id",
        )
        .bind(&prerequisite_task_id)
        .bind(&prerequisite_task_id)
        .fetch_all(&mut *connection)
        .await
        .db()?;
        for row in rows {
            let dependent_task_id: String = row.try_get("task_id").db()?;
            if !visited.insert(dependent_task_id.clone()) {
                continue;
            }
            cascade_count += 1;
            if cascade_count > MAX_CASCADE_CANCEL_TASKS {
                return Err(ClientStorageError::InvalidState(
                    "cascade cancellation exceeds the 500 Task limit".to_string(),
                ));
            }
            pending.push_back(dependent_task_id.clone());
            let status = LocalTaskStatus::from_str(&row.try_get::<String, _>("status").db()?)
                .map_err(ClientStorageError::InvalidState)?;
            if !matches!(
                status,
                LocalTaskStatus::Pending
                    | LocalTaskStatus::Ready
                    | LocalTaskStatus::Running
                    | LocalTaskStatus::Blocked
            ) {
                continue;
            }
            let reason = format!("prerequisite Task {root_task_id} was cancelled: {root_reason}");
            let version = u64::try_from(row.try_get::<i64, _>("version").db()?).map_err(|_| {
                ClientStorageError::InvalidState("invalid Task version".to_string())
            })?;
            cancel_one_task(
                connection,
                &dependent_task_id,
                version,
                status,
                row.try_get("active_run_id").db()?,
                &reason,
                &[],
                Some(root_task_id),
                Some(root_task_id),
                &format!("{run_event_prefix}:{dependent_task_id}"),
                now_unix_ms,
            )
            .await?;
        }
    }
    Ok(())
}

async fn cancel_active_run(
    connection: &mut PgConnection,
    task_id: &str,
    run_id: Option<String>,
    reason: &str,
    run_event_id: &str,
    now_unix_ms: i64,
    reconcile_task: bool,
) -> Result<(), ClientStorageError> {
    let run_id = run_id.ok_or_else(|| {
        ClientStorageError::InvalidState(format!("running task has no active Run: {task_id}"))
    })?;
    let current = PostgresClientStorage::fetch_run_on(connection, &run_id)
        .await?
        .ok_or_else(|| ClientStorageError::NotFound(run_id.clone()))?;
    if current.status.is_terminal() {
        return Err(ClientStorageError::Conflict(format!(
            "active task Run is already terminal: {run_id}"
        )));
    }
    let updated = sqlx::query(
        "UPDATE local_agent_runs SET status = 'cancelled', version = version + 1, \
         claim_token = NULL, claim_until_unix_ms = NULL, next_attempt_at_unix_ms = NULL, \
         pending_tool_batch_json = NULL, continuation_input_json = NULL, \
         terminal_outcome_json = $1, updated_at_unix_ms = $2 WHERE run_id = $3 AND version = $4",
    )
    .bind(serde_json::to_string(
        &serde_json::json!({"reason": reason}),
    )?)
    .bind(now_unix_ms)
    .bind(&run_id)
    .bind(
        i64::try_from(current.version)
            .map_err(|_| ClientStorageError::InvalidState("run version overflow".to_string()))?,
    )
    .execute(&mut *connection)
    .await
    .db()?;
    if updated.rows_affected() != 1 {
        return Err(ClientStorageError::Conflict(format!(
            "task Run changed while cancelling: {run_id}"
        )));
    }
    super::tool_store::fail_open_invocations_for_cancelled_run(
        connection,
        &run_id,
        reason,
        now_unix_ms,
    )
    .await?;
    super::requirement_survey_store::delete_open_surveys_for_cancelled_run(
        connection,
        &run_id,
        now_unix_ms,
    )
    .await?;
    PostgresClientStorage::insert_event(
        connection,
        run_event_id,
        &run_id,
        "run_cancelled",
        &serde_json::json!({"reason": reason, "task_id": task_id}),
        now_unix_ms,
    )
    .await?;
    if reconcile_task {
        let cancelled = PostgresClientStorage::fetch_run_on(connection, &run_id)
            .await?
            .ok_or_else(|| ClientStorageError::NotFound(run_id.clone()))?;
        reconcile_task_after_run(connection, &cancelled, now_unix_ms).await?;
    }
    Ok(())
}

pub(super) async fn retry_task(
    connection: &mut PgConnection,
    command: &IdempotentCommand,
    retry: &chatos_local_agent_protocol::RetryTaskCommand,
    now_unix_ms: i64,
) -> Result<LocalTaskGraph, ClientStorageError> {
    let owner_user_id = retry.owner_user_id.as_str();
    let task_id = retry.task_id.as_str();
    let expected_version = retry.expected_version;
    let retry_instruction = retry.retry_instruction.as_deref();
    let coordinator_run_id = retry.coordinator_run_id.as_deref();
    if let Some(replay) = PostgresClientStorage::replay(connection, command).await? {
        return Ok(replay);
    }
    let row = sqlx::query(
        "SELECT t.graph_id, (g.source_entity_type = 'agent_direct_message' AND t.replacement_task_ids_json <> '[]') AS superseded, t.status, t.version, t.input_json FROM local_tasks t \
         JOIN local_task_graphs g ON g.graph_id = t.graph_id \
         WHERE t.task_id = $1 AND g.owner_user_id = $2",
    )
    .bind(task_id)
    .bind(owner_user_id)
    .fetch_optional(&mut *connection)
    .await
    .db()?
    .ok_or_else(|| ClientStorageError::NotFound(task_id.to_string()))?;
    let graph_id: String = row.try_get("graph_id").db()?;
    let status = LocalTaskStatus::from_str(&row.try_get::<String, _>("status").db()?)
        .map_err(ClientStorageError::InvalidState)?;
    let version = u64::try_from(row.try_get::<i64, _>("version").db()?)
        .map_err(|_| ClientStorageError::InvalidState("invalid task version".to_string()))?;
    if row.try_get::<bool, _>("superseded").db()? {
        return Err(ClientStorageError::Conflict(
            "A superseded private task cannot be resumed".into(),
        ));
    }
    if version != expected_version {
        return Err(ClientStorageError::Conflict(format!(
            "task version changed: {task_id}"
        )));
    }
    if !matches!(
        status,
        LocalTaskStatus::Failed | LocalTaskStatus::Cancelled | LocalTaskStatus::Blocked
    ) {
        return Err(ClientStorageError::Conflict(format!(
            "only failed, cancelled, or blocked tasks can be retried: {task_id}"
        )));
    }
    if let Some(coordinator_run_id) = coordinator_run_id {
        validate_retry_coordinator(connection, owner_user_id, task_id, coordinator_run_id).await?;
    }
    require_satisfied_prerequisites(connection, &graph_id, task_id).await?;
    reset_blocked_descendants(connection, &graph_id, task_id, now_unix_ms).await?;
    let input_json = super::task_retry_input::bind_retry(
        &row.try_get::<String, _>("input_json").db()?,
        retry_instruction,
        coordinator_run_id,
    )?;
    let updated = sqlx::query(
        "UPDATE local_tasks SET status = 'ready', terminal_run_id = NULL, active_run_id = NULL, \
         input_json = $1, version = version + 1, updated_at_unix_ms = $2 \
         WHERE task_id = $3 AND version = $4",
    )
    .bind(input_json)
    .bind(now_unix_ms)
    .bind(task_id)
    .bind(
        i64::try_from(version)
            .map_err(|_| ClientStorageError::InvalidState("task version overflow".to_string()))?,
    )
    .execute(&mut *connection)
    .await
    .db()?;
    if updated.rows_affected() != 1 {
        return Err(ClientStorageError::Conflict(format!(
            "task changed while retrying: {task_id}"
        )));
    }
    if let Some(message) = &retry.resume_message {
        // Bind the actual message before a worker can claim the new attempt.
        // The retry method stays in retry_instructions, separate from the sender.
        let original: serde_json::Value =
            serde_json::from_str(&row.try_get::<String, _>("input_json").db()?)?;
        let update = chatos_local_agent_protocol::GuideTaskCommand {
            owner_user_id: retry.owner_user_id.clone(),
            task_id: retry.task_id.clone(),
            graph_id: graph_id.clone(),
            room_id: message.room_id.clone(),
            agent_id: message.agent_id.clone(),
            source_message_id: original["agent_direct_message_id"]
                .as_str()
                .unwrap_or_default()
                .into(),
            message_id: message.message_id.clone(),
            source_order: Some(message.source_order),
            source: Some(message.source.clone()),
            instruction: message.source.content.clone(),
            run_id: String::new(),
            expected_version: expected_version + 1,
            also: Vec::new(),
        };
        update
            .validate()
            .map_err(ClientStorageError::InvalidState)?;
        super::task_guidance::enqueue(connection, &update, None, now_unix_ms).await?;
    }
    propagate_blocked(connection, &graph_id, now_unix_ms).await?;
    unlock_satisfied(connection, &graph_id, now_unix_ms).await?;
    let graph = fetch_graph(connection, &graph_id)
        .await
        .db()?
        .ok_or_else(|| ClientStorageError::NotFound(graph_id.clone()))?;
    PostgresClientStorage::record_receipt(connection, command, &graph, now_unix_ms)
        .await
        .db()?;
    Ok(graph)
}

async fn validate_retry_coordinator(
    connection: &mut PgConnection,
    owner_user_id: &str,
    task_id: &str,
    coordinator_run_id: &str,
) -> Result<(), ClientStorageError> {
    let conversation_id: String = sqlx::query_scalar(
        "SELECT turn.conversation_id FROM local_conversation_turns turn \
         JOIN local_agent_runs run ON run.run_id = turn.run_id \
         WHERE turn.run_id = $1 AND turn.status = 'running' \
           AND run.owner_user_id = $2 AND run.profile_key = 'main_chat'",
    )
    .bind(coordinator_run_id)
    .bind(owner_user_id)
    .fetch_optional(&mut *connection)
    .await
    .db()?
    .ok_or_else(|| {
        ClientStorageError::Conflict("retry coordinator is not an active Main Chat".into())
    })?;
    let query = format!(
        "SELECT EXISTS(SELECT 1 FROM ({} AND t.task_id = $5))",
        super::task_store::SCOPED_TASK_SELECT
    );
    let scoped: bool = sqlx::query_scalar(sqlx::AssertSqlSafe(query))
        .bind(conversation_id)
        .bind(owner_user_id)
        .bind(owner_user_id)
        .bind(owner_user_id)
        .bind(task_id)
        .fetch_one(&mut *connection)
        .await
        .db()?;
    if !scoped {
        return Err(ClientStorageError::Conflict(
            "Task is outside the retry coordinator's conversation scope".into(),
        ));
    }
    Ok(())
}

pub(super) async fn remove_task_terminal(
    connection: &mut PgConnection,
    command: &IdempotentCommand,
    start: &StartTaskWithoutTerminalCommand,
    now_unix_ms: i64,
) -> Result<LocalTaskGraph, ClientStorageError> {
    if let Some(replay) = PostgresClientStorage::replay(connection, command).await? {
        return Ok(replay);
    }
    let candidate = sqlx::query(
        "SELECT t.graph_id, t.input_json FROM local_tasks t \
         JOIN local_task_graphs g ON g.graph_id = t.graph_id \
         WHERE t.task_id = $1 AND g.owner_user_id = $2 AND t.version = $3 \
           AND t.status = 'ready' AND t.active_run_id IS NULL \
           AND NOT EXISTS (SELECT 1 FROM local_agent_runs r \
             WHERE r.owner_user_id = g.owner_user_id AND r.owner_entity_type = 'task' \
               AND r.owner_entity_id = t.task_id) \
           AND NOT EXISTS (SELECT 1 FROM local_task_followup_reviews f \
             WHERE f.task_id = t.task_id AND f.state IN ('pending', 'held')) \
           AND (payload_field(t.input_json, '$.schedule.run_at_unix_ms') IS NULL \
             OR payload_field(t.input_json, '$.schedule.run_at_unix_ms')::bigint <= $4)",
    )
    .bind(&start.task_id)
    .bind(&start.owner_user_id)
    .bind(
        i64::try_from(start.expected_version)
            .map_err(|_| ClientStorageError::Conflict("invalid task version".into()))?,
    )
    .bind(now_unix_ms)
    .fetch_optional(&mut *connection)
    .await
    .db()?
    .ok_or_else(|| {
        ClientStorageError::Conflict(
            "task is no longer ready to start without terminal access".into(),
        )
    })?;
    let graph_id: String = candidate.try_get("graph_id").db()?;
    let input: String = candidate.try_get("input_json").db()?;
    let input = task_input_without_terminal(&serde_json::from_str(&input)?, &start.task_id)
        .map_err(ClientStorageError::InvalidState)?
        .ok_or_else(|| {
            ClientStorageError::Conflict(
                "task still needs write or remote capabilities without the terminal".into(),
            )
        })?;
    require_satisfied_prerequisites(connection, &graph_id, &start.task_id)
        .await
        .db()?;
    sqlx::query(
        "UPDATE local_tasks SET input_json = $1, version = version + 1, updated_at_unix_ms = $2 \
         WHERE task_id = $3 AND graph_id = $4",
    )
    .bind(serde_json::to_string(&input)?)
    .bind(now_unix_ms)
    .bind(&start.task_id)
    .bind(&graph_id)
    .execute(&mut *connection)
    .await
    .db()?;
    let graph = fetch_graph(connection, &graph_id)
        .await
        .db()?
        .ok_or(ClientStorageError::NotFound(graph_id))?;
    PostgresClientStorage::record_receipt(connection, command, &graph, now_unix_ms).await?;
    Ok(graph)
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn restart_task(
    connection: &mut PgConnection,
    command: &IdempotentCommand,
    owner_user_id: &str,
    task_id: &str,
    expected_version: u64,
    reason: &str,
    run_event_prefix: &str,
    now_unix_ms: i64,
) -> Result<LocalTaskGraph, ClientStorageError> {
    if let Some(replay) = PostgresClientStorage::replay(connection, command)
        .await
        .db()?
    {
        return Ok(replay);
    }
    let row = sqlx::query(
        "SELECT t.graph_id, (g.source_entity_type = 'agent_direct_message' AND t.replacement_task_ids_json <> '[]') AS superseded, t.status, t.active_run_id, t.version FROM local_tasks t \
         JOIN local_task_graphs g ON g.graph_id = t.graph_id \
         WHERE t.task_id = $1 AND g.owner_user_id = $2",
    )
    .bind(task_id)
    .bind(owner_user_id)
    .fetch_optional(&mut *connection)
    .await
    .db()?
    .ok_or_else(|| ClientStorageError::NotFound(task_id.to_string()))?;
    let graph_id: String = row.try_get("graph_id").db()?;
    let status = LocalTaskStatus::from_str(&row.try_get::<String, _>("status").db()?)
        .map_err(ClientStorageError::InvalidState)?;
    let version = u64::try_from(row.try_get::<i64, _>("version").db()?)
        .map_err(|_| ClientStorageError::InvalidState("invalid task version".to_string()))?;
    if row.try_get::<bool, _>("superseded").db()? {
        return Err(ClientStorageError::Conflict(
            "A superseded private task cannot be resumed".into(),
        ));
    }
    if version != expected_version {
        return Err(ClientStorageError::Conflict(format!(
            "task version changed: {task_id}"
        )));
    }
    let active_run_id: Option<String> = row.try_get("active_run_id").db()?;
    let has_started = active_run_id.is_some();
    if !has_started
        && !matches!(
            status,
            LocalTaskStatus::Succeeded | LocalTaskStatus::Failed | LocalTaskStatus::Cancelled
        )
    {
        return Err(ClientStorageError::Conflict(format!(
            "only started or terminal tasks can be restarted: {task_id}"
        )));
    }
    require_satisfied_prerequisites(connection, &graph_id, task_id)
        .await
        .db()?;

    let reset_version = if has_started {
        cancel_active_run(
            connection,
            task_id,
            active_run_id,
            reason,
            &format!("{run_event_prefix}-target"),
            now_unix_ms,
            true,
        )
        .await
        .db()?;
        version
            .checked_add(1)
            .ok_or_else(|| ClientStorageError::InvalidState("task version overflow".to_string()))?
    } else {
        version
    };

    let running_descendants = sqlx::query(
        "WITH RECURSIVE edges(task_id, prerequisite_task_id) AS (\
           SELECT task_id, prerequisite_task_id FROM local_task_dependencies \
           UNION \
           SELECT task_id, prerequisite_task_id FROM local_task_external_dependencies\
         ), descendants(task_id) AS (\
           SELECT task_id FROM edges WHERE prerequisite_task_id = $1 \
           UNION \
           SELECT d.task_id FROM edges d \
           JOIN descendants parent ON parent.task_id = d.prerequisite_task_id \
         ) SELECT task_id, active_run_id FROM local_tasks \
         WHERE active_run_id IS NOT NULL AND status IN ('ready','running') \
         AND task_id IN (SELECT task_id FROM descendants) \
         ORDER BY task_id",
    )
    .bind(task_id)
    .fetch_all(&mut *connection)
    .await
    .db()?;
    for (index, descendant) in running_descendants.into_iter().enumerate() {
        let descendant_id: String = descendant.try_get("task_id").db()?;
        cancel_active_run(
            connection,
            &descendant_id,
            descendant.try_get("active_run_id").db()?,
            reason,
            &format!("{run_event_prefix}-descendant-{index}"),
            now_unix_ms,
            true,
        )
        .await
        .db()?;
    }

    reset_descendants(connection, &graph_id, task_id, now_unix_ms)
        .await
        .db()?;
    let updated = sqlx::query(
        "UPDATE local_tasks SET status = 'ready', terminal_run_id = NULL, active_run_id = NULL, \
         version = version + 1, updated_at_unix_ms = $1 \
         WHERE task_id = $2 AND graph_id = $3 AND version = $4",
    )
    .bind(now_unix_ms)
    .bind(task_id)
    .bind(&graph_id)
    .bind(
        i64::try_from(reset_version)
            .map_err(|_| ClientStorageError::InvalidState("task version overflow".to_string()))?,
    )
    .execute(&mut *connection)
    .await
    .db()?;
    if updated.rows_affected() != 1 {
        return Err(ClientStorageError::Conflict(format!(
            "task changed while restarting: {task_id}"
        )));
    }
    propagate_blocked(connection, &graph_id, now_unix_ms)
        .await
        .db()?;
    unlock_satisfied(connection, &graph_id, now_unix_ms)
        .await
        .db()?;
    let graph = fetch_graph(connection, &graph_id)
        .await
        .db()?
        .ok_or_else(|| ClientStorageError::NotFound(graph_id.clone()))?;
    PostgresClientStorage::record_receipt(connection, command, &graph, now_unix_ms)
        .await
        .db()?;
    Ok(graph)
}

async fn require_satisfied_prerequisites(
    connection: &mut PgConnection,
    graph_id: &str,
    task_id: &str,
) -> Result<(), ClientStorageError> {
    let unsatisfied: i64 = sqlx::query_scalar(
        "WITH dependencies(prerequisite_task_id) AS (\
           SELECT prerequisite_task_id FROM local_task_dependencies \
           WHERE graph_id = $1 AND task_id = $2 \
           UNION \
           SELECT prerequisite_task_id FROM local_task_external_dependencies \
           WHERE task_id = $3\
         ) SELECT COUNT(*) FROM dependencies d \
         JOIN local_tasks prerequisite ON prerequisite.task_id = d.prerequisite_task_id \
         WHERE prerequisite.status <> 'succeeded'",
    )
    .bind(graph_id)
    .bind(task_id)
    .bind(task_id)
    .fetch_one(&mut *connection)
    .await
    .db()?;
    if unsatisfied != 0 {
        return Err(ClientStorageError::Conflict(format!(
            "task prerequisites are not satisfied: {task_id}"
        )));
    }
    Ok(())
}

async fn reset_blocked_descendants(
    connection: &mut PgConnection,
    _graph_id: &str,
    task_id: &str,
    now_unix_ms: i64,
) -> Result<(), ClientStorageError> {
    sqlx::query(
        "WITH RECURSIVE edges(task_id, prerequisite_task_id) AS (\
           SELECT task_id, prerequisite_task_id FROM local_task_dependencies \
           UNION \
           SELECT task_id, prerequisite_task_id FROM local_task_external_dependencies\
         ), descendants(task_id) AS (\
           SELECT task_id FROM edges WHERE prerequisite_task_id = $1 \
           UNION \
           SELECT d.task_id FROM edges d \
           JOIN descendants parent ON parent.task_id = d.prerequisite_task_id \
         ) UPDATE local_tasks SET status = 'pending', terminal_run_id = NULL, version = version + 1, \
         updated_at_unix_ms = $2 WHERE status = 'blocked' \
         AND task_id IN (SELECT task_id FROM descendants)",
    )
    .bind(task_id)
    .bind(now_unix_ms)
    .execute(&mut *connection)
    .await
    .db()?;
    Ok(())
}

async fn reset_descendants(
    connection: &mut PgConnection,
    _graph_id: &str,
    task_id: &str,
    now_unix_ms: i64,
) -> Result<(), ClientStorageError> {
    sqlx::query(
        "WITH RECURSIVE edges(task_id, prerequisite_task_id) AS (\
           SELECT task_id, prerequisite_task_id FROM local_task_dependencies \
           UNION \
           SELECT task_id, prerequisite_task_id FROM local_task_external_dependencies\
         ), descendants(task_id) AS (\
           SELECT task_id FROM edges WHERE prerequisite_task_id = $1 \
           UNION \
           SELECT d.task_id FROM edges d \
           JOIN descendants parent ON parent.task_id = d.prerequisite_task_id \
         ) UPDATE local_tasks SET status = 'pending', terminal_run_id = NULL, active_run_id = NULL, \
         version = version + 1, updated_at_unix_ms = $2 \
         WHERE task_id IN (SELECT task_id FROM descendants)",
    )
    .bind(task_id)
    .bind(now_unix_ms)
    .execute(&mut *connection)
    .await
    .db()?;
    Ok(())
}

#[cfg(test)]
#[path = "task_commands_tests.rs"]
mod tests;
