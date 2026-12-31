// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{decode_run_summary, ClientStorageError, PgResultExt, PostgresClientStorage};
use chatos_local_agent_protocol::{LocalAgentRunListScope, LocalAgentRunPage, LocalAgentRunStatus};
use sqlx::{Postgres, QueryBuilder};

pub(super) async fn list_runs(
    storage: &PostgresClientStorage,
    owner_user_id: &str,
    scope: LocalAgentRunListScope,
    status: Option<LocalAgentRunStatus>,
    updated_after_unix_ms: Option<i64>,
    before_updated_at_unix_ms: Option<i64>,
    before_run_id: Option<&str>,
    limit: u32,
) -> Result<LocalAgentRunPage, ClientStorageError> {
    validate_page(
        owner_user_id,
        scope,
        status,
        updated_after_unix_ms,
        before_updated_at_unix_ms,
        before_run_id,
        limit,
    )?;
    let scope_filter = match scope {
        LocalAgentRunListScope::Active => {
            " AND run.status NOT IN ('succeeded','failed','cancelled') \
             AND NOT (run.status = 'needs_review' AND task.status IS NOT NULL \
               AND task.status <> 'blocked')"
        }
        LocalAgentRunListScope::Terminal => " AND run.status IN ('succeeded','failed','cancelled')",
        LocalAgentRunListScope::All => "",
    };
    let status_filter = if status.is_some() {
        " AND run.status = ?"
    } else {
        ""
    };
    let cursor_filter = if before_updated_at_unix_ms.is_some() {
        " AND (run.updated_at_unix_ms < ? OR \
         (run.updated_at_unix_ms = ? AND run.run_id < ?))"
    } else {
        ""
    };
    let updated_after_filter = if updated_after_unix_ms.is_some() {
        " AND run.updated_at_unix_ms >= ?"
    } else {
        ""
    };
    let sql = format!(
        "SELECT run.run_id, run.owner_user_id, run.owner_entity_type, run.owner_entity_id, \
         run.profile_key, run.capability_policy_revision, run.input_json, run.status, \
         run.version, run.terminal_outcome_json, \
         task.status AS task_status, COALESCE(task.active_run_id, task.terminal_run_id) AS current_task_run_id, \
         run.created_at_unix_ms, run.updated_at_unix_ms FROM local_agent_runs run \
         LEFT JOIN (local_tasks task JOIN local_task_graphs graph ON graph.graph_id = task.graph_id) \
           ON run.owner_entity_type = 'task' AND task.task_id = run.owner_entity_id \
           AND graph.owner_user_id = run.owner_user_id \
         WHERE run.owner_user_id = ?{scope_filter}{status_filter}{updated_after_filter}{cursor_filter} \
         ORDER BY run.updated_at_unix_ms DESC, run.run_id DESC LIMIT ?"
    );
    let mut query = sqlx::query(sqlx::AssertSqlSafe(crate::schema::number_parameters(&sql)))
        .bind(owner_user_id);
    if let Some(status) = status {
        query = query.bind(status.as_str());
    }
    if let Some(updated_after_unix_ms) = updated_after_unix_ms {
        query = query.bind(updated_after_unix_ms);
    }
    if let (Some(timestamp), Some(run_id)) = (before_updated_at_unix_ms, before_run_id) {
        query = query.bind(timestamp).bind(timestamp).bind(run_id);
    }
    let mut connection = storage.pool.acquire().await.db()?;
    let rows = query
        .bind(i64::from(limit) + 1)
        .fetch_all(&mut *connection)
        .await
        .db()?;
    let mut runs = rows
        .into_iter()
        .map(decode_run_summary)
        .collect::<Result<Vec<_>, _>>()?;
    let has_more = runs.len() > limit as usize;
    runs.truncate(limit as usize);
    let (next_before_updated_at_unix_ms, next_before_run_id) =
        super::continuation_row(&runs, has_more)?
            .map(|last| (last.updated_at_unix_ms, last.run_id.clone()))
            .unzip();
    Ok(LocalAgentRunPage {
        runs,
        next_before_updated_at_unix_ms,
        next_before_run_id,
    })
}

fn validate_page(
    owner_user_id: &str,
    scope: LocalAgentRunListScope,
    status: Option<LocalAgentRunStatus>,
    updated_after_unix_ms: Option<i64>,
    before_updated_at_unix_ms: Option<i64>,
    before_run_id: Option<&str>,
    limit: u32,
) -> Result<(), ClientStorageError> {
    if owner_user_id.trim().is_empty()
        || owner_user_id.len() > 256
        || owner_user_id.chars().any(char::is_control)
    {
        return Err(ClientStorageError::InvalidState(
            "owner_user_id must contain 1..=256 characters".to_string(),
        ));
    }
    let cursor_valid = match (before_updated_at_unix_ms, before_run_id) {
        (None, None) => true,
        (Some(timestamp), Some(run_id)) => {
            timestamp >= 0
                && !run_id.trim().is_empty()
                && run_id.len() <= 256
                && !run_id.chars().any(char::is_control)
        }
        _ => false,
    };
    let status_matches_scope = status.is_none_or(|status| match scope {
        LocalAgentRunListScope::Active => !status.is_terminal(),
        LocalAgentRunListScope::Terminal => status.is_terminal(),
        LocalAgentRunListScope::All => true,
    });
    if !(1..=100).contains(&limit)
        || updated_after_unix_ms.is_some_and(|value| value < 0)
        || !status_matches_scope
        || !cursor_valid
    {
        return Err(ClientStorageError::InvalidState(
            "invalid Run list page request".to_string(),
        ));
    }
    Ok(())
}

