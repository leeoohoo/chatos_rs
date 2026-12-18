// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use chrono::{DateTime, Utc};
use serde::Serialize;
use serde_json::Value;
use sqlx::{types::Json, FromRow};

use crate::db::Db;

#[derive(FromRow, Serialize)]
pub(crate) struct TimelineObservation {
    pub fact_id: String,
    pub fact_key: String,
    pub value: Json<Value>,
    pub observed_at: Option<DateTime<Utc>>,
    pub expires_at: Option<DateTime<Utc>>,
    pub recorded_at: DateTime<Utc>,
    pub confidence: String,
    pub state: String,
    pub replaces: Vec<String>,
    pub conflicts_with: Vec<String>,
    pub equivalent_to: Vec<String>,
    pub source_refs: Vec<String>,
    pub revision: i64,
    pub corrected: bool,
    pub pinned: bool,
    pub deprioritized: bool,
}

pub(crate) struct TimelineScope<'a> {
    pub tenant: &'a str,
    pub source: &'a str,
    pub id: i64,
    pub fact_key: Option<&'a str>,
    pub as_of: Option<DateTime<Utc>>,
    pub limit: i64,
}

pub(crate) async fn timeline(
    db: &Db,
    scope: TimelineScope<'_>,
) -> Result<Vec<TimelineObservation>, sqlx::Error> {
    sqlx::query_as(
        "WITH requested AS ( \
            SELECT scope_kind,scope_key,project_partition_key \
              FROM engine_memory_dream_scopes WHERE tenant_id=$1 AND source_id=$2 AND scope_id=$3 \
         ), facts AS MATERIALIZED ( \
            SELECT f.*,expiry.expires_at,COALESCE(control.revision,0) AS revision, \
                   CASE WHEN $5::timestamptz IS NULL THEN COALESCE(control.pinned,false) \
                        ELSE COALESCE(history_pin.action='pin',false) END AS pinned, \
                   COALESCE(control.deprioritized,false) AS deprioritized, \
                   CASE WHEN $5::timestamptz IS NULL THEN control.corrected_value ELSE history.correction_value END AS correction \
              FROM requested s JOIN engine_memory_eligible_facts f \
              ON f.scope_kind=s.scope_kind AND f.scope_key=s.scope_key \
             AND f.project_partition_key IS NOT DISTINCT FROM NULLIF(s.project_partition_key,'') \
             LEFT JOIN engine_memory_user_fact_controls control USING (tenant_id,source_id,fact_id) \
             LEFT JOIN engine_memory_fact_expirations expiry USING (tenant_id,source_id,fact_id) \
             CROSS JOIN LATERAL (SELECT engine_memory_control_occurrence_hash(f.fact_value, \
                split_part(f.searchable_text,' ',1),f.observed_at,f.source_refs,f.source_fact_refs) AS key) occurrence \
             LEFT JOIN LATERAL ( \
                SELECT a.correction_value FROM engine_memory_user_actions a \
                 WHERE a.tenant_id=$1 AND a.source_id=$2 AND a.scope_id=$3 AND a.fact_key=f.fact_key \
                   AND a.value_hash IN (occurrence.key,engine_memory_control_value_hash(f.fact_value)) \
                   AND a.action IN ('correct','clear_correction') AND a.created_at<=$5 \
                 ORDER BY (a.value_hash=occurrence.key) DESC,a.revision DESC LIMIT 1 \
             ) history ON $5::timestamptz IS NOT NULL \
             LEFT JOIN LATERAL ( \
                SELECT a.action FROM engine_memory_user_actions a \
                 WHERE a.tenant_id=$1 AND a.source_id=$2 AND a.scope_id=$3 AND a.fact_key=f.fact_key \
                   AND a.value_hash IN (occurrence.key,engine_memory_control_value_hash(f.fact_value)) \
                   AND a.action IN ('pin','unpin') AND a.created_at<=$5 \
                 ORDER BY (a.value_hash=occurrence.key) DESC,a.revision DESC LIMIT 1 \
             ) history_pin ON $5::timestamptz IS NOT NULL \
             WHERE f.tenant_id=$1 AND f.source_id=$2 AND f.status IN ('active','uncertain','superseded') \
               AND ($4::text IS NULL OR f.fact_key=$4) AND f.fact_value IS NOT NULL \
               AND NOT COALESCE(control.forgotten,false) \
               AND ($5::timestamptz IS NULL OR COALESCE(f.observed_at,f.created_at)<=$5) \
         ), events AS ( \
            SELECT r.from_fact_id AS previous, \
                   CASE WHEN r.from_fact_id=r.left_fact_id THEN r.right_fact_id ELSE r.left_fact_id END AS next \
              FROM engine_memory_recall_relations r WHERE r.tenant_id=$1 AND r.source_id=$2 \
                AND r.scope_id=$3 AND r.relation='state_change' \
            UNION \
            SELECT s.superseded_fact_id,s.newer_fact_id FROM engine_memory_fact_supersessions s \
             WHERE s.tenant_id=$1 AND s.source_id=$2 \
         ) SELECT f.fact_id,f.fact_key,COALESCE(to_jsonb(f.correction),f.fact_value) AS value, \
                  f.observed_at,f.expires_at,f.created_at AS recorded_at, f.revision, f.pinned,f.deprioritized, \
                  f.correction IS NOT NULL AS corrected, \
                  CASE WHEN f.correction IS NOT NULL THEN 'explicit_user' ELSE f.confidence END AS confidence, \
                  CASE WHEN f.correction IS NOT NULL THEN 'active' \
                       WHEN EXISTS (SELECT 1 FROM events e JOIN facts successor ON successor.fact_id=e.next \
                                    WHERE e.previous=f.fact_id) THEN 'superseded' \
                       WHEN f.status='superseded' AND $5::timestamptz IS NULL THEN 'superseded' \
                       WHEN f.expires_at<=COALESCE($5,now()) AND NOT f.pinned THEN 'expired' \
                       WHEN f.status='uncertain' THEN 'uncertain' ELSE 'active' END AS state, \
                  ARRAY(SELECT e.previous FROM events e JOIN facts prior ON prior.fact_id=e.previous \
                        WHERE e.next=f.fact_id ORDER BY e.previous) AS replaces, \
                  COALESCE(relations.conflicts_with,ARRAY[]::text[]) AS conflicts_with, \
                  COALESCE(relations.equivalent_to,ARRAY[]::text[]) AS equivalent_to, \
                  CASE WHEN f.scope_kind='agent' THEN ARRAY[f.output_id] \
                       ELSE ARRAY(SELECT DISTINCT ref FROM jsonb_array_elements_text( \
                                   f.source_refs||jsonb_build_array(f.output_id)) ref ORDER BY ref) END AS source_refs \
           FROM facts f \
           LEFT JOIN LATERAL ( \
                SELECT array_agg(DISTINCT peer.fact_id) FILTER (WHERE r.relation='conflict') AS conflicts_with, \
                       array_agg(DISTINCT peer.fact_id) FILTER (WHERE r.relation='equivalent') AS equivalent_to \
                  FROM engine_memory_recall_relations r \
                  JOIN facts peer ON peer.fact_id=CASE WHEN r.left_fact_id=f.fact_id THEN r.right_fact_id \
                                                      ELSE r.left_fact_id END \
                 WHERE r.tenant_id=$1 AND r.source_id=$2 AND r.scope_id=$3 \
                   AND (r.left_fact_id=f.fact_id OR r.right_fact_id=f.fact_id) \
                   AND r.relation IN ('conflict','equivalent') \
           ) relations ON true \
          ORDER BY COALESCE(f.observed_at,f.created_at) DESC,f.fact_id LIMIT $6",
    )
    .bind(scope.tenant)
    .bind(scope.source)
    .bind(scope.id)
    .bind(scope.fact_key)
    .bind(scope.as_of)
    .bind(scope.limit.clamp(1, 200))
    .fetch_all(db)
    .await
}
