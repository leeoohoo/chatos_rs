// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use std::collections::HashSet;

use chrono::{DateTime, Utc};
use sha2::{Digest, Sha256};
use sqlx::types::Json;
use sqlx::{Postgres, Transaction};

use crate::models::structured_payload::{
    deterministic_fact_id, fact_expiration, occurrence_fact_id, parse_fact_observation,
    validate_envelope_shape, MEMORY_PAYLOAD_SCHEMA,
};
use crate::repositories::generation_commits::GenerationCommit;

const FACT_COLLECTIONS: [&str; 8] = [
    "completed",
    "decisions",
    "open_items",
    "blockers",
    "artifacts",
    "constraints",
    "stable_preferences",
    "uncertainties",
];
const MAX_SEARCHABLE_TEXT_BYTES: usize = 16_384;
const LEXICAL_INDEX_REVISION: i64 = 22;

#[derive(Debug, Clone, sqlx::FromRow)]
pub(crate) struct RelevantMemoryFact {
    pub fact_id: String,
    pub output_kind: String,
    pub output_id: String,
    pub scope_kind: String,
    pub scope_key: String,
    pub project_partition_key: Option<String>,
    pub fact_key: String,
    pub searchable_text: String,
    pub status: String,
    pub canonical_id: Option<String>,
    pub equivalent_ids: Vec<String>,
    pub conflicted: bool,
    pub corrected: bool,
    pub pinned: bool,
    pub deprioritized: bool,
    #[sqlx(json)]
    pub source_refs: Vec<String>,
    #[sqlx(json)]
    pub source_fact_refs: Vec<String>,
    pub fact_value: Option<Json<serde_json::Value>>,
    pub observed_at: Option<DateTime<Utc>>,
    pub expires_at: Option<DateTime<Utc>>,
    pub tool_execution: Option<String>,
    pub created_at: DateTime<Utc>,
    pub lexical_score: f64,
}

pub(crate) struct FactOutputScope<'a> {
    pub output_kind: &'a str,
    pub output_id: &'a str,
    pub scope_kind: &'a str,
    pub scope_key: &'a str,
    pub subject_id: &'a str,
    pub project_partition_key: Option<&'a str>,
}

struct ValidatedFact {
    fact_id: String,
    fact_key: String,
    normalized_value_hash: String,
    searchable_text: String,
    value: serde_json::Value,
    status: String,
    confidence: String,
    observed_at: Option<DateTime<Utc>>,
    expires_at: Option<DateTime<Utc>>,
    source_refs: Vec<String>,
    source_fact_refs: Vec<String>,
    supersedes: Vec<String>,
}

pub(crate) async fn project_payload(
    tx: &mut Transaction<'_, Postgres>,
    generation: &GenerationCommit,
    scope: FactOutputScope<'_>,
    payload_schema: &str,
    payload: &serde_json::Value,
) -> Result<(), String> {
    if payload_schema != MEMORY_PAYLOAD_SCHEMA {
        return Err("generation output payload_schema must be memory_payload_v1".to_string());
    }
    validate_envelope_shape(payload)?;
    validate_scope(payload, &scope)?;
    let input_ids = frozen_input_ids(generation)?;
    let supersession_candidates = frozen_fact_ids(&generation.input_manifest);
    let facts = validate_facts(
        generation,
        payload,
        scope.scope_kind,
        &input_ids,
        &supersession_candidates,
    )?;

    for fact in &facts {
        sqlx::query(
            "INSERT INTO engine_memory_fact_projections(tenant_id,source_id,fact_id,output_kind, \
             output_id,scope_kind,scope_key,project_partition_key,fact_key,normalized_value_hash, \
             searchable_text,status,confidence,observed_at,source_refs,fact_value,source_fact_refs) \
             VALUES($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14,$15,$16,$17)",
        )
        .bind(&generation.tenant_id)
        .bind(&generation.source_id)
        .bind(&fact.fact_id)
        .bind(scope.output_kind)
        .bind(scope.output_id)
        .bind(scope.scope_kind)
        .bind(scope.scope_key)
        .bind(scope.project_partition_key)
        .bind(&fact.fact_key)
        .bind(&fact.normalized_value_hash)
        .bind(&fact.searchable_text)
        .bind(&fact.status)
        .bind(&fact.confidence)
        .bind(fact.observed_at)
        .bind(Json(&fact.source_refs))
        .bind(Json(&fact.value))
        .bind(Json(&fact.source_fact_refs))
        .execute(&mut **tx)
        .await
        .map_err(|error| error.to_string())?;
    }

    record_expirations(tx, generation, &facts).await?;

    for fact in &facts {
        for superseded_fact_id in &fact.supersedes {
            sqlx::query(
                "INSERT INTO engine_memory_fact_supersessions(tenant_id,source_id,newer_fact_id, \
                 superseded_fact_id) VALUES($1,$2,$3,$4)",
            )
            .bind(&generation.tenant_id)
            .bind(&generation.source_id)
            .bind(&fact.fact_id)
            .bind(superseded_fact_id)
            .execute(&mut **tx)
            .await
            .map_err(|error| error.to_string())?;
            let updated = sqlx::query(
                "UPDATE engine_memory_fact_projections SET status='superseded',retired_at=now() \
                 WHERE tenant_id=$1 AND source_id=$2 AND fact_id=$3 \
                 AND status IN ('active','uncertain')",
            )
            .bind(&generation.tenant_id)
            .bind(&generation.source_id)
            .bind(superseded_fact_id)
            .execute(&mut **tx)
            .await
            .map_err(|error| error.to_string())?;
            if updated.rows_affected() != 1 {
                return Err("superseded memory fact is not active".to_string());
            }
        }
    }
    Ok(())
}