pub(super) async fn next_retry_at(
    storage: &PostgresClientStorage,
    owner_user_id: &str,
) -> Result<Option<i64>, ClientStorageError> {
    let mut connection = storage.pool.acquire().await.db()?;
    sqlx::query_scalar::<_, Option<i64>>(
        "SELECT MIN(deadline) FROM (\
           SELECT MIN(next_attempt_at_unix_ms) AS deadline FROM local_agent_runs \
             WHERE owner_user_id = $1 AND status = 'retry_scheduled' \
               AND NOT EXISTS (SELECT 1 FROM local_agent_held_tasks f \
                 WHERE local_agent_runs.owner_entity_type = 'task' \
                   AND f.task_id = local_agent_runs.owner_entity_id) \
           UNION ALL \
           SELECT MIN(claim_until_unix_ms) AS deadline FROM local_agent_runs \
             WHERE owner_user_id = $2 AND status = 'model_running' \
               AND claim_until_unix_ms IS NOT NULL \
           UNION ALL \
           SELECT MIN(i.claim_until_unix_ms) AS deadline \
             FROM local_agent_tool_invocations i \
             INNER JOIN local_agent_runs r ON r.run_id = i.run_id \
             WHERE r.owner_user_id = $3 AND i.status = 'running' \
               AND i.claim_until_unix_ms IS NOT NULL\
         )",
    )
    .bind(owner_user_id)
    .bind(owner_user_id)
    .bind(owner_user_id)
    .fetch_one(&mut *connection)
    .await
    .db()
}

pub(super) async fn ready_host_work_count(
    storage: &PostgresClientStorage,
    owner_user_id: &str,
    now_unix_ms: i64,
    include_tool_names: Option<&[String]>,
    exclude_tool_names: &[String],
    tool_execution_route: Option<chatos_local_agent_protocol::LocalAgentToolExecutionRoute>,
) -> Result<u64, ClientStorageError> {
    let mut connection = storage.pool.acquire().await.db()?;
    let run_count: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM local_agent_runs \
         WHERE owner_user_id = $1 AND iteration < max_iterations \
            AND status IN ('queued', 'model_ready', 'continuation_ready', 'retry_scheduled') \
            AND (status <> 'retry_scheduled' OR next_attempt_at_unix_ms <= $2) \
            AND NOT EXISTS (SELECT 1 FROM local_agent_held_tasks f \
           WHERE local_agent_runs.owner_entity_type = 'task' \
             AND f.task_id = local_agent_runs.owner_entity_id)",
    )
    .bind(owner_user_id)
    .bind(now_unix_ms)
    .fetch_one(&mut *connection)
    .await
    .db()?;
    let task_count: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM local_tasks t \
         INNER JOIN local_task_graphs g ON g.graph_id = t.graph_id \
         WHERE g.owner_user_id = $1 AND t.status = 'ready' AND t.active_run_id IS NULL \
         AND NOT EXISTS (SELECT 1 FROM local_agent_held_tasks f \
           WHERE f.task_id = t.task_id) \
         AND (payload_field(t.input_json, '$.schedule.run_at_unix_ms') IS NULL \
           OR payload_field(t.input_json, '$.schedule.run_at_unix_ms')::bigint <= $2)",
    )
    .bind(owner_user_id)
    .bind(now_unix_ms)
    .fetch_one(&mut *connection)
    .await
    .db()?;

    let mut tool_query = QueryBuilder::<Postgres>::new(
        "SELECT COUNT(*) FROM local_agent_tool_invocations i \
         INNER JOIN local_agent_runs r ON r.run_id = i.run_id \
         WHERE r.owner_user_id = ",
    );
    tool_query.push_bind(owner_user_id).push(
        " AND i.status = 'pending' \
          AND i.approval_status IN ('not_required','approved') \
          AND r.status = 'waiting_tool_result' \
          AND NOT EXISTS (SELECT 1 FROM local_agent_held_tasks f \
            WHERE r.owner_entity_type = 'task' AND f.task_id = r.owner_entity_id)",
    );
    if let Some(tool_names) = include_tool_names {
        tool_query.push(" AND i.tool_name IN (");
        let mut separated = tool_query.separated(", ");
        for tool_name in tool_names {
            separated.push_bind(tool_name);
        }
        separated.push_unseparated(")");
    }
    if !exclude_tool_names.is_empty() {
        tool_query.push(" AND i.tool_name NOT IN (");
        let mut separated = tool_query.separated(", ");
        for tool_name in exclude_tool_names {
            separated.push_bind(tool_name);
        }
        separated.push_unseparated(")");
    }
    if let Some(execution_route) = tool_execution_route {
        tool_query
            .push(" AND i.execution_route = ")
            .push_bind(execution_route.as_str());
    }
    let tool_count: i64 = tool_query
        .build_query_scalar()
        .fetch_one(&mut *connection)
        .await
        .db()?;
    let total = run_count
        .saturating_add(task_count)
        .saturating_add(tool_count);
    u64::try_from(total).map_err(|_| {
        ClientStorageError::InvalidState("ready Host work count is negative".to_string())
    })
}
