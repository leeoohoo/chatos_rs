// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use chrono::{DateTime, Utc};
use memory_engine_sdk::{MemoryReviewAction, MemoryReviewReceipt};
use sha2::{Digest, Sha256};
use sqlx::{FromRow, Postgres, Transaction};
use uuid::Uuid;

use crate::db::Db;

pub(crate) struct ReviewBoundary<'a> {
    pub tenant: &'a str,
    pub source: &'a str,
    pub kind: &'a str,
    pub key: &'a str,
    pub partition: Option<&'a str>,
}

pub(crate) struct Change<'a> {
    pub boundary: ReviewBoundary<'a>,
    pub fact_id: &'a str,
    pub actor: &'a str,
    pub operation_id: Uuid,
    pub expected_revision: i64,
    pub action: MemoryReviewAction,
}

#[derive(Debug)]
pub(crate) enum ControlError {
    Invalid(String),
    Missing,
    Changed,
    Database(sqlx::Error),
}

impl From<sqlx::Error> for ControlError {
    fn from(error: sqlx::Error) -> Self {
        Self::Database(error)
    }
}

#[derive(FromRow)]
struct Target {
    scope_id: i64,
    fact_key: String,
    value_hash: String,
}

#[derive(Default, FromRow)]
struct Control {
    revision: i64,
    corrected_value: Option<String>,
    corrected_at: Option<DateTime<Utc>>,
    pinned: bool,
    deprioritized: bool,
    forgotten: bool,
}

pub(crate) async fn epoch(db: &Db, tenant: &str, source: &str) -> Result<i64, sqlx::Error> {
    sqlx::query_scalar(
        "SELECT CASE WHEN EXISTS (SELECT 1 FROM engine_memory_fact_expirations \
                    WHERE tenant_id=$1 AND source_id=$2 AND fenced_at IS NULL AND expires_at<=now()) \
                   THEN -1 \
                   ELSE COALESCE((SELECT revision FROM engine_memory_recall_epochs \
                                   WHERE tenant_id=$1 AND source_id=$2),0) END",
    )
    .bind(tenant)
    .bind(source)
    .fetch_one(db)
    .await
}

pub(crate) async fn scope_id(
    db: &Db,
    boundary: &ReviewBoundary<'_>,
) -> Result<Option<i64>, sqlx::Error> {
    sqlx::query_scalar(
        "SELECT scope_id FROM engine_memory_dream_scopes WHERE (tenant_id,source_id,scope_kind,scope_key, \
          project_partition_key)=($1,$2,$3,$4,COALESCE($5::text,''))",
    )
    .bind(boundary.tenant).bind(boundary.source).bind(boundary.kind).bind(boundary.key)
    .bind(boundary.partition).fetch_optional(db).await
}

pub(crate) async fn verify_generation_inputs(
    db: &Db,
    context: &serde_json::Value,
) -> Result<(), String> {
    let keys = |key: &str| {
        context[key]
            .as_str()
            .ok_or("missing Memory generation identity")
    };
    let ids = context["generation"]["input_manifest"]["inputs"]
        .as_array()
        .ok_or("missing frozen Memory generation inputs")?
        .iter()
        .map(|input| input["id"].as_str())
        .collect::<Option<Vec<_>>>()
        .ok_or("invalid frozen Memory generation inputs")?;
    let withheld = sqlx::query_scalar::<_,bool>(
        "SELECT EXISTS (SELECT 1 FROM engine_memory_withheld_records r WHERE r.tenant_id=$1 AND r.source_id=$2 \
                          AND r.record_id=ANY($3)) \
             OR EXISTS (SELECT 1 FROM engine_summaries s WHERE s.tenant_id=$1 AND s.source_id=$2 AND s.id=ANY($3) \
                AND engine_memory_output_withheld(s.tenant_id,s.source_id,'thread_summary',s.id)) \
             OR EXISTS (SELECT 1 FROM engine_subject_memories m WHERE m.tenant_id=$1 AND m.source_id=$2 AND m.id=ANY($3) \
                AND engine_memory_output_withheld(m.tenant_id,m.source_id,'subject_memory',m.id))",
    )
    .bind(keys("tenant_id")?).bind(keys("source_id")?).bind(ids)
    .fetch_one(db).await.map_err(|error|error.to_string())?;
    if withheld {
        return Err("Memory generation input has been withdrawn from recall".to_owned());
    }
    Ok(())
}

