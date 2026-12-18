// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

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