async fn record_expirations(
    tx: &mut Transaction<'_, Postgres>,
    generation: &GenerationCommit,
    facts: &[ValidatedFact],
) -> Result<(), String> {
    let input_kind = match generation.generation_kind.as_str() {
        "thread_rollup" | "project_memory" | "agent_memory" => Some("thread_summary"),
        "subject_memory_rollup" => Some("subject_memory"),
        _ => None,
    };
    if input_kind.is_none() && facts.iter().any(|fact| !fact.source_fact_refs.is_empty()) {
        return Err("raw memory facts cannot reference derived source facts".into());
    }
    if input_kind.is_none() && facts.iter().all(|fact| fact.expires_at.is_none()) {
        return Ok(());
    }
    let inputs = facts
        .iter()
        .map(|fact| {
            serde_json::json!({
                "fact_id":fact.fact_id,"expires_at":fact.expires_at,"fact_key":fact.fact_key,
                "value_hash":fact.normalized_value_hash,"observed_at":fact.observed_at,
                "refs":fact.source_refs,"fact_refs":fact.source_fact_refs,
            })
        })
        .collect::<Vec<_>>();
    let ungrounded = sqlx::query_scalar::<_, String>(
        "WITH facts AS ( \
             SELECT * FROM jsonb_to_recordset($3) AS f(fact_id text,expires_at timestamptz, \
                fact_key text,value_hash text,observed_at timestamptz,refs text[],fact_refs text[]) \
         ), protected_documents AS ( \
             SELECT DISTINCT parent.output_id FROM engine_memory_fact_expirations expiry \
             JOIN engine_memory_fact_projections parent USING (tenant_id,source_id,fact_id) \
             WHERE (parent.tenant_id,parent.source_id,parent.output_kind)=($1,$2,$4) \
               AND parent.output_id IN (SELECT unnest(f.refs) FROM facts f) \
             UNION \
             SELECT parent.output_id FROM engine_memory_fact_projections parent \
              WHERE (parent.tenant_id,parent.source_id,parent.output_kind)=($1,$2,$4) \
                AND parent.output_id IN (SELECT unnest(f.refs) FROM facts f) AND parent.status<>'retired' \
              GROUP BY parent.output_id,parent.fact_key,parent.normalized_value_hash HAVING count(*)>1 \
         ), evidence AS ( \
             SELECT f.fact_id,parent.output_id,expiry.expires_at,parent.fact_id=ANY(f.fact_refs) AS explicitly_cited \
               FROM facts f CROSS JOIN LATERAL unnest(f.refs) AS ref(output_id) \
               JOIN protected_documents d ON d.output_id=ref.output_id \
               JOIN engine_memory_fact_projections parent \
                 ON (parent.tenant_id,parent.source_id,parent.output_kind,parent.output_id)=($1,$2,$4,d.output_id) \
                AND (parent.fact_id=ANY(f.fact_refs) OR (parent.fact_key=f.fact_key \
                     AND (parent.normalized_value_hash=f.value_hash OR parent.observed_at=f.observed_at) \
                     AND (parent.observed_at IS NULL OR f.observed_at IS NULL OR parent.observed_at=f.observed_at))) \
               LEFT JOIN engine_memory_fact_expirations expiry \
                 ON (expiry.tenant_id,expiry.source_id,expiry.fact_id)=(parent.tenant_id,parent.source_id,parent.fact_id) \
         ), source_proof AS ( \
             SELECT e.fact_id,e.output_id, \
                    CASE WHEN bool_or(e.explicitly_cited) THEN min(e.expires_at) FILTER (WHERE e.explicitly_cited) \
                         ELSE min(e.expires_at) END AS expires_at \
               FROM evidence e GROUP BY e.fact_id,e.output_id \
             HAVING bool_or(e.explicitly_cited) OR count(*)=1 \
         ), ungrounded AS ( \
             SELECT f.fact_id FROM facts f CROSS JOIN LATERAL unnest(f.refs) AS ref(output_id) \
               JOIN protected_documents d ON d.output_id=ref.output_id \
              WHERE NOT EXISTS(SELECT 1 FROM source_proof e WHERE (e.fact_id,e.output_id)=(f.fact_id,d.output_id)) \
             UNION \
             SELECT f.fact_id FROM facts f CROSS JOIN LATERAL unnest(f.fact_refs) AS ref(fact_id) \
              WHERE NOT EXISTS(SELECT 1 FROM engine_memory_fact_projections parent \
                 WHERE (parent.tenant_id,parent.source_id,parent.output_kind,parent.fact_id)=($1,$2,$4,ref.fact_id) \
                   AND parent.output_id=ANY(f.refs)) \
         ), resolved AS ( \
             SELECT f.fact_id,LEAST(f.expires_at,min(e.expires_at)) AS expires_at \
               FROM facts f LEFT JOIN source_proof e USING (fact_id) \
              GROUP BY f.fact_id,f.expires_at \
         ), inserted AS ( \
             INSERT INTO engine_memory_fact_expirations(tenant_id,source_id,fact_id,expires_at) \
             SELECT $1,$2,fact_id,expires_at FROM resolved WHERE expires_at IS NOT NULL \
               AND NOT EXISTS (SELECT 1 FROM ungrounded) \
         ) SELECT fact_id FROM ungrounded ORDER BY fact_id LIMIT 1",
    )
    .bind(&generation.tenant_id)
    .bind(&generation.source_id)
    .bind(Json(inputs))
    .bind(input_kind)
    .fetch_optional(&mut **tx)
    .await
    .map_err(|error| error.to_string())?;
    if ungrounded.is_some() {
        return Err(
            "derived memory requires fact evidence within its cited documents, including each time-limited source".into(),
        );
    }
    Ok(())
}

