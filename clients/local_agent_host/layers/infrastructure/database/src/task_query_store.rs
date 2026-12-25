// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{ClientStorageError, PgResultExt, PostgresClientStorage};
use chatos_local_agent_protocol::{
    LocalDeliveryTask, LocalTaskGraphListScope, LocalTaskGraphPage, LocalTaskGraphSummary,
    LocalTaskRecord, TaskGraphProgress,
};
use sqlx::Row;

pub(super) async fn list_graphs(
    storage: &PostgresClientStorage,
    owner_user_id: &str,
    scope: LocalTaskGraphListScope,
    project_id: Option<&str>,
    source_entity_type: Option<&str>,
    source_entity_id: Option<&str>,
    before_updated_at_unix_ms: Option<i64>,
    before_graph_id: Option<&str>,
    limit: u32,
) -> Result<LocalTaskGraphPage, ClientStorageError> {
    validate_page(
        owner_user_id,
        source_entity_type,
        source_entity_id,
        before_updated_at_unix_ms,
        before_graph_id,
        limit,
    )?;
    let scope_filter = match scope {
        LocalTaskGraphListScope::Active => " AND (has_waiting OR has_running)",
        LocalTaskGraphListScope::Terminal => " AND NOT (has_waiting OR has_running)",
        LocalTaskGraphListScope::All => "",
    };
    let cursor_filter = if before_updated_at_unix_ms.is_some() {
        " AND (updated_at_unix_ms, graph_id) < (?, ?)"
    } else {
        ""
    };
    let source_filter = if source_entity_type.is_some() {
        " AND g.source_entity_type = ? AND g.source_entity_id = ?"
    } else {
        ""
    };
    // Filter before cursor/limit, without parsing Task inputs on unfiltered requests.
    let project_filter = if project_id.is_some() {
        " AND (t.input_json IS JSON) AND payload_field(t.input_json, '$.project_id') = ?"
    } else {
        ""
    };
    // The delivery center requests All without a source filter. Seek first,
    // then aggregate the page plus one sentinel before joining the tasks.
    let page_project = project_id
        .filter(|_| scope == LocalTaskGraphListScope::All && source_entity_type.is_none());
    let graph_source = if page_project.is_some() {
        format!(
            "(SELECT graph_id FROM local_project_graph_activity
                   WHERE owner_user_id=? AND project_id=?{cursor_filter}
                   ORDER BY updated_at_unix_ms DESC,graph_id DESC LIMIT ?) page
                 JOIN local_task_graphs g ON g.graph_id=page.graph_id
                 JOIN local_tasks t ON t.graph_id=g.graph_id"
        )
    } else {
        "local_task_graphs g JOIN local_tasks t ON t.graph_id=g.graph_id".to_string()
    };
    let (outer_cursor, outer_limit) = if page_project.is_some() {
        ("", "")
    } else {
        (cursor_filter, " LIMIT ?")
    };
    let sql = format!(
        "WITH summaries AS (\
           SELECT g.graph_id, g.owner_user_id, g.source_entity_type, g.source_entity_id, \
             g.created_at_unix_ms, MAX(t.updated_at_unix_ms) AS updated_at_unix_ms, \
             COUNT(*) AS task_count, \
             SUM(CASE WHEN t.status = 'succeeded' THEN 1 ELSE 0 END) AS succeeded_task_count, \
             bool_or(t.status IN ('pending','ready')) AS has_waiting, \
             bool_or(t.status = 'running') AS has_running, \
             bool_or(t.active_run_id IS NOT NULL) AS has_run, \
             bool_or(t.status = 'failed') AS has_failed, \
             bool_or(t.status = 'cancelled') AS has_cancelled, \
             bool_or(t.status = 'blocked') AS has_blocked \
           FROM {graph_source} \
           WHERE g.owner_user_id = ?{source_filter}{project_filter} GROUP BY g.graph_id\
         ) SELECT graph_id, owner_user_id, source_entity_type, source_entity_id, \
           has_waiting, has_running, has_run, has_failed, has_cancelled, has_blocked, \
           task_count, succeeded_task_count, created_at_unix_ms, updated_at_unix_ms \
         FROM summaries WHERE 1 = 1{scope_filter}{outer_cursor} \
         ORDER BY updated_at_unix_ms DESC, graph_id DESC{outer_limit}"
    );
    let mut query = sqlx::query(sqlx::AssertSqlSafe(crate::schema::number_parameters(&sql)));
    if let Some(project) = page_project {
        query = query.bind(owner_user_id).bind(project);
        if let (Some(ts), Some(id)) = (before_updated_at_unix_ms, before_graph_id) {
            query = query.bind(ts).bind(id);
        }
        query = query.bind(i64::from(limit) + 1);
    }
    query = query.bind(owner_user_id);
    if let (Some(entity_type), Some(entity_id)) = (source_entity_type, source_entity_id) {
        query = query.bind(entity_type).bind(entity_id);
    }
    if let Some(project) = project_id {
        query = query.bind(project);
    }
    if page_project.is_none() {
        if let (Some(ts), Some(id)) = (before_updated_at_unix_ms, before_graph_id) {
            query = query.bind(ts).bind(id);
        }
        query = query.bind(i64::from(limit) + 1);
    }
    // A single SELECT already has a consistent PostgreSQL snapshot. Only the
    // delivery view needs to keep it across a second query for the page's tasks.
    let (rows, delivery_snapshot) = if let Some(project) = project_id {
        let mut tx = storage.read_snapshot().await?;
        let rows = query.fetch_all(&mut *tx).await.db()?;
        (rows, Some((project, tx)))
    } else {
        (query.fetch_all(&storage.pool).await.db()?, None)
    };
    let mut graphs = rows
        .into_iter()
        .map(|row| {
            let succeeded_task_count = count(row.try_get("succeeded_task_count").db()?)?;
            let progress = TaskGraphProgress {
                has_waiting: row.try_get("has_waiting").db()?,
                has_run: row.try_get("has_run").db()?,
                has_running: row.try_get("has_running").db()?,
                has_succeeded: succeeded_task_count > 0,
                has_failed: row.try_get("has_failed").db()?,
                has_cancelled: row.try_get("has_cancelled").db()?,
                has_blocked: row.try_get("has_blocked").db()?,
            };
            Ok(LocalTaskGraphSummary {
                graph_id: row.try_get("graph_id").db()?,
                owner_user_id: row.try_get("owner_user_id").db()?,
                source_entity_type: row.try_get("source_entity_type").db()?,
                source_entity_id: row.try_get("source_entity_id").db()?,
                status: progress.status(),
                task_count: count(row.try_get("task_count").db()?)?,
                succeeded_task_count,
                created_at_unix_ms: row.try_get("created_at_unix_ms").db()?,
                updated_at_unix_ms: row.try_get("updated_at_unix_ms").db()?,
            })
        })
        .collect::<Result<Vec<_>, ClientStorageError>>()?;
    let has_more = graphs.len() > limit as usize;
    graphs.truncate(limit as usize);
    let (next_before_updated_at_unix_ms, next_before_graph_id) =
        super::continuation_row(&graphs, has_more)?
            .map(|last| (last.updated_at_unix_ms, last.graph_id.clone()))
            .unzip();
    let delivery_tasks = if let Some((project, mut tx)) = delivery_snapshot {
        let tasks = delivery_tasks(&mut tx, owner_user_id, project, &graphs).await?;
        tx.commit().await.db()?;
        tasks
    } else {
        None
    };
    Ok(LocalTaskGraphPage {
        graphs,
        delivery_tasks,
        next_before_updated_at_unix_ms,
        next_before_graph_id,
    })
}