pub(crate) async fn change(
    db: &Db,
    request: Change<'_>,
) -> Result<MemoryReviewReceipt, ControlError> {
    let (action, replacement) = normalized_action(&request.action)?;
    let boundary = &request.boundary;
    let tenant = boundary.tenant;
    let source = boundary.source;
    let digest = serde_json::json!([
        boundary.kind,
        boundary.key,
        boundary.partition,
        request.fact_id,
        request.expected_revision,
        action,
        replacement,
        request.actor
    ]);
    let request_hash = hex::encode(Sha256::digest(digest.to_string().as_bytes()));
    let mut tx = db.begin().await?;
    let target = sqlx::query_as::<_, Target>(
        "SELECT s.scope_id,f.fact_key,engine_memory_control_occurrence_hash(f.fact_value, \
                 split_part(f.searchable_text,' ',1),f.observed_at,f.source_refs,f.source_fact_refs) AS value_hash \
           FROM engine_memory_fact_projections f JOIN engine_memory_dream_scopes s \
             ON (s.tenant_id,s.source_id,s.scope_kind,s.scope_key,s.project_partition_key)= \
                (f.tenant_id,f.source_id,f.scope_kind,f.scope_key,COALESCE(f.project_partition_key,'')) \
          WHERE (f.tenant_id,f.source_id,f.scope_kind,f.scope_key,f.fact_id)=($1,$2,$3,$4,$5) \
            AND f.project_partition_key IS NOT DISTINCT FROM $6 AND f.fact_value IS NOT NULL \
          FOR SHARE OF f",
    )
    .bind(tenant).bind(source).bind(boundary.kind).bind(boundary.key).bind(request.fact_id)
    .bind(boundary.partition).fetch_optional(&mut *tx).await?.ok_or(ControlError::Missing)?;

    // One source revision orders user writes and cache revocation. Take this
    // lock after the fact lock, as lifecycle writers acquire facts first.
    sqlx::query(
        "INSERT INTO engine_memory_recall_epochs(tenant_id,source_id) VALUES($1,$2) ON CONFLICT DO NOTHING",
    )
    .bind(tenant).bind(source).execute(&mut *tx).await?;
    sqlx::query_scalar::<_, i64>(
        "SELECT revision FROM engine_memory_recall_epochs WHERE tenant_id=$1 AND source_id=$2 FOR UPDATE",
    )
    .bind(tenant).bind(source).fetch_one(&mut *tx).await?;

    if let Some((stored, revision)) = sqlx::query_as::<_, (String, i64)>(
        "SELECT request_hash,revision FROM engine_memory_user_actions \
          WHERE tenant_id=$1 AND source_id=$2 AND operation_id=$3",
    )
    .bind(tenant)
    .bind(source)
    .bind(request.operation_id)
    .fetch_optional(&mut *tx)
    .await?
    {
        if stored != request_hash {
            return Err(ControlError::Changed);
        }
        return Ok(MemoryReviewReceipt {
            operation_id: request.operation_id.to_string(),
            revision,
        });
    }

    let mut current = sqlx::query_as::<_, Control>(
        "SELECT revision,corrected_value,corrected_at,pinned,deprioritized,forgotten \
           FROM engine_memory_user_fact_controls \
          WHERE (tenant_id,source_id,fact_id)=($1,$2,$3)",
    )
    .bind(tenant)
    .bind(source)
    .bind(request.fact_id)
    .fetch_optional(&mut *tx)
    .await?
    .unwrap_or_default();
    if current.revision != request.expected_revision || current.forgotten {
        return Err(ControlError::Changed);
    }
    let available = sqlx::query_scalar::<_, bool>(
        "SELECT EXISTS(SELECT 1 FROM engine_memory_eligible_facts f \
          WHERE (f.tenant_id,f.source_id,f.fact_id)=($1,$2,$3) AND f.status<>'retired')",
    )
    .bind(tenant)
    .bind(source)
    .bind(request.fact_id)
    .fetch_one(&mut *tx)
    .await?;
    if !available {
        return Err(ControlError::Missing);
    }

    apply_action(&mut current, &request.action, replacement.as_deref());
    let revision = sqlx::query_scalar::<_, i64>("SELECT engine_memory_bump_recall_epoch($1,$2)")
        .bind(tenant)
        .bind(source)
        .fetch_one(&mut *tx)
        .await?;
    sqlx::query(
        "INSERT INTO engine_memory_user_actions(tenant_id,source_id,operation_id,scope_id,target_fact_id, \
             fact_key,value_hash,actor_id,action,request_hash,revision,correction_value) \
         VALUES($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12)",
    )
    .bind(tenant).bind(source).bind(request.operation_id).bind(target.scope_id).bind(request.fact_id)
    .bind(&target.fact_key).bind(&target.value_hash).bind(request.actor).bind(action)
    .bind(request_hash).bind(revision).bind(&replacement).execute(&mut *tx).await?;
    sqlx::query(
        "INSERT INTO engine_memory_user_controls(tenant_id,source_id,scope_id,fact_key,value_hash,latest_operation, \
             revision,corrected_value,corrected_at,pinned,deprioritized,forgotten) \
         VALUES($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12) \
         ON CONFLICT (tenant_id,source_id,scope_id,fact_key,value_hash) DO UPDATE SET \
         latest_operation=EXCLUDED.latest_operation,revision=EXCLUDED.revision,corrected_value=EXCLUDED.corrected_value, \
         corrected_at=EXCLUDED.corrected_at,pinned=EXCLUDED.pinned,deprioritized=EXCLUDED.deprioritized,forgotten=EXCLUDED.forgotten",
    )
    .bind(tenant).bind(source).bind(target.scope_id).bind(&target.fact_key).bind(&target.value_hash)
    .bind(request.operation_id).bind(revision).bind(current.corrected_value).bind(current.corrected_at)
    .bind(current.pinned).bind(current.deprioritized).bind(current.forgotten).execute(&mut *tx).await?;
    if current.forgotten {
        withhold_fact_evidence(&mut tx, tenant, source, request.fact_id).await?;
        sqlx::query(
            "UPDATE engine_memory_user_actions SET correction_value=NULL \
             WHERE (tenant_id,source_id,scope_id,fact_key,value_hash)=($1,$2,$3,$4,$5) AND correction_value IS NOT NULL",
        )
        .bind(tenant).bind(source).bind(target.scope_id).bind(&target.fact_key).bind(&target.value_hash)
        .execute(&mut *tx).await?;
    }
    tx.commit().await?;
    Ok(MemoryReviewReceipt {
        operation_id: request.operation_id.to_string(),
        revision,
    })
}