pub(crate) async fn retire_output(
    tx: &mut Transaction<'_, Postgres>,
    tenant_id: &str,
    source_id: &str,
    output_kind: &str,
    output_id: &str,
) -> Result<u64, String> {
    sqlx::query(
        "UPDATE engine_memory_fact_projections SET status='retired',retired_at=now() \
         WHERE tenant_id=$1 AND source_id=$2 AND output_kind=$3 AND output_id=$4 \
         AND status IN ('active','uncertain')",
    )
    .bind(tenant_id)
    .bind(source_id)
    .bind(output_kind)
    .bind(output_id)
    .execute(&mut **tx)
    .await
    .map(|result| result.rows_affected())
    .map_err(|error| error.to_string())
}

pub(crate) async fn search_relevant(
    db: &crate::db::Db,
    tenant_id: &str,
    source_id: &str,
    thread_id: &str,
    project_partition_key: &str,
    agent_scope_keys: &[String],
    query_text: &str,
    limit: i64,
) -> Result<Vec<RelevantMemoryFact>, String> {
    let normalized_query = normalize_query(query_text);
    if normalized_query.is_empty() {
        return Ok(Vec::new());
    }
    let patterns = lexical_terms(normalized_query.as_str())
        .into_iter()
        .map(|term| format!("%{term}%"))
        .collect::<Vec<_>>();
    if patterns.is_empty() {
        return Ok(Vec::new());
    }
    // Each ranked fact produces at least one row in the left join. Apply the
    // limit again after the join to preserve the cap if a fact has multiple memberships.
    sqlx::query_as::<_, RelevantMemoryFact>(
        "WITH ranked AS (SELECT fact.tenant_id,fact.source_id,fact.fact_id, \
         fact.output_kind,fact.output_id,fact.scope_kind,fact.scope_key, \
         fact.project_partition_key,fact.fact_key, \
         fact.searchable_text,fact.status,fact.source_refs,fact.source_fact_refs, \
         COALESCE(to_jsonb(fact.corrected_value),fact.fact_value) AS fact_value,fact.observed_at,fact.expires_at,fact.created_at, \
         fact.corrected_value IS NOT NULL AS corrected,fact.user_pinned AS pinned, \
         fact.user_deprioritized AS deprioritized, \
         GREATEST(similarity(fact.searchable_text,$7), \
           COALESCE(similarity(fact.corrected_value,$7),0.0), \
           CASE WHEN fact.searchable_text ILIKE ANY($6) OR fact.corrected_value ILIKE ANY($6) \
           THEN 0.65 ELSE 0.0 END)::float8 AS lexical_score \
         FROM engine_memory_dream_recall_facts fact \
         WHERE fact.tenant_id=$1 AND fact.source_id=$2 \
           AND ((fact.scope_kind='thread' AND fact.scope_key=$3 \
                 AND fact.project_partition_key=$4) \
             OR (fact.scope_kind='project' AND fact.scope_key=$4 \
                 AND fact.project_partition_key=$4) \
             OR (fact.scope_kind='agent' AND fact.scope_key=ANY($5) \
                 AND fact.project_partition_key IS NULL AND (fact.user_pinned OR fact.corrected_value IS NOT NULL \
                   OR engine_memory_agent_experience_ready(fact.tenant_id,fact.source_id,fact.fact_id)))) \
           AND (fact.searchable_text ILIKE ANY($6) OR similarity(fact.searchable_text,$7)>=0.08 \
             OR fact.corrected_value ILIKE ANY($6) OR similarity(fact.corrected_value,$7)>=0.08) \
         ORDER BY lexical_score DESC,fact.created_at DESC,fact.fact_id ASC LIMIT $8), \
         shortlisted AS ( \
           SELECT ranked.*,dream.canonical_id FROM ranked \
           LEFT JOIN LATERAL ( \
               SELECT d.canonical_id FROM engine_memory_dream_current_members d \
                WHERE (d.tenant_id,d.source_id,d.fact_id)=(ranked.tenant_id,ranked.source_id,ranked.fact_id) \
                OFFSET 0 \
           ) dream ON true \
           ORDER BY ranked.lexical_score DESC,ranked.created_at DESC,ranked.fact_id ASC LIMIT $8 \
         ) \
         SELECT shortlist.*,annotation.*, \
           engine_memory_verified_tool_execution(shortlist.tenant_id,shortlist.source_id,shortlist.fact_id) AS tool_execution \
           FROM shortlisted shortlist \
         CROSS JOIN LATERAL engine_memory_recall_annotation(shortlist.tenant_id,shortlist.source_id,shortlist.fact_id) annotation \
         ORDER BY lexical_score DESC,created_at DESC,fact_id",
    )
    .bind(tenant_id)
    .bind(source_id)
    .bind(thread_id)
    .bind(project_partition_key)
    .bind(agent_scope_keys)
    .bind(&patterns)
    .bind(&normalized_query)
    .bind(limit.clamp(1, 200))
    .fetch_all(db)
    .await
    .map_err(|error| error.to_string())
}

