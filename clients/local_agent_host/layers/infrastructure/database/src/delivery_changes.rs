// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{
    ClientStorageError as Error, IdempotentCommand, PgResultExt, PostgresClientStorage as Db,
};
use chatos_local_agent_protocol::{
    BatchDirectActivityCommand, ChangeMode, DeliverySnapshot, DeliveryTarget, DirectActivity,
    RequestTaskChangeCommand,
};
use sha2::{Digest, Sha256};
use sqlx::{PgConnection, Row};

pub(super) async fn batch_direct_activity(
    db: &Db,
    q: &BatchDirectActivityCommand,
) -> Result<Vec<DirectActivity>, Error> {
    q.validate().map_err(Error::InvalidState)?;
    // Unmatched rows are unavailable. Never disclose whether a foreign ID exists.
    let rows=sqlx::query(
        "SELECT g.graph_id,t.task_id,t.title,t.status,r.run_id,r.status AS run_status,t.version,
                greatest(t.updated_at_unix_ms,r.updated_at_unix_ms) AS updated,
                EXISTS(SELECT FROM local_agent_held_tasks h WHERE h.task_id=t.task_id) AS held,
                EXISTS(SELECT FROM local_agent_draining_runs d WHERE d.run_id=r.run_id) AS operation_in_flight
         FROM json_to_recordset($1::json) AS q(graph_id text,task_id text,message_id text,room_id text)
         JOIN local_task_graphs g ON g.graph_id=q.graph_id AND g.owner_user_id=$2
           AND g.source_entity_type='agent_direct_message' AND g.source_entity_id=q.message_id
         JOIN local_tasks t ON t.task_id=q.task_id AND t.graph_id=g.graph_id
           AND payload_field(t.input_json,'$.agent_id')=$3
           AND payload_field(t.input_json,'$.agent_direct_room_id')=q.room_id
           AND payload_field(t.input_json,'$.agent_direct_message_id')=q.message_id
         LEFT JOIN local_agent_runs r ON r.run_id=COALESCE(t.active_run_id,t.terminal_run_id)
           AND r.owner_user_id=$2 AND r.owner_entity_type='task' AND r.owner_entity_id=t.task_id")
        .bind(serde_json::to_string(&q.targets)?).bind(&q.owner_user_id).bind(&q.agent_id)
        .fetch_all(&db.pool).await.db()?;
    rows.into_iter()
        .map(|r| {
            Ok(DirectActivity {
                graph_id: r.try_get("graph_id").db()?,
                task_id: r.try_get("task_id").db()?,
                title: r.try_get("title").db()?,
                status: r.try_get("status").db()?,
                run_id: r.try_get("run_id").db()?,
                run_status: r.try_get("run_status").db()?,
                version: r.try_get("version").db()?,
                updated_at_unix_ms: r.try_get("updated").db()?,
                held: r.try_get("held").db()?,
                operation_in_flight: r.try_get("operation_in_flight").db()?,
            })
        })
        .collect()
}

async fn snapshot(c: &mut PgConnection, q: &DeliveryTarget) -> Result<DeliverySnapshot, Error> {
    let r=sqlx::query(
        "SELECT t.status,t.version,o.request_id,o.project_id,p.generation,
            COALESCE((SELECT max(id) FROM local_task_reviews WHERE task_id=t.task_id),0) AS head,
            1+(SELECT count(*) FROM local_task_reviews WHERE task_id=t.task_id AND NOT approved) AS requirement,
            (SELECT state FROM local_task_changes WHERE task_id=t.task_id
             ORDER BY requirement_version DESC, (state='superseded'),  created_at_unix_ms DESC LIMIT 1) AS state,
            (t.active_run_id IS NOT NULL OR t.status IN ('ready','pending','succeeded','failed'))
            AND NOT EXISTS(SELECT FROM local_task_dependencies WHERE prerequisite_task_id=t.task_id)
            AND NOT EXISTS(SELECT FROM local_task_external_dependencies WHERE prerequisite_task_id=t.task_id)
            AND NOT EXISTS(SELECT FROM local_task_followup_reviews WHERE task_id=t.task_id AND state='held')
            AND NOT EXISTS(SELECT FROM local_agent_runs r
                WHERE r.run_id=COALESCE(t.active_run_id,t.terminal_run_id)
                 AND (r.status IN ('model_running','needs_review') OR EXISTS(
                      SELECT FROM local_agent_tool_invocations i WHERE i.run_id=r.run_id
                        AND i.status IN ('running','needs_review')))) AS safe
         FROM local_delivery_origins o JOIN local_tasks t ON t.task_id=o.task_id
         JOIN local_conversations c ON c.owner_user_id=o.owner_user_id AND c.conversation_id=o.conversation_id
         LEFT JOIN local_agent_direct_room_pauses p ON p.owner_user_id=o.owner_user_id AND p.room_id=o.room_id
         WHERE o.owner_user_id=$1 AND o.task_id=$2 AND o.source_message_id=$3
           AND ((o.source_entity_type='conversation_turn' AND c.conversation_id=$4
                AND c.resource_kind='project' AND c.resource_id=o.project_id)
             OR (o.source_entity_type='agent_direct_message' AND o.room_id=$5
                AND payload_field(t.input_json,'$.agent_direct_message_id')=$3
                AND ((c.resource_kind='project' AND c.resource_id=o.project_id) OR
                  (o.project_id IS NULL AND c.resource_kind='contact' AND c.resource_id='agent-direct-'||o.room_id))))")
        .bind(&q.owner_user_id).bind(&q.task_id).bind(&q.source_message_id)
        .bind(&q.conversation_id).bind(&q.room_id).fetch_optional(c).await.db()?
        .ok_or_else(||Error::NotFound("delivery target".into()))?;
    let cancelled = r.try_get::<&str, _>("status").db()? == "cancelled";
    Ok(DeliverySnapshot {
        task_id: q.task_id.clone(),
        project_id: r.try_get("project_id").db()?,
        request_id: r.try_get("request_id").db()?,
        task_version: r.try_get("version").db()?,
        requirement_version: r.try_get("requirement").db()?,
        review_id: r.try_get("head").db()?,
        pause_generation: r.try_get("generation").db()?,
        operation_id: None,
        state: if cancelled {
            "cancelled".into()
        } else {
            r.try_get::<Option<String>, _>("state")
                .db()?
                .unwrap_or("current".into())
        },
        can_dispatch: !cancelled && r.try_get::<bool, _>("safe").db()?,
    })
}

pub(super) async fn get_delivery_target(
    db: &Db,
    q: &DeliveryTarget,
) -> Result<DeliverySnapshot, Error> {
    q.validate().map_err(Error::InvalidState)?;
    let mut c = db.pool.acquire().await.db()?;
    let current = snapshot(&mut c, q).await?;
    let Some(id) = &q.operation_id else {
        return Ok(current);
    };
    let (receipt,state):(String,String)=sqlx::query_as(
        "SELECT receipt,state FROM local_task_changes WHERE owner_user_id=$1 AND operation_id=$2 AND task_id=$3")
        .bind(&q.owner_user_id).bind(id).bind(&q.task_id).fetch_optional(&mut *c).await.db()?
        .ok_or_else(||Error::NotFound("receipt_unknown".into()))?;
    let mut result: DeliverySnapshot = serde_json::from_str(&receipt)?;
    result.state = state;
    Ok(result)
}

pub(super) async fn request_task_change(
    db: &Db,
    q: &RequestTaskChangeCommand,
    cmd: &IdempotentCommand,
    now: i64,
) -> Result<DeliverySnapshot, Error> {
    q.validate().map_err(Error::InvalidState)?;
    let mut c = db.acquire_write().await.db()?;
    Db::begin_write(&mut c).await.db()?;
    let result = apply_change(&mut c, q, cmd, now).await;
    Db::finish_write(&mut c, result).await
}

async fn apply_change(
    c: &mut PgConnection,
    q: &RequestTaskChangeCommand,
    cmd: &IdempotentCommand,
    now: i64,
) -> Result<DeliverySnapshot, Error> {
    let t = &q.target;
    let op = t
        .operation_id
        .as_deref()
        .ok_or_else(|| Error::InvalidState("operation_id".into()))?;
    let before = snapshot(c, t).await?;
    let fingerprint = format!("{:x}", Sha256::digest(serde_json::to_vec(q)?));
    // This identity outlives the IPC response cache and a desktop restart.
    if let Some((old,data))=sqlx::query_as::<_,(String,String)>(
            "SELECT fingerprint,receipt FROM local_task_changes WHERE owner_user_id=$1 AND operation_id=$2")
            .bind(&t.owner_user_id).bind(op).fetch_optional(&mut *c).await.db()? {
            if old!=fingerprint {return Err(Error::Conflict("operation_mismatch".into()))}
            return Ok(serde_json::from_str(&data)?);
        }
    if let Some(old) = Db::replay(c, cmd).await.db()? {
        return Ok(old);
    }
    if before.task_version != q.expected_task_version
        || before.review_id != q.expected_review_id
        || before.requirement_version != q.expected_requirement_version
        || q.pause_generation != before.pause_generation
        || before.state == "cancelled"
    {
        return Err(Error::Conflict("version_conflict".into()));
    }
    if q.mode != ChangeMode::Record && !before.can_dispatch {
        return Err(Error::Conflict("uncertain_effect".into()));
    }
    if q.mode == ChangeMode::Apply && before.state != "recorded" {
        return Err(Error::Conflict("no pending revision".into()));
    }
    let review: Option<i64> = if matches!(q.mode, ChangeMode::Apply | ChangeMode::Cancel) {
        None
    } else {
        Some(sqlx::query_scalar(
                "INSERT INTO local_task_reviews(owner_user_id,project_id,task_id,task_version,approved,note,created_at_unix_ms)
                 VALUES($1,$2,$3,$4,false,$5,$6) RETURNING id")
                .bind(&t.owner_user_id).bind(before.project_id.as_deref().unwrap_or("")).bind(&t.task_id)
                .bind(before.task_version).bind(q.content.trim()).bind(now).fetch_one(&mut *c).await.db()?)
    };
    let phase = match q.mode {
        ChangeMode::Record => {
            sqlx::query("INSERT INTO local_task_change_holds(task_id,reason,room_id) VALUES($1,'revision',$2)
                  ON CONFLICT(task_id) DO UPDATE SET reason='revision'")
                    .bind(&t.task_id).bind(&t.room_id).execute(&mut *c).await.db()?;
            "recorded"
        }
        mode => {
            // Nested lifecycle operations share this transaction. Only the outer command owns a receipt.
            let inner = IdempotentCommand {
                persist_receipt: false,
                ..cmd.clone()
            };
            let event = format!("revision-{}", &fingerprint[..32]);
            if mode == ChangeMode::Cancel {
                super::task_commands::cancel_task(
                    c,
                    &inner,
                    &t.owner_user_id,
                    &t.task_id,
                    Some(before.task_version as u64),
                    "user_cancelled",
                    &[],
                    &event,
                    now,
                )
                .await?;
            } else {
                let started:bool=sqlx::query_scalar("SELECT active_run_id IS NOT NULL OR status IN ('succeeded','failed') FROM local_tasks WHERE task_id=$1")
                       .bind(&t.task_id).fetch_one(&mut *c).await.db()?;
                if started {
                    super::task_commands::restart_task(
                        c,
                        &inner,
                        &t.owner_user_id,
                        &t.task_id,
                        before.task_version as u64,
                        "requirements_changed",
                        &event,
                        now,
                    )
                    .await?;
                }
            }
            sqlx::query("DELETE FROM local_task_change_holds WHERE task_id=$1")
                .bind(&t.task_id)
                .execute(&mut *c)
                .await
                .db()?;
            if mode == ChangeMode::Cancel {
                "cancelled"
            } else {
                "queued"
            }
        }
    };
    // Applying a recorded request advances the original phone receipt, too.
    let prior_state = if q.mode == ChangeMode::Apply {
        "queued"
    } else {
        "superseded"
    };
    sqlx::query("UPDATE local_task_changes SET state=$2 WHERE task_id=$1 AND state IN ('recorded','queued')")
            .bind(&t.task_id).bind(prior_state).execute(&mut *c).await.db()?;
    if let (Some(room), Some(generation)) = (&t.room_id, q.pause_generation) {
        if phase == "queued" {
            sqlx::query(
                "INSERT INTO local_direct_releases(owner_user_id,room_id,generation,task_id)
                    VALUES($1,$2,$3,$4) ON CONFLICT(task_id) DO NOTHING",
            )
            .bind(&t.owner_user_id)
            .bind(room)
            .bind(generation)
            .bind(&t.task_id)
            .execute(&mut *c)
            .await
            .db()?;
        }
    }
    let mut receipt = snapshot(c, t).await?;
    receipt.operation_id = Some(op.into());
    receipt.state = phase.into();
    sqlx::query("INSERT INTO local_task_changes(owner_user_id,operation_id,task_id,review_id,fingerprint,
            requirement_version,state,receipt,created_at_unix_ms) VALUES($1,$2,$3,$4,$5,$6,$7,$8,$9)")
            .bind(&t.owner_user_id).bind(op).bind(&t.task_id).bind(review).bind(fingerprint)
            .bind(receipt.requirement_version).bind(phase).bind(serde_json::to_string(&receipt)?).bind(now)
            .execute(&mut *c).await.db()?;
    Db::record_receipt(c, cmd, &receipt, now).await.db()?;
    Ok(receipt)
}

/// Bind revisions only when the new Run is actually created. The canonical
/// dispatch input stays intact for authorization checks and historical Runs.
pub(super) async fn bind_run(
    c: &mut PgConnection,
    task: &str,
    run: &str,
    input: String,
) -> Result<String, Error> {
    let Some(version):Option<i64>=sqlx::query_scalar(
        "SELECT max(requirement_version) FROM local_task_changes WHERE task_id=$1 AND state IN ('queued','applied')")
        .bind(task).fetch_one(&mut *c).await.db()? else {return Ok(input)};
    let notes: Vec<String> = sqlx::query_scalar(
        "SELECT note FROM local_task_reviews WHERE task_id=$1 AND NOT approved ORDER BY id",
    )
    .bind(task)
    .fetch_all(&mut *c)
    .await
    .db()?;
    let completed:Vec<String>=sqlx::query_scalar(
        "SELECT i.tool_name||' ['||i.invocation_id||']' FROM local_agent_tool_invocations i
         JOIN local_agent_runs r ON r.run_id=i.run_id
         WHERE r.owner_entity_type='task' AND r.owner_entity_id=$1 AND i.status='succeeded' AND i.side_effecting
         ORDER BY i.insertion_order")
        .bind(task).fetch_all(&mut *c).await.db()?;
    let mut data: serde_json::Value = serde_json::from_str(&input)?;
    data["delivery_revisions"] = serde_json::json!(notes);
    data["requirement_version"] = version.into();
    data["completed_effects"] = serde_json::json!(completed);
    sqlx::query("UPDATE local_task_changes SET state='applied',run_id=$1 WHERE task_id=$2 AND state='queued'")
        .bind(run).bind(task).execute(c).await.db()?;
    Ok(serde_json::to_string(&data)?)
}