fn normalized_action(
    action: &MemoryReviewAction,
) -> Result<(&'static str, Option<String>), ControlError> {
    Ok(match action {
        MemoryReviewAction::Correct { replacement } => {
            let replacement = replacement.trim();
            if replacement.is_empty()
                || replacement.chars().count() > 2000
                || replacement
                    .chars()
                    .any(|ch| ch.is_control() && !matches!(ch, '\n' | '\t'))
            {
                return Err(ControlError::Invalid(
                    "replacement must contain 1–2000 valid characters".to_owned(),
                ));
            }
            super::memory_facts::reject_secret_material(replacement)
                .map_err(ControlError::Invalid)?;
            ("correct", Some(replacement.to_owned()))
        }
        MemoryReviewAction::ClearCorrection => ("clear_correction", None),
        MemoryReviewAction::Pin => ("pin", None),
        MemoryReviewAction::Unpin => ("unpin", None),
        MemoryReviewAction::Deprioritize => ("deprioritize", None),
        MemoryReviewAction::RestorePriority => ("restore_priority", None),
        MemoryReviewAction::Forget => ("forget", None),
    })
}

fn apply_action(current: &mut Control, action: &MemoryReviewAction, replacement: Option<&str>) {
    match action {
        MemoryReviewAction::Correct { .. } => {
            current.corrected_value = replacement.map(str::to_owned);
            current.corrected_at = Some(Utc::now());
        }
        MemoryReviewAction::ClearCorrection => {
            current.corrected_value = None;
            current.corrected_at = None;
        }
        MemoryReviewAction::Pin => {
            current.pinned = true;
            current.deprioritized = false;
        }
        MemoryReviewAction::Unpin => current.pinned = false,
        MemoryReviewAction::Deprioritize => {
            current.pinned = false;
            current.deprioritized = true;
        }
        MemoryReviewAction::RestorePriority => current.deprioritized = false,
        MemoryReviewAction::Forget => {
            current.forgotten = true;
            current.pinned = false;
            current.corrected_value = None;
            current.corrected_at = None;
        }
    }
}