pub(crate) async fn search_timeline_keys(
    db: &crate::db::Db,
    tenant: &str,
    source: &str,
    thread: &str,
    partition: &str,
    query: &str,
) -> Result<Vec<(i64, String)>, String> {
    let query = normalize_query(query);
    let patterns = lexical_terms(&query)
        .into_iter()
        .map(|term| format!("%{}%", term.replace('_', "\\_")))
        .collect::<Vec<_>>();
    if patterns.is_empty() {
        return Ok(Vec::new());
    }
    sqlx::query_as(
        "SELECT scope.scope_id,f.fact_key FROM engine_memory_dream_scopes scope \
         JOIN engine_memory_eligible_facts f \
           ON (f.tenant_id,f.source_id,f.scope_kind,f.scope_key,f.project_partition_key)= \
              (scope.tenant_id,scope.source_id,scope.scope_kind,scope.scope_key,scope.project_partition_key) \
         LEFT JOIN engine_memory_user_fact_controls c \
           ON (c.tenant_id,c.source_id,c.fact_id)=(f.tenant_id,f.source_id,f.fact_id) \
         WHERE scope.tenant_id=$1 AND scope.source_id=$2 AND scope.project_partition_key=$4 \
           AND ((scope.scope_kind='thread' AND scope.scope_key=$3) \
             OR (scope.scope_kind='project' AND scope.scope_key=$4)) \
           AND f.fact_value IS NOT NULL AND f.status IN ('active','uncertain','superseded') \
           AND NOT COALESCE(c.forgotten,false) \
           AND (f.searchable_text ILIKE ANY($5) OR c.corrected_value ILIKE ANY($5)) \
         GROUP BY scope.scope_id,f.fact_key \
         ORDER BY max(GREATEST(similarity(f.searchable_text,$6), \
                               COALESCE(similarity(c.corrected_value,$6),0))) DESC, \
                  scope.scope_id,f.fact_key LIMIT 4",
    )
    .bind(tenant).bind(source).bind(thread).bind(partition).bind(patterns).bind(query)
    .fetch_all(db).await.map_err(|error| error.to_string())
}