fn count(value: i64) -> Result<u32, ClientStorageError> {
    u32::try_from(value)
        .map_err(|_| ClientStorageError::InvalidState("invalid Task Graph count".to_string()))
}

fn validate_page(
    owner_user_id: &str,
    source_entity_type: Option<&str>,
    source_entity_id: Option<&str>,
    before_updated_at_unix_ms: Option<i64>,
    before_graph_id: Option<&str>,
    limit: u32,
) -> Result<(), ClientStorageError> {
    let owner_valid = !owner_user_id.trim().is_empty()
        && owner_user_id.len() <= 256
        && !owner_user_id.chars().any(char::is_control);
    let source_valid = match (source_entity_type, source_entity_id) {
        (None, None) => true,
        (Some(entity_type), Some(entity_id)) => [entity_type, entity_id].into_iter().all(|value| {
            !value.trim().is_empty() && value.len() <= 256 && !value.chars().any(char::is_control)
        }),
        _ => false,
    };
    let cursor_valid = match (before_updated_at_unix_ms, before_graph_id) {
        (None, None) => true,
        (Some(timestamp), Some(graph_id)) => {
            timestamp >= 0
                && !graph_id.trim().is_empty()
                && graph_id.len() <= 256
                && !graph_id.chars().any(char::is_control)
        }
        _ => false,
    };
    if !owner_valid || !source_valid || !cursor_valid || !(1..=100).contains(&limit) {
        return Err(ClientStorageError::InvalidState(
            "invalid Task Graph list page request".to_string(),
        ));
    }
    Ok(())
}

