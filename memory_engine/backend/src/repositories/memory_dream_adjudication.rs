// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use sqlx::types::Json;
use sqlx::{FromRow, Postgres, Transaction};
use uuid::Uuid;

use crate::db::Db;
use crate::models::FinishEngineJobRunRequest;
use crate::repositories::derived_events::DerivedEventOutbox;
use crate::repositories::generation_commits::{self, GenerationCommit};

pub(crate) const POLICY_REVISION: &str = "dream-relations-v2";

#[derive(FromRow)]
pub(crate) struct AdjudicationLease {
    pub tenant_id: String,
    pub source_id: String,
    pub scope_id: i64,
    pub scope_kind: String,
    pub scope_key: String,
    pub partition: Option<String>,
    pub input_revision: i64,
    token: Uuid,
}

#[derive(Debug, Deserialize, Serialize)]
pub(crate) struct Observation {
    pub id: String,
    pub output_id: String,
    pub key: String,
    pub collection: String,
    pub text: String,
    pub confidence: String,
    pub origin_refs: Vec<String>,
    pub at: Option<DateTime<Utc>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_at: Option<DateTime<Utc>>,
    pub refs: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub source_fact_refs: Vec<String>,
}

#[derive(Debug, Serialize)]
#[cfg_attr(test, derive(Deserialize))]
pub(crate) struct Pair {
    pub left: Observation,
    pub right: Observation,
    pub cross_layer: bool,
    pub source_occurrence_unique: Option<bool>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Relation {
    Equivalent,
    LeftSuperseded,
    RightSuperseded,
    Conflict,
    Distinct,
    Review,
}

pub(crate) async fn record_inference_request(
    db: &Db,
    job_id: &str,
    provider: &str,
    model: &str,
) -> Result<(), sqlx::Error> {
    sqlx::query(
        "INSERT INTO engine_memory_dream_inference(job_run_id,provider,model_id) VALUES($1,$2,$3)",
    )
    .bind(job_id)
    .bind(provider)
    .bind(model)
    .execute(db)
    .await?;
    Ok(())
}

pub(crate) async fn record_inference_usage(
    db: &Db,
    job_id: &str,
    usage: chatos_ai_runtime::UsageSnapshot,
) -> Result<(), sqlx::Error> {
    sqlx::query("UPDATE engine_memory_dream_inference SET input_tokens=$2,cached_tokens=$3,output_tokens=$4 WHERE job_run_id=$1")
        .bind(job_id)
        .bind(usage.input_tokens)
        .bind(usage.cached_tokens)
        .bind(usage.output_tokens)
        .execute(db)
        .await?;
    Ok(())
}

impl Relation {
    fn stored(self, pair: &Pair) -> (&'static str, Option<&str>) {
        match self {
            Self::Equivalent => ("equivalent", None),
            Self::LeftSuperseded => ("state_change", Some(&pair.left.id)),
            Self::RightSuperseded => ("state_change", Some(&pair.right.id)),
            Self::Conflict => ("conflict", None),
            Self::Distinct => ("distinct", None),
            Self::Review => ("review", None),
        }
    }
}

pub(crate) async fn enqueue(
    tx: &mut Transaction<'_, Postgres>,
    scope_id: i64,
    input_revision: i64,
) -> Result<(), sqlx::Error> {
    sqlx::query(
        "INSERT INTO engine_derived_event_outbox(tenant_id,source_id,event_id,event_kind,aggregate_kind, \
                                                 aggregate_id,project_partition_key,dispatch_version,payload) \
         SELECT tenant_id,source_id,'mevt_'||gen_random_uuid(),'memory_dream_adjudication_requested', \
                'dream_scope',scope_id::text,NULLIF(project_partition_key,''),$2, \
                jsonb_build_object('schema_version','memory_derived_event_v1') \
           FROM engine_memory_dream_scopes WHERE scope_id=$1 \
         ON CONFLICT(tenant_id,source_id,event_kind,aggregate_kind,aggregate_id,dispatch_version) DO NOTHING",
    )
    .bind(scope_id)
    .bind(input_revision)
    .execute(&mut **tx)
    .await?;
    Ok(())
}

pub(crate) async fn mark_ready(
    tx: &mut Transaction<'_, Postgres>,
    event: &DerivedEventOutbox,
) -> Result<(), String> {
    let scope_id = event
        .aggregate_id
        .parse::<i64>()
        .map_err(|_| "invalid dream scope ID")?;
    let changed = sqlx::query(
        "UPDATE engine_memory_dream_versions v SET adjudication_status='ready',adjudication_after=now() \
          FROM engine_memory_dream_scopes s \
         WHERE (s.tenant_id,s.source_id,s.scope_id)=(v.tenant_id,v.source_id,v.scope_id) \
           AND (v.tenant_id,v.source_id,v.scope_id,v.input_revision)=($1,$2,$3,$4) \
           AND NULLIF(s.project_partition_key,'') IS NOT DISTINCT FROM $5 \
           AND v.adjudication_status='pending'",
    )
    .bind(&event.tenant_id)
    .bind(&event.source_id)
    .bind(scope_id)
    .bind(event.dispatch_version)
    .bind(&event.project_partition_key)
    .execute(&mut **tx)
    .await
    .map_err(|error| error.to_string())?;
    if changed.rows_affected() == 0 {
        let exists = sqlx::query_scalar::<_, bool>(
            "SELECT EXISTS (SELECT 1 FROM engine_memory_dream_versions v \
              JOIN engine_memory_dream_scopes s USING (tenant_id,source_id,scope_id) \
              WHERE (v.tenant_id,v.source_id,v.scope_id,v.input_revision)=($1,$2,$3,$4) \
                AND NULLIF(s.project_partition_key,'') IS NOT DISTINCT FROM $5)",
        )
        .bind(&event.tenant_id)
        .bind(&event.source_id)
        .bind(scope_id)
        .bind(event.dispatch_version)
        .bind(&event.project_partition_key)
        .fetch_one(&mut **tx)
        .await
        .map_err(|error| error.to_string())?;
        if !exists {
            return Err("dream adjudication event is missing its scoped version".to_owned());
        }
    }
    Ok(())
}

pub(crate) async fn claim(db: &Db) -> Result<Option<AdjudicationLease>, sqlx::Error> {
    sqlx::query(
        "UPDATE engine_memory_dream_versions SET adjudication_status='failed',adjudication_token=NULL \
          WHERE adjudication_status='running' AND adjudication_attempt>=5 AND adjudication_after<=now()",
    )
    .execute(db).await?;
    claim_in_scope(db, None).await
}

pub(crate) async fn still_current(db: &Db, lease: &AdjudicationLease) -> Result<bool, sqlx::Error> {
    sqlx::query_scalar(
        "SELECT EXISTS(SELECT 1 FROM engine_memory_dream_versions v \
          JOIN engine_memory_dream_scopes s USING (tenant_id,source_id,scope_id) \
         WHERE s.scope_id=$1 AND v.input_revision=$2 AND v.adjudication_token=$3 \
           AND v.input_revision=s.input_revision AND v.input_revision=s.published_revision \
           AND v.adjudication_after>now() AND NOT s.paused)",
    )
    .bind(lease.scope_id)
    .bind(lease.input_revision)
    .bind(lease.token)
    .fetch_one(db)
    .await
}

pub(super) async fn claim_in_scope(
    db: &Db,
    scope_id: Option<i64>,
) -> Result<Option<AdjudicationLease>, sqlx::Error> {
    sqlx::query_as(
        "WITH picked AS ( \
             SELECT s.tenant_id,s.source_id,s.scope_id,s.scope_kind,s.scope_key, \
                    NULLIF(s.project_partition_key,'') AS partition,v.input_revision \
               FROM engine_memory_dream_versions v \
               JOIN engine_memory_dream_scopes s USING (tenant_id,source_id,scope_id) \
              WHERE v.input_revision=s.published_revision AND v.input_revision=s.input_revision \
                AND NOT s.paused AND v.adjudication_status IN ('ready','running') \
                AND ($2::bigint IS NULL OR v.scope_id=$2) \
                AND v.adjudication_after<=now() \
              ORDER BY v.adjudication_after,v.scope_id FOR UPDATE OF v SKIP LOCKED LIMIT 1 \
         ) UPDATE engine_memory_dream_versions v \
               SET adjudication_status='running',adjudication_token=$1, \
                   adjudication_attempt=adjudication_attempt+1, \
                   adjudication_after=now()+interval '90 seconds' \
              FROM picked p WHERE (v.tenant_id,v.source_id,v.scope_id,v.input_revision)= \
                                  (p.tenant_id,p.source_id,p.scope_id,p.input_revision) \
         RETURNING p.*,v.adjudication_token AS token",
    )
    .bind(Uuid::new_v4())
    .bind(scope_id)
    .fetch_optional(db)
    .await
}

pub(crate) async fn candidates(
    db: &Db,
    lease: &AdjudicationLease,
) -> Result<Vec<Pair>, sqlx::Error> {
    let mut tx = db.begin().await?;
    sqlx::query("SET LOCAL statement_timeout='8s'")
        .execute(&mut *tx)
        .await?;
    let rows = sqlx::query_as::<_, (Json<Observation>, Json<Observation>, bool, Option<bool>)>(
        include_str!("memory_dream_candidates.sql"),
    )
    .bind(&lease.tenant_id)
    .bind(&lease.source_id)
    .bind(lease.scope_id)
    .bind(lease.input_revision)
    .bind(POLICY_REVISION)
    .fetch_all(&mut *tx)
    .await?;
    tx.commit().await?;
    Ok(rows
        .into_iter()
        .map(
            |(left, right, cross_layer, source_occurrence_unique)| Pair {
                left: left.0,
                right: right.0,
                cross_layer,
                source_occurrence_unique,
            },
        )
        .collect())
}

pub(crate) async fn publish(
    db: &Db,
    lease: &AdjudicationLease,
    generation: &GenerationCommit,
    decisions: &[(Pair, Relation)],
) -> Result<bool, String> {
    let mut tx = db.begin().await.map_err(db_error)?;
    sqlx::query("SET LOCAL lock_timeout='2s'")
        .execute(&mut *tx)
        .await
        .map_err(db_error)?;
    let mut ids = decisions
        .iter()
        .flat_map(|(p, _)| [&p.left.id, &p.right.id])
        .collect::<Vec<_>>();
    ids.sort_unstable();
    ids.dedup();
    // Match the lifecycle writer's lock order: fact rows before their scope.
    let locked = sqlx::query_scalar::<_, String>(
        "SELECT fact_id FROM engine_memory_fact_projections \
          WHERE tenant_id=$1 AND source_id=$2 AND fact_id=ANY($3) AND status='active' \
          ORDER BY fact_id FOR SHARE",
    )
    .bind(&lease.tenant_id)
    .bind(&lease.source_id)
    .bind(ids.iter().map(|id| id.as_str()).collect::<Vec<_>>())
    .fetch_all(&mut *tx)
    .await
    .map_err(db_error)?;
    if locked.len() != ids.len() {
        return Ok(false);
    }
    let eligible=sqlx::query_scalar::<_,i64>(
        "SELECT count(*) FROM engine_memory_eligible_facts f WHERE f.tenant_id=$1 AND f.source_id=$2 \
          AND f.fact_id=ANY($3) AND NOT EXISTS(SELECT 1 FROM engine_memory_fact_expirations expiry \
            WHERE (expiry.tenant_id,expiry.source_id,expiry.fact_id)=(f.tenant_id,f.source_id,f.fact_id) \
              AND expiry.expires_at<=now()) AND NOT EXISTS(SELECT 1 FROM engine_memory_user_fact_controls c \
            WHERE (c.tenant_id,c.source_id,c.fact_id)=(f.tenant_id,f.source_id,f.fact_id) \
              AND (c.forgotten OR c.corrected_value IS NOT NULL))",
    ).bind(&lease.tenant_id).bind(&lease.source_id)
     .bind(ids.iter().map(|id|id.as_str()).collect::<Vec<_>>())
     .fetch_one(&mut *tx).await.map_err(db_error)?;
    if eligible != ids.len() as i64 {
        return Ok(false);
    }
    let owned = sqlx::query_scalar::<_, i64>(
        "SELECT s.scope_id FROM engine_memory_dream_versions v \
         JOIN engine_memory_dream_scopes s USING (tenant_id,source_id,scope_id) \
         WHERE s.scope_id=$1 AND v.input_revision=$2 AND v.adjudication_token=$3 \
           AND v.input_revision=s.input_revision AND v.input_revision=s.published_revision \
           AND v.adjudication_after>now() AND NOT s.paused FOR UPDATE OF s,v",
    )
    .bind(lease.scope_id)
    .bind(lease.input_revision)
    .bind(lease.token)
    .fetch_optional(&mut *tx)
    .await
    .map_err(db_error)?;
    if owned.is_none() {
        return Ok(false);
    }
    sqlx::query(
        "INSERT INTO engine_memory_dream_judgments(tenant_id,source_id,generation_id,scope_id,input_revision,pair_count) \
         VALUES($1,$2,$3,$4,$5,$6)",
    )
    .bind(&lease.tenant_id).bind(&lease.source_id).bind(&generation.generation_id)
    .bind(lease.scope_id).bind(lease.input_revision).bind(decisions.len() as i32)
    .execute(&mut *tx).await.map_err(db_error)?;
    let decision_revision = format!("{POLICY_REVISION}:{}", lease.input_revision);
    for (pair, relation) in decisions {
        let (kind, from) = relation.stored(pair);
        sqlx::query(
            "INSERT INTO engine_memory_dream_relations(tenant_id,source_id,scope_id,left_fact_id,right_fact_id, \
                                                      relation,policy_revision,basis,from_fact_id,generation_id) \
             VALUES($1,$2,$3,$4,$5,$6,$7,'model',$8,$9) ON CONFLICT DO NOTHING",
        )
        .bind(&lease.tenant_id).bind(&lease.source_id).bind(lease.scope_id).bind(&pair.left.id).bind(&pair.right.id)
        .bind(kind).bind(&decision_revision).bind(from).bind(&generation.generation_id)
        .execute(&mut *tx).await.map_err(db_error)?;
    }
    if !generation_commits::commit_generation(
        &mut tx,
        generation,
        "dream_judgment",
        &generation.generation_id,
    )
    .await?
    {
        return Ok(false);
    }
    let applied = decisions
        .iter()
        .filter(|(_, relation)| {
            matches!(
                relation,
                Relation::Equivalent
                    | Relation::Conflict
                    | Relation::LeftSuperseded
                    | Relation::RightSuperseded
            )
        })
        .count();
    let count = decisions.len() as i64;
    let job = crate::repositories::control_plane::finish_job_run_in_tx(
        &mut tx, &generation.job_run_id,
        FinishEngineJobRunRequest {
            status: "done".to_owned(),
            input_count: count,
            output_count: count,
            processed_count: count,
            success_count: count,
            error_count: 0,
            metadata: Some(serde_json::json!({
                "scope_id":lease.scope_id,"input_revision":lease.input_revision,"applied_relations":applied
            })),
            error_message: None,
        },
    ).await?;
    if job.is_none_or(|job| job.status != "done") {
        return Ok(false);
    }
    sqlx::query(
        "UPDATE engine_memory_dream_versions SET adjudication_status='ready',adjudication_token=NULL, \
           adjudication_after=now(),adjudication_attempt=0 WHERE scope_id=$1 AND input_revision=$2",
    )
    .bind(lease.scope_id).bind(lease.input_revision)
    .execute(&mut *tx).await.map_err(db_error)?;
    tx.commit().await.map_err(db_error)?;
    Ok(true)
}

pub(crate) async fn release(
    db: &Db,
    lease: &AdjudicationLease,
    exhausted: bool,
) -> Result<(), sqlx::Error> {
    sqlx::query(
        "UPDATE engine_memory_dream_versions SET adjudication_token=NULL, \
                adjudication_status=CASE WHEN $4 THEN 'done' WHEN adjudication_attempt>=5 THEN 'failed' ELSE 'ready' END, \
                adjudication_after=now()+make_interval(secs=>LEAST(300,10*(1<<LEAST(adjudication_attempt,5)))) \
          WHERE scope_id=$1 AND input_revision=$2 AND adjudication_token=$3",
    )
    .bind(lease.scope_id).bind(lease.input_revision).bind(lease.token).bind(exhausted)
    .execute(db).await?;
    Ok(())
}

fn db_error(error: sqlx::Error) -> String {
    error.to_string()
}

pub(crate) async fn fence_erased_evidence(
    tx: &mut Transaction<'_, Postgres>,
    tenant: &str,
    source: &str,
    summaries: &[String],
    memories: &[String],
) -> Result<Vec<(String, String)>, sqlx::Error> {
    let facts = sqlx::query_scalar::<_, String>(
        "SELECT fact_id FROM engine_memory_fact_projections WHERE tenant_id=$1 AND source_id=$2 \
           AND ((output_kind='thread_summary' AND output_id=ANY($3)) \
             OR (output_kind='subject_memory' AND output_id=ANY($4))) ORDER BY fact_id FOR UPDATE",
    )
    .bind(tenant)
    .bind(source)
    .bind(summaries)
    .bind(memories)
    .fetch_all(&mut **tx)
    .await?;
    if facts.is_empty() {
        return Ok(Vec::new());
    }
    sqlx::query(
        "UPDATE engine_reliability_operator_actions \
            SET object_id='erased',reason='evidence erased', \
                before_state='{\"evidence_erased\":true}'::jsonb,after_state='{}'::jsonb \
          WHERE tenant_id=$1 AND source_id=$2 AND object_kind='dream_pair' \
            AND ((before_state->>'left_fact_id')=ANY($3) OR (before_state->>'right_fact_id')=ANY($3))",
    )
    .bind(tenant)
    .bind(source)
    .bind(&facts)
    .execute(&mut **tx)
    .await?;
    let generations = sqlx::query_as::<_, (String, String)>(
        "SELECT generation_id,job_run_id FROM engine_generation_commits g \
          WHERE g.tenant_id=$1 AND g.source_id=$2 AND EXISTS ( \
            SELECT 1 FROM engine_memory_dream_generation_evidence evidence \
             WHERE (evidence.tenant_id,evidence.source_id,evidence.generation_id)= \
                   (g.tenant_id,g.source_id,g.generation_id) AND evidence.fact_id=ANY($3)) \
          ORDER BY g.generation_id FOR UPDATE",
    )
    .bind(tenant)
    .bind(source)
    .bind(&facts)
    .fetch_all(&mut **tx)
    .await?;
    let ids: Vec<&str> = generations.iter().map(|(id, _)| id.as_str()).collect();
    sqlx::query(
        "UPDATE engine_memory_dream_versions v SET adjudication_status='ready', \
                adjudication_token=NULL,adjudication_attempt=0,adjudication_after=now() \
          WHERE v.tenant_id=$1 AND v.source_id=$2 AND EXISTS ( \
                SELECT 1 FROM engine_memory_dream_judgments j WHERE \
                   (j.tenant_id,j.source_id,j.scope_id,j.input_revision)= \
                   (v.tenant_id,v.source_id,v.scope_id,v.input_revision) AND j.generation_id=ANY($3))",
    )
    .bind(tenant).bind(source).bind(ids)
    .execute(&mut **tx).await?;
    Ok(generations)
}