pub(crate) async fn list_dream_frontier(
    db: &crate::db::Db,
    tenant_id: &str,
    source_id: &str,
    subject_ids: &[String],
) -> Result<Vec<RelevantMemoryFact>, String> {
    sqlx::query_as::<_, RelevantMemoryFact>(
        "WITH scoped_members AS MATERIALIZED ( \
             SELECT s.scope_id,member.fact_id,member.canonical_id \
               FROM engine_memory_dream_scopes s \
               JOIN engine_memory_dream_members member \
                 ON (member.tenant_id,member.source_id,member.scope_id,member.input_revision)= \
                    (s.tenant_id,s.source_id,s.scope_id,s.published_revision) \
               JOIN engine_memory_fact_projections f ON (f.tenant_id,f.source_id,f.fact_id)= \
                                                          (member.tenant_id,member.source_id,member.fact_id) \
               JOIN engine_subject_memories m ON (m.tenant_id,m.source_id,m.id)= \
                                                  (f.tenant_id,f.source_id,f.output_id) \
              WHERE s.tenant_id=$1 AND s.source_id=$2 AND s.scope_key=ANY($3) \
                AND s.published_revision=s.input_revision \
                AND f.output_kind='subject_memory' AND f.fact_value IS NOT NULL \
                AND f.status IN ('active','uncertain') AND m.status='active' AND m.recall_eligible \
                AND m.subject_id=s.scope_key \
                AND ((s.scope_kind='project' AND m.memory_type='project_summary' \
                        AND m.project_partition_key=s.project_partition_key) \
                  OR (s.scope_kind='agent' AND m.memory_type='agent_memory' AND m.generation_profile=$4 \
                        AND engine_memory_agent_experience_ready(f.tenant_id,f.source_id,f.fact_id))) \
         ), candidates AS ( \
            SELECT f.tenant_id,f.source_id,f.fact_id,f.output_kind,f.output_id,f.scope_kind,f.scope_key, \
                   f.project_partition_key,f.fact_key,f.searchable_text,f.status,f.source_refs,f.source_fact_refs, \
                   COALESCE(to_jsonb(f.corrected_value),f.fact_value) AS fact_value, \
                   f.observed_at,f.expires_at,f.created_at,member.canonical_id,f.corrected_value IS NOT NULL AS corrected, \
                   f.user_pinned AS pinned,false AS deprioritized, \
                   row_number() OVER (PARTITION BY member.scope_id,member.canonical_id \
                       ORDER BY f.created_at DESC,f.fact_id) AS evidence_order, \
                   CASE split_part(f.searchable_text,' ',1) \
                       WHEN 'open_items' THEN 1 WHEN 'blockers' THEN 1 \
                       WHEN 'constraints' THEN 2 WHEN 'stable_preferences' THEN 2 \
                       WHEN 'decisions' THEN 3 WHEN 'completed' THEN 4 ELSE 5 END AS priority \
              FROM scoped_members member CROSS JOIN LATERAL ( \
                   SELECT * FROM engine_memory_dream_recall_facts f \
                    WHERE (f.tenant_id,f.source_id,f.fact_id)=($1,$2,member.fact_id) \
                      AND NOT f.user_deprioritized OFFSET 0 \
              ) f \
         ), ranked AS ( \
             SELECT *,row_number() OVER (PARTITION BY scope_kind,scope_key \
                 ORDER BY (status='active') DESC,priority,created_at DESC,fact_id) AS rank \
             FROM candidates WHERE evidence_order=1 \
         ) SELECT ranked.*,annotation.*,0.0::float8 AS lexical_score, \
              engine_memory_verified_tool_execution(ranked.tenant_id,ranked.source_id,ranked.fact_id) AS tool_execution FROM ranked \
            CROSS JOIN LATERAL engine_memory_recall_annotation(ranked.tenant_id,ranked.source_id,ranked.fact_id) annotation \
            WHERE rank<=24 \
           ORDER BY scope_kind DESC,rank,scope_key",
    )
    .bind(tenant_id)
    .bind(source_id)
    .bind(subject_ids)
    .bind(crate::repositories::subject_memory_scopes::AGENT_STABLE_MEMORY_PROFILE)
    .fetch_all(db)
    .await
    .map_err(|error| error.to_string())
}

pub(crate) async fn list_user_preferred(
    db: &crate::db::Db,
    tenant: &str,
    source: &str,
    thread: &str,
    partition: &str,
    agent_subject: &str,
) -> Result<Vec<RelevantMemoryFact>, String> {
    sqlx::query_as(
        "WITH shortlist AS ( \
           SELECT f.tenant_id,f.source_id,f.fact_id,f.output_kind,f.output_id,f.scope_kind,f.scope_key, \
                  f.project_partition_key,f.fact_key,f.searchable_text,f.status,f.source_refs,f.source_fact_refs, \
                  COALESCE(to_jsonb(f.corrected_value),f.fact_value) AS fact_value,f.observed_at,f.expires_at,f.created_at, \
                  d.canonical_id,f.corrected_value IS NOT NULL AS corrected,f.user_pinned AS pinned,f.user_deprioritized AS deprioritized,f.user_changed_at AS changed_at, \
                  0.0::float8 AS lexical_score \
             FROM engine_memory_dream_recall_facts f \
             LEFT JOIN engine_memory_dream_current_members d USING (tenant_id,source_id,fact_id) \
            WHERE f.tenant_id=$1 AND f.source_id=$2 AND NOT f.user_deprioritized \
              AND (f.corrected_value IS NOT NULL OR f.user_pinned) \
              AND ((f.scope_kind='thread' AND f.scope_key=$3 AND f.project_partition_key=$4) \
                OR (f.scope_kind='project' AND f.scope_key=$4 AND f.project_partition_key=$4) \
                OR (f.scope_kind='agent' AND f.scope_key=$5 AND f.project_partition_key IS NULL)) \
            ORDER BY corrected DESC,changed_at DESC,f.fact_id LIMIT 24 \
         ) SELECT shortlist.*,annotation.*,NULL::text AS tool_execution FROM shortlist \
          CROSS JOIN LATERAL engine_memory_recall_annotation(shortlist.tenant_id,shortlist.source_id,shortlist.fact_id) annotation \
          ORDER BY corrected DESC,changed_at DESC,fact_id",
    )
    .bind(tenant).bind(source).bind(thread).bind(partition).bind(agent_subject)
    .fetch_all(db).await.map_err(|error|error.to_string())
}