// Keep the candidate set limited to the requested page. The source index can
// seek each Turn directly, including when a conversation has a long history.
pub(super) async fn graph_presence(
    storage: &PostgresClientStorage,
    owner: &str,
    conversation: &str,
    turns: &[&str],
) -> Result<Vec<(String, bool)>, ClientStorageError> {
    if turns.is_empty() {
        return Ok(Vec::new());
    }
    // Keep both probes short-circuiting. Terminal graphs need no JSON reads
    // beyond the first matching task to establish graph presence.
    sqlx::query_as(
        "WITH scoped AS NOT MATERIALIZED (\
           SELECT g.source_entity_id AS turn_id, t.status FROM local_task_graphs g \
           JOIN local_tasks t ON t.graph_id=g.graph_id \
           WHERE g.owner_user_id=$2 AND g.source_entity_type='conversation_turn' \
             AND payload_kind(t.input_json, '$.source_conversation_id')='string' \
             AND btrim(payload_field(t.input_json, '$.source_conversation_id'), chr(9)||chr(10)||chr(11)||chr(12)||chr(13)||' ')=$3\
         ) SELECT page.value, EXISTS(SELECT 1 FROM scoped WHERE turn_id=page.value \
              AND status IN ('pending','ready','running')) FROM payload_items($1) page \
           WHERE EXISTS(SELECT 1 FROM scoped WHERE turn_id=page.value) ORDER BY page.key",
    )
    .bind(serde_json::to_string(turns)?)
    .bind(owner)
    .bind(conversation)
    .fetch_all(&storage.pool)
    .await
    .db()
}

pub(super) async fn prerequisites(
    storage: &PostgresClientStorage,
    owner: &str,
    conversation: &str,
    ids: &[String],
) -> Result<Vec<(LocalTaskRecord, Vec<String>)>, ClientStorageError> {
    use super::task_store::{decode_scoped_task, SCOPED_TASK_SELECT};
    if ids.is_empty() {
        return Ok(Vec::new());
    }
    for id in ids {
        chatos_local_agent_protocol::validate_identifier("task_id", id)
            .map_err(ClientStorageError::InvalidState)?;
    }
    let sql = format!(
        "SELECT scoped.*, (SELECT coalesce(json_agg(prerequisite_task_id ORDER BY prerequisite_task_id)::text,'[]') \
          FROM local_task_dependencies d WHERE d.graph_id=scoped.graph_id AND d.task_id=scoped.task_id) \
          AS prerequisite_ids FROM ({SCOPED_TASK_SELECT} AND t.task_id IN (SELECT value FROM payload_items($5))) scoped"
    );
    let rows = sqlx::query(sqlx::AssertSqlSafe(sql))
        .bind(conversation)
        .bind(owner)
        .bind(owner)
        .bind(owner)
        .bind(serde_json::to_string(ids)?)
        .fetch_all(&storage.pool)
        .await
        .db()?;
    rows.into_iter()
        .map(|row| {
            let prerequisites: String = row.try_get("prerequisite_ids").db()?;
            Ok((
                decode_scoped_task(row)?,
                serde_json::from_str(&prerequisites)?,
            ))
        })
        .collect()
}