async fn withhold_fact_evidence(
    tx: &mut Transaction<'_, Postgres>,
    tenant: &str,
    source: &str,
    fact_id: &str,
) -> Result<(), sqlx::Error> {
    let origins = sqlx::query_scalar::<_, String>(
        "WITH RECURSIVE seed(id) AS ( \
             SELECT $3::text UNION SELECT peer.id FROM seed target CROSS JOIN LATERAL ( \
                 SELECT CASE WHEN r.left_fact_id=target.id THEN r.right_fact_id ELSE r.left_fact_id END AS id \
                   FROM engine_memory_dream_effective_decisions r \
                   JOIN engine_memory_dream_scopes s USING (tenant_id,source_id,scope_id) \
                   JOIN engine_memory_fact_projections a ON (a.tenant_id,a.source_id,a.fact_id)= \
                        (r.tenant_id,r.source_id,r.left_fact_id) \
                   JOIN engine_memory_fact_projections b ON (b.tenant_id,b.source_id,b.fact_id)= \
                        (r.tenant_id,r.source_id,r.right_fact_id) \
                  WHERE r.tenant_id=$1 AND r.source_id=$2 AND r.relation='equivalent' \
                    AND s.published_revision IS NOT NULL AND target.id IN (r.left_fact_id,r.right_fact_id) \
                    AND (r.basis='operator' OR CASE WHEN a.scope_kind=b.scope_kind THEN a.source_fact_refs=b.source_fact_refs \
                                 WHEN a.scope_kind='thread' THEN engine_memory_cross_layer_occurrence_link($1,$2,a.fact_id,b.fact_id) \
                                 ELSE engine_memory_cross_layer_occurrence_link($1,$2,b.fact_id,a.fact_id) END) \
                 UNION SELECT b.fact_id FROM engine_memory_dream_current_members a \
                   JOIN engine_memory_dream_current_members b USING (tenant_id,source_id,canonical_id) \
                  WHERE a.tenant_id=$1 AND a.source_id=$2 AND a.fact_id=target.id \
             ) peer \
         ), lineage(kind,id,fact_id,refs) AS ( \
             SELECT f.output_kind,f.output_id,f.fact_id,f.source_refs FROM engine_memory_fact_projections f JOIN seed \
                  ON f.fact_id=seed.id WHERE f.tenant_id=$1 AND f.source_id=$2 \
             UNION SELECT e.input_kind,e.input_id,input.fact_id,input.source_refs FROM engine_memory_derivation_edges e \
                  JOIN lineage l ON (e.output_kind,e.output_id)=(l.kind,l.id) \
                  LEFT JOIN engine_memory_fact_projections input \
                    ON (input.tenant_id,input.source_id,input.fact_id)=(e.tenant_id,e.source_id, \
                      engine_memory_fact_input($1,$2,l.fact_id,e.input_kind,e.input_id)) \
                 WHERE e.tenant_id=$1 AND e.source_id=$2 AND (l.refs IS NULL OR l.refs ? e.input_id) \
         ) SELECT DISTINCT c.record_id FROM lineage l JOIN engine_summary_record_coverage c \
                ON l.kind='thread_summary' AND c.summary_id=l.id \
               WHERE c.tenant_id=$1 AND c.source_id=$2 AND (l.refs IS NULL OR l.refs ? c.record_id)",
    )
    .bind(tenant).bind(source).bind(fact_id).fetch_all(&mut **tx).await?;
    sqlx::query(
        "INSERT INTO engine_memory_withheld_records(tenant_id,source_id,record_id) \
         SELECT $1,$2,id FROM unnest($3::text[]) id ON CONFLICT DO NOTHING",
    )
    .bind(tenant)
    .bind(source)
    .bind(&origins)
    .execute(&mut **tx)
    .await?;
    sqlx::query(
        "SELECT engine_memory_withhold_output($1,$2,seed.kind,seed.id) FROM ( \
             SELECT f.output_kind AS kind,f.output_id AS id FROM engine_memory_fact_projections f \
                 WHERE f.tenant_id=$1 AND f.source_id=$2 AND f.fact_id=$3 \
             UNION SELECT 'thread_summary',c.summary_id FROM engine_summary_record_coverage c \
                 WHERE c.tenant_id=$1 AND c.source_id=$2 AND c.record_id=ANY($4) \
         ) seed",
    )
    .bind(tenant)
    .bind(source)
    .bind(fact_id)
    .bind(&origins)
    .execute(&mut **tx)
    .await?;
    Ok(())
}