pub(crate) async fn verify_lexical_index_ready(db: &crate::db::Db) -> Result<(), String> {
    let ready = sqlx::query_scalar::<_, bool>(
        "SELECT EXISTS(SELECT 1 FROM pg_extension WHERE extname='pg_trgm') \
          AND to_regclass('public.engine_memory_fact_projections') IS NOT NULL \
          AND EXISTS(SELECT 1 FROM pg_index WHERE indexrelid= \
              to_regclass('public.engine_memory_fact_search_trgm_idx') AND indisvalid AND indisready) \
          AND EXISTS(SELECT 1 FROM _sqlx_migrations WHERE version=$1 AND success)",
    )
    .bind(LEXICAL_INDEX_REVISION)
    .fetch_one(db)
    .await
    .map_err(|error| error.to_string())?;
    if !ready {
        return Err("memory lexical index revision 22 is not ready".to_string());
    }
    Ok(())
}

pub(crate) async fn verify_memory_pipeline_ready(db: &crate::db::Db) -> Result<(), String> {
    verify_lexical_index_ready(db).await?;
    let ready = sqlx::query_scalar::<_, bool>(
        "SELECT (SELECT COUNT(*)=7 FROM _sqlx_migrations \
                  WHERE version BETWEEN 16 AND 22 AND success) \
          AND to_regclass('public.engine_generation_commits') IS NOT NULL \
          AND to_regclass('public.engine_summary_record_coverage') IS NOT NULL \
          AND to_regclass('public.engine_memory_derivation_edges') IS NOT NULL \
          AND to_regclass('public.engine_runtime_context_assertion_replays') IS NOT NULL \
          AND EXISTS(SELECT 1 FROM information_schema.columns \
                     WHERE table_schema='public' AND table_name='engine_summaries' \
                       AND column_name='structured_payload') \
          AND EXISTS(SELECT 1 FROM information_schema.columns \
                     WHERE table_schema='public' AND table_name='engine_subject_memories' \
                       AND column_name='structured_payload') \
          AND EXISTS(SELECT 1 FROM pg_trigger \
                     WHERE tgname='engine_memory_fact_output_exists' AND NOT tgisinternal) \
          AND EXISTS(SELECT 1 FROM pg_trigger \
                     WHERE tgname='engine_memory_fact_supersession_validate' AND NOT tgisinternal)",
    )
    .fetch_one(db)
    .await
    .map_err(|error| error.to_string())?;
    if !ready {
        return Err(
            "Memory Engine generation, assertion, structured payload, fact projection, or lexical pipeline is not ready"
                .to_string(),
        );
    }
    Ok(())
}

fn validate_scope(
    payload: &serde_json::Value,
    expected: &FactOutputScope<'_>,
) -> Result<(), String> {
    let scope = payload
        .get("scope")
        .and_then(serde_json::Value::as_object)
        .ok_or_else(|| "memory payload scope must be an object".to_string())?;
    if scope.get("kind").and_then(serde_json::Value::as_str) != Some(expected.scope_kind)
        || scope.get("subject_id").and_then(serde_json::Value::as_str) != Some(expected.subject_id)
    {
        return Err("memory payload scope does not match generation output".to_string());
    }
    let project_partition_key = scope
        .get("project_partition_key")
        .and_then(serde_json::Value::as_str);
    if project_partition_key != expected.project_partition_key {
        return Err(
            "memory payload project partition does not match generation output".to_string(),
        );
    }
    match expected.scope_kind {
        "thread" if expected.scope_key.trim().is_empty() => {
            Err("thread memory payload scope key is empty".to_string())
        }
        "project" if !expected.scope_key.starts_with("project:") => {
            Err("project memory payload scope key is invalid".to_string())
        }
        "agent" if expected.project_partition_key.is_some() => {
            Err("agent memory payload cannot have a project partition".to_string())
        }
        "thread" | "project" | "agent" => Ok(()),
        _ => Err("memory payload scope kind is unsupported".to_string()),
    }
}