async fn delivery_tasks(
    connection: &mut sqlx::PgConnection,
    owner: &str,
    project: &str,
    graphs: &[LocalTaskGraphSummary],
) -> Result<Option<Vec<LocalDeliveryTask>>, ClientStorageError> {
    // Keep a bounded fallback to the original per-graph detail API.
    if graphs.iter().map(|g| u64::from(g.task_count)).sum::<u64>() > 256 {
        return Ok(None);
    }
    let ids = graphs.iter().map(|g| &g.graph_id).collect::<Vec<_>>();
    // Keep the page outermost. Otherwise PostgreSQL can scan every matching
    // project task and walk the JSON array once for each of those tasks.
    let rows = sqlx::query(
        "SELECT g.owner_user_id, t.graph_id, t.task_id, t.title, t.status, t.version, t.active_run_id, \
          t.updated_at_unix_ms, t.input_json, f.state AS followup_review_state, \
          r.terminal_outcome_json AS latest_terminal_outcome_json \
         FROM payload_items($1) page JOIN local_task_graphs g ON g.graph_id=page.value \
         JOIN local_tasks t ON t.graph_id=g.graph_id \
         LEFT JOIN local_task_followup_reviews f ON f.task_id=t.task_id \
         LEFT JOIN local_agent_runs r ON r.run_id=t.terminal_run_id AND r.owner_user_id=g.owner_user_id \
         WHERE g.owner_user_id=$2 AND (t.input_json IS JSON) AND payload_field(t.input_json,'$.project_id')=$3 \
         ORDER BY page.key,t.task_id",
    )
    .bind(serde_json::to_string(&ids)?)
    .bind(owner)
    .bind(project)
    .fetch_all(connection)
    .await
    .db()?;
    let (items, overflow) = project_rows(rows)?;
    Ok((!overflow).then_some(items))
}

fn project_rows(
    rows: Vec<sqlx::postgres::PgRow>,
) -> Result<(Vec<LocalDeliveryTask>, bool), ClientStorageError> {
    let mut tasks = Vec::with_capacity(rows.len());
    let mut bytes = 0;
    for row in rows {
        let mut input = super::task_followup_gate::task_input(&row)?;
        if let Some(fields) = input.as_object_mut() {
            fields.retain(|key, _| {
                matches!(
                    key.as_str(),
                    "project_id"
                        | "source_conversation_id"
                        | "agent_direct_room_id"
                        | "agent_direct_message_id"
                        | "agent_id"
                        | "agent_name"
                        | "objective"
                        | "expected_outputs"
                        | "acceptance_criteria"
                        | "followup_review_state"
                )
            });
        }
        if let Some(fields) = input.as_object_mut() {
            for key in [
                "delivery_source",
                "delivery_message",
                "delivery_turn",
                "delivery_request",
                "delivery_change",
            ] {
                if let Ok(Some(value)) = row.try_get::<Option<String>, _>(key) {
                    fields.insert(key.into(), value.into());
                }
            }
        }
        let status: String = row.try_get("status").db()?;
        let outcome = row
            .try_get::<Option<&str>, _>("latest_terminal_outcome_json")
            .db()?
            .map(serde_json::from_str)
            .transpose()?;
        let display = chatos_local_agent_domain::task_presentation::delivery_status(
            &status,
            &input,
            row.try_get::<Option<&str>, _>("active_run_id")
                .db()?
                .is_some(),
            outcome.as_ref(),
        );
        let task = LocalDeliveryTask {
            owner_user_id: row.try_get("owner_user_id").db()?,
            graph_id: row.try_get("graph_id").db()?,
            task_id: row.try_get("task_id").db()?,
            title: row.try_get("title").db()?,
            input,
            status,
            display_status: Some(display),
            version: row
                .try_get::<i64, _>("version")
                .db()?
                .try_into()
                .map_err(|_| ClientStorageError::InvalidState("invalid task version".into()))?,
            updated_at_unix_ms: row.try_get("updated_at_unix_ms").db()?,
            result_summary: outcome
                .as_ref()
                .and_then(super::task_result::terminal_outcome_text),
        };
        bytes += serde_json::to_vec(&task)?.len();
        if bytes > 2 * 1024 * 1024 && !tasks.is_empty() {
            return Ok((tasks, true));
        }
        tasks.push(task);
    }
    Ok((tasks, false))
}