fn validate_facts(
    generation: &GenerationCommit,
    payload: &serde_json::Value,
    scope_kind: &str,
    input_ids: &HashSet<String>,
    supersession_candidates: &HashSet<String>,
) -> Result<Vec<ValidatedFact>, String> {
    let mut result = Vec::new();
    let mut seen_ids = HashSet::new();
    let mut seen_values = HashSet::new();
    for collection in FACT_COLLECTIONS {
        let facts = payload
            .get(collection)
            .and_then(serde_json::Value::as_array)
            .ok_or_else(|| format!("memory payload {collection} must be an array"))?;
        for fact in facts {
            let object = fact
                .as_object()
                .ok_or_else(|| format!("memory payload {collection} fact must be an object"))?;
            let fact_key = required_text(object.get("fact_key"), "fact_key")?;
            if !valid_fact_key(fact_key) {
                return Err("memory fact_key has invalid characters".to_string());
            }
            let value = object
                .get("value")
                .filter(|value| !value.is_null())
                .ok_or_else(|| "memory fact value is missing".to_string())?;
            let mut source_refs = required_string_array(object.get("source_refs"), "source_refs")?;
            let mut source_fact_refs = object
                .get("source_fact_refs")
                .map(|refs| required_string_array(Some(refs), "source_fact_refs"))
                .transpose()?
                .unwrap_or_default();
            if source_refs.is_empty() || source_refs.iter().any(|value| !input_ids.contains(value))
            {
                return Err(
                    "memory fact source_refs are outside the frozen input manifest".to_string(),
                );
            }
            let observed_at = parse_fact_observation(object.get("observed_at"))?;
            let legacy_id = deterministic_fact_id(
                &generation.generation_id,
                collection,
                fact_key,
                value,
                &source_refs,
            )?;
            let occurrence_id = occurrence_fact_id(
                &generation.generation_id,
                collection,
                fact_key,
                value,
                &source_refs,
                &source_fact_refs,
                observed_at,
            )?;
            let expected_id = required_text(object.get("fact_id"), "fact_id")?;
            if expected_id != occurrence_id && expected_id != legacy_id {
                return Err("memory fact_id is not the deterministic server id".to_string());
            }
            if !seen_ids.insert(expected_id) {
                return Err("memory payload contains a duplicate fact_id".to_string());
            }
            let normalized = normalize_value(value)?;
            let normalized_value_hash = versioned_hash(normalized.as_bytes());
            source_refs.sort_unstable();
            source_fact_refs.sort_unstable();
            if !seen_values.insert((
                fact_key,
                normalized_value_hash.clone(),
                observed_at,
                source_refs.clone(),
                source_fact_refs.clone(),
            )) {
                return Err("memory payload contains an exact duplicate fact".to_string());
            }
            let searchable_text = format!("{collection} {fact_key} {normalized}");
            reject_secret_material(searchable_text.as_str())?;
            if searchable_text.len() > MAX_SEARCHABLE_TEXT_BYTES {
                return Err("memory fact searchable text exceeds 16384 bytes".to_string());
            }
            let status = required_text(object.get("status"), "status")?;
            if !matches!(status, "active" | "superseded" | "uncertain") {
                return Err("memory fact status is invalid".to_string());
            }
            let confidence = required_text(object.get("confidence"), "confidence")?;
            if !matches!(
                confidence,
                "explicit_user" | "tool_evidence" | "model_inference" | "uncertain"
            ) {
                return Err("memory fact confidence is invalid".to_string());
            }
            let supersedes = required_string_array(object.get("supersedes"), "supersedes")?;
            if supersedes.iter().any(|candidate| {
                candidate == expected_id || !supersession_candidates.contains(candidate)
            }) {
                return Err("memory fact supersedes is outside the frozen candidates".to_string());
            }
            let expires_at = fact_expiration(
                object.get("expires_at"),
                object
                    .get("observed_at")
                    .and_then(serde_json::Value::as_str),
                collection,
                scope_kind,
            )?;
            result.push(ValidatedFact {
                fact_id: expected_id.to_owned(),
                fact_key: fact_key.to_string(),
                normalized_value_hash,
                searchable_text,
                value: value.clone(),
                status: status.to_string(),
                confidence: confidence.to_string(),
                observed_at,
                expires_at,
                source_refs,
                source_fact_refs,
                supersedes,
            });
        }
    }
    if result.is_empty() {
        return Err("memory payload must contain at least one fact".to_string());
    }
    Ok(result)
}

fn frozen_input_ids(generation: &GenerationCommit) -> Result<HashSet<String>, String> {
    let inputs = generation
        .input_manifest
        .get("inputs")
        .and_then(serde_json::Value::as_array)
        .ok_or_else(|| "generation input manifest has no inputs".to_string())?;
    let ids = inputs
        .iter()
        .map(|input| {
            input
                .get("id")
                .and_then(serde_json::Value::as_str)
                .map(str::to_string)
                .ok_or_else(|| "generation input manifest contains an invalid id".to_string())
        })
        .collect::<Result<HashSet<_>, _>>()?;
    if ids.len() != inputs.len() || ids.is_empty() {
        return Err("generation input manifest ids must be unique and non-empty".to_string());
    }
    Ok(ids)
}