/// Scan by immutable target key rather than activity time. A changed project
/// generation invalidates the cursor instead of mixing two different counts.
pub(super) async fn project_deliveries(
    db: &PostgresClientStorage,
    query: &chatos_local_agent_protocol::ListProjectDeliveriesCommand,
) -> Result<chatos_local_agent_protocol::ProjectDeliveryPage, ClientStorageError> {
    query.validate().map_err(ClientStorageError::InvalidState)?;
    let mut tx = db.pool.begin().await.db()?;
    sqlx::query("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY")
        .execute(&mut *tx)
        .await
        .db()?;
    let snapshot: i64 =
        sqlx::query_scalar("SELECT generation FROM local_delivery_generations WHERE project_id=$1 AND owner_user_id=$2")
            .bind(&query.project_id).bind(&query.owner_user_id)
            .fetch_optional(&mut *tx)
            .await
            .db()?
            .unwrap_or(0);
    if query.snapshot.is_some_and(|s| s != snapshot) {
        return Err(ClientStorageError::Conflict(
            "delivery snapshot changed".into(),
        ));
    }
    let mut rows=sqlx::query(
        "SELECT g.owner_user_id,t.graph_id,t.task_id,t.title,t.status,t.version,t.active_run_id,
          t.updated_at_unix_ms,t.input_json,f.state AS followup_review_state,
          r.terminal_outcome_json AS latest_terminal_outcome_json,
          o.source_entity_type AS delivery_source,o.source_message_id AS delivery_message,
          g.source_entity_id AS delivery_turn,o.request_id AS delivery_request,
          (SELECT state FROM local_task_changes h WHERE h.task_id=t.task_id
           ORDER BY requirement_version DESC, (state='superseded'), created_at_unix_ms DESC LIMIT 1) AS delivery_change
         FROM local_tasks t JOIN local_task_graphs g ON g.graph_id=t.graph_id
         JOIN local_delivery_origins o ON o.task_id=t.task_id
         LEFT JOIN local_task_followup_reviews f ON f.task_id=t.task_id
         LEFT JOIN local_agent_runs r ON r.run_id=t.terminal_run_id AND r.owner_user_id=g.owner_user_id
         WHERE g.owner_user_id=$1 AND payload_field(t.input_json,'$.project_id')=$2 AND t.task_id>$3
         ORDER BY t.task_id LIMIT 257")
        .bind(&query.owner_user_id).bind(&query.project_id).bind(query.after_task_id.as_deref().unwrap_or(""))
        .fetch_all(&mut *tx).await.db()?;
    tx.commit().await.db()?;
    let more = rows.len() > 256;
    rows.truncate(256);
    let (items, overflow) = project_rows(rows)?;
    let next_after_task_id = items
        .last()
        .filter(|_| more || overflow)
        .map(|item| item.task_id.clone());
    Ok(chatos_local_agent_protocol::ProjectDeliveryPage {
        items,
        snapshot,
        next_after_task_id,
    })
}