fn frozen_fact_ids(value: &serde_json::Value) -> HashSet<String> {
    fn visit(value: &serde_json::Value, result: &mut HashSet<String>) {
        match value {
            serde_json::Value::Object(object) => {
                if let Some(fact_id) = object.get("fact_id").and_then(serde_json::Value::as_str) {
                    result.insert(fact_id.to_string());
                }
                for value in object.values() {
                    visit(value, result);
                }
            }
            serde_json::Value::Array(values) => {
                for value in values {
                    visit(value, result);
                }
            }
            _ => {}
        }
    }
    let mut result = HashSet::new();
    visit(value, &mut result);
    result
}

fn required_text<'a>(value: Option<&'a serde_json::Value>, name: &str) -> Result<&'a str, String> {
    value
        .and_then(serde_json::Value::as_str)
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .ok_or_else(|| format!("memory fact {name} is missing"))
}

fn required_string_array(
    value: Option<&serde_json::Value>,
    name: &str,
) -> Result<Vec<String>, String> {
    let values = value
        .and_then(serde_json::Value::as_array)
        .ok_or_else(|| format!("memory fact {name} must be an array"))?;
    let result = values
        .iter()
        .map(|value| {
            value
                .as_str()
                .map(str::trim)
                .filter(|value| !value.is_empty())
                .map(str::to_string)
                .ok_or_else(|| format!("memory fact {name} contains an invalid id"))
        })
        .collect::<Result<Vec<_>, _>>()?;
    let unique = result.iter().collect::<HashSet<_>>();
    if unique.len() != result.len() {
        return Err(format!("memory fact {name} contains duplicate ids"));
    }
    Ok(result)
}

fn valid_fact_key(value: &str) -> bool {
    value.len() <= 256
        && value.bytes().all(|byte| {
            byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'_' | b'-' | b':' | b'/')
        })
}

fn normalize_value(value: &serde_json::Value) -> Result<String, String> {
    let raw = match value {
        serde_json::Value::String(value) => value.clone(),
        value => serde_json::to_string(value).map_err(|error| error.to_string())?,
    };
    Ok(raw
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .to_lowercase())
}

fn normalize_query(value: &str) -> String {
    value
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .to_lowercase()
}

fn lexical_terms(value: &str) -> Vec<String> {
    let mut terms = Vec::new();
    let mut ascii = String::new();
    let mut cjk = Vec::new();
    let flush_ascii = |ascii: &mut String, terms: &mut Vec<String>| {
        if ascii.chars().count() >= 2 {
            terms.push(std::mem::take(ascii));
        } else {
            ascii.clear();
        }
    };
    for character in value.chars() {
        if character.is_ascii_alphanumeric() || matches!(character, '_' | '-' | '.' | '/') {
            ascii.push(character);
            if !cjk.is_empty() {
                append_cjk_terms(&mut terms, &mut cjk);
            }
        } else if is_cjk(character) {
            flush_ascii(&mut ascii, &mut terms);
            cjk.push(character);
        } else {
            flush_ascii(&mut ascii, &mut terms);
            append_cjk_terms(&mut terms, &mut cjk);
        }
    }
    flush_ascii(&mut ascii, &mut terms);
    append_cjk_terms(&mut terms, &mut cjk);
    terms.sort();
    terms.dedup();
    terms
}

fn append_cjk_terms(terms: &mut Vec<String>, cjk: &mut Vec<char>) {
    if cjk.len() == 1 {
        terms.push(cjk[0].to_string());
    } else {
        terms.extend(cjk.windows(2).map(|pair| pair.iter().collect::<String>()));
    }
    cjk.clear();
}

fn is_cjk(character: char) -> bool {
    matches!(
        character as u32,
        0x3400..=0x4DBF | 0x4E00..=0x9FFF | 0xF900..=0xFAFF
    )
}

fn versioned_hash(value: &[u8]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(b"memory-fact-normalization-v1\0");
    hasher.update(value);
    format!("sha256-v1:{}", hex::encode(hasher.finalize()))
}

pub(crate) fn reject_secret_material(value: &str) -> Result<(), String> {
    let normalized = value.to_ascii_lowercase();
    let forbidden = [
        "authorization: bearer ",
        "-----begin private key-----",
        "-----begin rsa private key-----",
        "x-amz-signature=",
        "api_key=",
        "apikey=",
        "access_token=",
        "refresh_token=",
        "password=",
        "passwd=",
        "secret=",
    ];
    if forbidden.iter().any(|pattern| normalized.contains(pattern)) {
        return Err("memory fact searchable text contains secret material".to_string());
    }
    Ok(())
}
