// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

mod review;

pub use review::{list_dream_review_pairs, review_dream_pair};

use std::sync::Arc;

use axum::{
    extract::{Path, Query, State},
    http::StatusCode,
    Json,
};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::api::memory_auth::MemoryAuthContext;
use crate::repositories::memory_dream_history::{timeline, TimelineObservation, TimelineScope};
use crate::state::AppState;

use super::reliability::{actions::insert_operator_action, internal_error};

#[derive(Deserialize)]
pub struct DreamScopeQuery {
    tenant_id: String,
    source_id: String,
    limit: Option<i64>,
}

#[derive(Debug, Serialize, sqlx::FromRow)]
pub struct DreamScopeRow {
    scope_id: i64,
    scope_kind: String,
    scope_key: String,
    project_partition_key: String,
    input_revision: i64,
    published_revision: Option<i64>,
    paused: bool,
    consecutive_failures: i32,
    ready_at: DateTime<Utc>,
    pending_since: Option<DateTime<Utc>>,
}

#[derive(Serialize, sqlx::FromRow)]
pub struct DreamVersionRow {
    input_revision: i64,
    policy_revision: String,
    input_count: i32,
    merged_count: i32,
    pending_since: Option<DateTime<Utc>>,
    published_at: DateTime<Utc>,
    adjudication_status: String,
    adjudication_attempt: i32,
}

#[derive(Serialize, sqlx::FromRow)]
pub struct DreamInferenceRow {
    provider: String,
    model_id: String,
    requests: i64,
    usage_reported: i64,
    new_facts: i64,
    uncached_tokens_per_1000: Option<f64>,
    cached_tokens_per_1000: Option<f64>,
    output_tokens_per_1000: Option<f64>,
}

pub async fn read_dream_inference(
    State(state): State<Arc<AppState>>,
    auth: MemoryAuthContext,
    Query(query): Query<DreamScopeQuery>,
) -> Result<Json<Vec<DreamInferenceRow>>, (StatusCode, String)> {
    require_scope(&auth, &query.tenant_id, &query.source_id)?;
    inference_usage(&state.pool, query.tenant_id.trim(), query.source_id.trim())
        .await
        .map(Json)
        .map_err(internal_error)
}

async fn inference_usage(
    db: &crate::db::Db,
    tenant: &str,
    source: &str,
) -> Result<Vec<DreamInferenceRow>, sqlx::Error> {
    sqlx::query_as(
        "WITH additions AS ( \
             SELECT count(*) AS new_facts FROM engine_memory_fact_projections \
              WHERE tenant_id=$1 AND source_id=$2 AND created_at>=now()-interval '24 hours' \
         ), usage AS ( \
             SELECT provider,model_id,count(*) AS requests,count(input_tokens) AS usage_reported, \
                    sum(input_tokens-cached_tokens) AS uncached_tokens, \
                    sum(cached_tokens) AS cached_tokens,sum(output_tokens) AS output_tokens \
               FROM engine_memory_dream_inference calls JOIN engine_job_runs jobs ON jobs.id=calls.job_run_id \
              WHERE jobs.tenant_id=$1 AND jobs.source_id=$2 AND jobs.job_type='dream_adjudication' \
                AND jobs.started_at>=now()-interval '24 hours' \
                AND calls.requested_at>=now()-interval '24 hours' \
              GROUP BY provider,model_id \
         ) SELECT provider,model_id,requests,usage_reported,new_facts, \
                  (1000*uncached_tokens/NULLIF(new_facts,0))::float8 AS uncached_tokens_per_1000, \
                  (1000*cached_tokens/NULLIF(new_facts,0))::float8 AS cached_tokens_per_1000, \
                  (1000*output_tokens/NULLIF(new_facts,0))::float8 AS output_tokens_per_1000 \
             FROM usage CROSS JOIN additions ORDER BY provider,model_id",
    )
    .bind(tenant)
    .bind(source)
    .fetch_all(db)
    .await
}

pub async fn list_dream_scopes(
    State(state): State<Arc<AppState>>,
    auth: MemoryAuthContext,
    Query(query): Query<DreamScopeQuery>,
) -> Result<Json<Vec<DreamScopeRow>>, (StatusCode, String)> {
    require_scope(&auth, &query.tenant_id, &query.source_id)?;
    sqlx::query_as(
        "SELECT scope_id,scope_kind,scope_key,project_partition_key,input_revision, \
                published_revision,paused,consecutive_failures,ready_at,pending_since \
           FROM engine_memory_dream_scopes WHERE tenant_id=$1 AND source_id=$2 \
          ORDER BY (published_revision IS DISTINCT FROM input_revision) DESC,pending_since NULLS LAST,scope_id LIMIT $3",
    )
    .bind(query.tenant_id.trim())
    .bind(query.source_id.trim())
    .bind(query.limit.unwrap_or(50).clamp(1, 200))
    .fetch_all(&state.pool)
    .await
    .map(Json)
    .map_err(internal_error)
}

pub async fn list_dream_versions(
    State(state): State<Arc<AppState>>,
    auth: MemoryAuthContext,
    Path(scope_id): Path<i64>,
    Query(query): Query<DreamScopeQuery>,
) -> Result<Json<Vec<DreamVersionRow>>, (StatusCode, String)> {
    require_scope(&auth, &query.tenant_id, &query.source_id)?;
    sqlx::query_as(
        "SELECT input_revision,policy_revision,input_count,merged_count,pending_since,published_at,adjudication_status,adjudication_attempt \
           FROM engine_memory_dream_versions WHERE tenant_id=$1 AND source_id=$2 AND scope_id=$3 \
          ORDER BY input_revision DESC LIMIT $4",
    )
    .bind(query.tenant_id.trim())
    .bind(query.source_id.trim())
    .bind(scope_id)
    .bind(query.limit.unwrap_or(30).clamp(1, 200))
    .fetch_all(&state.pool)
    .await
    .map(Json)
    .map_err(internal_error)
}

#[derive(Deserialize)]
pub struct DreamTimelineQuery {
    tenant_id: String,
    source_id: String,
    limit: Option<i64>,
    fact_key: Option<String>,
    as_of: Option<DateTime<Utc>>,
}

pub async fn read_dream_timeline(
    State(state): State<Arc<AppState>>,
    auth: MemoryAuthContext,
    Path(scope_id): Path<i64>,
    Query(query): Query<DreamTimelineQuery>,
) -> Result<Json<Vec<TimelineObservation>>, (StatusCode, String)> {
    require_scope(&auth, &query.tenant_id, &query.source_id)?;
    timeline(
        &state.pool,
        TimelineScope {
            tenant: query.tenant_id.trim(),
            source: query.source_id.trim(),
            id: scope_id,
            fact_key: query.fact_key.as_deref(),
            as_of: query.as_of,
            limit: query.limit.unwrap_or(50),
        },
    )
    .await
    .map(Json)
    .map_err(internal_error)
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum DreamOperation {
    Pause,
    Resume,
    Requeue,
    Withdraw,
}

#[derive(Deserialize)]
pub struct DreamOperationRequest {
    tenant_id: String,
    source_id: String,
    expected_input_revision: i64,
    expected_published_revision: Option<i64>,
    expected_paused: bool,
    operation: DreamOperation,
    reason: String,
}

pub async fn operate_dream_scope(
    State(state): State<Arc<AppState>>,
    auth: MemoryAuthContext,
    Path(scope_id): Path<i64>,
    Json(request): Json<DreamOperationRequest>,
) -> Result<Json<Value>, (StatusCode, String)> {
    operate(&state.pool, &auth, scope_id, request).await
}

async fn operate(
    db: &crate::db::Db,
    auth: &MemoryAuthContext,
    scope_id: i64,
    request: DreamOperationRequest,
) -> Result<Json<Value>, (StatusCode, String)> {
    let tenant = request.tenant_id.trim();
    let source = request.source_id.trim();
    require_scope(auth, tenant, source)?;
    let reason = request.reason.trim();
    if !(8..=512).contains(&reason.chars().count()) {
        return Err((
            StatusCode::BAD_REQUEST,
            "reason must contain 8–512 characters".to_owned(),
        ));
    }
    let mut tx = db.begin().await.map_err(internal_error)?;
    let before = sqlx::query_as::<_, DreamScopeRow>(
        "SELECT scope_id,scope_kind,scope_key,project_partition_key,input_revision, \
                published_revision,paused,consecutive_failures,ready_at,pending_since \
           FROM engine_memory_dream_scopes WHERE tenant_id=$1 AND source_id=$2 AND scope_id=$3 \
            FOR UPDATE",
    )
    .bind(tenant)
    .bind(source)
    .bind(scope_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(internal_error)?
    .ok_or_else(|| (StatusCode::NOT_FOUND, "dream scope not found".to_owned()))?;
    if (
        before.input_revision,
        before.published_revision,
        before.paused,
    ) != (
        request.expected_input_revision,
        request.expected_published_revision,
        request.expected_paused,
    ) {
        return Err((
            StatusCode::CONFLICT,
            "dream scope changed since it was inspected".to_owned(),
        ));
    }
    let (action, paused, withdraw, requeue) = match request.operation {
        DreamOperation::Pause => ("dream_pause", true, false, false),
        DreamOperation::Resume => ("dream_resume", false, false, false),
        DreamOperation::Requeue => ("dream_requeue", before.paused, false, true),
        DreamOperation::Withdraw => ("dream_withdraw", true, true, false),
    };
    let after = sqlx::query_as::<_, DreamScopeRow>(
        "UPDATE engine_memory_dream_scopes SET paused=$4, \
                published_revision=CASE WHEN $5 THEN NULL ELSE published_revision END, \
                input_revision=input_revision + CASE WHEN $6 OR $5 THEN 1 ELSE 0 END, \
                lease_token=NULL,lease_expires_at=NULL,ready_at=now(),consecutive_failures=0 \
          WHERE tenant_id=$1 AND source_id=$2 AND scope_id=$3 \
          RETURNING scope_id,scope_kind,scope_key,project_partition_key,input_revision, \
                    published_revision,paused,consecutive_failures,ready_at,pending_since",
    )
    .bind(tenant)
    .bind(source)
    .bind(scope_id)
    .bind(paused)
    .bind(withdraw)
    .bind(requeue)
    .fetch_one(&mut *tx)
    .await
    .map_err(internal_error)?;
    if withdraw {
        sqlx::query(
            "UPDATE engine_memory_dream_relations SET withdrawn_at=now() \
             WHERE tenant_id=$1 AND source_id=$2 AND scope_id=$3 AND withdrawn_at IS NULL",
        )
        .bind(tenant)
        .bind(source)
        .bind(scope_id)
        .execute(&mut *tx)
        .await
        .map_err(internal_error)?;
    }
    let action_id = insert_operator_action(
        &mut tx,
        auth,
        tenant,
        source,
        action,
        "dream_scope",
        &scope_id.to_string(),
        (!before.project_partition_key.is_empty()).then_some(before.project_partition_key.as_str()),
        reason,
        serde_json::json!(before),
        serde_json::json!(after),
    )
    .await?;
    tx.commit().await.map_err(internal_error)?;
    Ok(Json(
        serde_json::json!({"operation_id":action_id,"scope":after}),
    ))
}

fn require_scope(
    auth: &MemoryAuthContext,
    tenant: &str,
    source: &str,
) -> Result<(), (StatusCode, String)> {
    auth.require_super_admin_or_operator()?;
    auth.ensure_tenant_scope(tenant)?;
    if source.trim().is_empty() {
        return Err((StatusCode::BAD_REQUEST, "source_id is required".to_owned()));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn inference_usage_is_scoped_and_reports_incomplete_provider_usage() {
        let Ok(url) = std::env::var("MEMORY_ENGINE_DATABASE_URL") else {
            return;
        };
        let db = sqlx::PgPool::connect(&url).await.unwrap();
        let (scope, _, _) =
            crate::repositories::memory_dream::tests::published_dream_fixture(&db).await;
        let fact_count = sqlx::query_scalar::<_, i64>(
            "SELECT count(*) FROM engine_memory_fact_projections WHERE tenant_id=$1 AND source_id=$2",
        )
        .bind(&scope.tenant_id)
        .bind(&scope.source_id)
        .fetch_one(&db)
        .await
        .unwrap();
        assert!(fact_count > 0);

        let other_source = "isolated-source";
        let create_job = |source: &str| {
            crate::repositories::control_plane::create_job_run(
                &db,
                crate::models::CreateEngineJobRunRequest {
                    job_type: "dream_adjudication".to_owned(),
                    trigger_type: "scheduler".to_owned(),
                    tenant_id: Some(scope.tenant_id.clone()),
                    source_id: Some(source.to_owned()),
                    thread_id: Some(scope.thread_id.clone()),
                    subject_id: None,
                    thread_label: None,
                    metadata: None,
                },
            )
        };
        let reported = create_job(&scope.source_id).await.unwrap();
        let unknown = create_job(&scope.source_id).await.unwrap();
        let isolated = create_job(other_source).await.unwrap();
        use crate::repositories::memory_dream_adjudication::{
            record_inference_request, record_inference_usage,
        };
        for job in [&reported, &unknown, &isolated] {
            record_inference_request(&db, &job.id, "fixture-provider", "fixture-model")
                .await
                .unwrap();
        }
        record_inference_usage(
            &db,
            &reported.id,
            chatos_ai_runtime::UsageSnapshot {
                input_tokens: 120,
                cached_tokens: 20,
                output_tokens: 50,
            },
        )
        .await
        .unwrap();

        let usage = inference_usage(&db, &scope.tenant_id, &scope.source_id)
            .await
            .unwrap();
        assert_eq!(usage.len(), 1);
        let row = &usage[0];
        assert_eq!(
            (row.requests, row.usage_reported, row.new_facts),
            (2, 1, fact_count)
        );
        assert_eq!(
            row.uncached_tokens_per_1000,
            Some(100_000.0 / fact_count as f64)
        );
        assert_eq!(
            row.cached_tokens_per_1000,
            Some(20_000.0 / fact_count as f64)
        );
        assert_eq!(
            row.output_tokens_per_1000,
            Some(50_000.0 / fact_count as f64)
        );

        let no_facts = inference_usage(&db, &scope.tenant_id, other_source)
            .await
            .unwrap();
        assert_eq!((no_facts[0].requests, no_facts[0].usage_reported), (1, 0));
        assert_eq!(no_facts[0].output_tokens_per_1000, None);
        assert!(inference_usage(&db, "other-tenant", &scope.source_id)
            .await
            .unwrap()
            .is_empty());
    }

    #[test]
    fn timeline_query_accepts_a_typed_history_time_and_limit() {
        let uri = "/timeline?tenant_id=owner&source_id=source&limit=50&fact_key=release.status&as_of=2026-12-10T10%3A00%3A00Z"
            .parse().unwrap();
        let Query(query) = Query::<DreamTimelineQuery>::try_from_uri(&uri).unwrap();
        assert_eq!(query.limit, Some(50));
        assert_eq!(query.fact_key.as_deref(), Some("release.status"));
        assert_eq!(query.as_of.unwrap().timestamp(), 1796896800);
    }

    #[tokio::test]
    async fn withdraw_fences_the_reviewed_version_and_records_the_operator_action() {
        let Ok(url) = std::env::var("MEMORY_ENGINE_DATABASE_URL") else {
            return;
        };
        let db = sqlx::PgPool::connect(&url).await.unwrap();
        let tenant = format!("dream-admin-{}", uuid::Uuid::new_v4());
        let source = "tests";
        let scope_id = sqlx::query_scalar::<_, i64>(
            "INSERT INTO engine_memory_dream_scopes(tenant_id,source_id,scope_kind,scope_key,project_partition_key) \
             VALUES($1,$2,'project','project:one','project:one') RETURNING scope_id",
        )
        .bind(&tenant)
        .bind(source)
        .fetch_one(&db)
        .await
        .unwrap();
        let mut setup = db.begin().await.unwrap();
        sqlx::query(
            "INSERT INTO engine_memory_dream_versions(tenant_id,source_id,scope_id,input_revision, \
                                                      policy_revision,input_count,merged_count) \
             VALUES($1,$2,$3,1,'test',0,0)",
        )
        .bind(&tenant)
        .bind(source)
        .bind(scope_id)
        .execute(&mut *setup)
        .await
        .unwrap();
        sqlx::query("UPDATE engine_memory_dream_scopes SET published_revision=1 WHERE scope_id=$1")
            .bind(scope_id)
            .execute(&mut *setup)
            .await
            .unwrap();
        setup.commit().await.unwrap();
        let request = || DreamOperationRequest {
            tenant_id: tenant.clone(),
            source_id: source.to_owned(),
            expected_input_revision: 1,
            expected_published_revision: Some(1),
            expected_paused: false,
            operation: DreamOperation::Withdraw,
            reason: "Review identified an incorrect merge".to_owned(),
        };
        let auth = MemoryAuthContext::Operator;
        let Json(result) = operate(&db, &auth, scope_id, request()).await.unwrap();
        assert_eq!(result["scope"]["input_revision"], 2);
        assert_eq!(result["scope"]["paused"], true);
        assert!(result["scope"]["published_revision"].is_null());
        assert_eq!(
            operate(&db, &auth, scope_id, request())
                .await
                .unwrap_err()
                .0,
            StatusCode::CONFLICT
        );
        let actions = sqlx::query_scalar::<_, i64>(
            "SELECT count(*) FROM engine_reliability_operator_actions \
             WHERE tenant_id=$1 AND source_id=$2 AND action_kind='dream_withdraw'",
        )
        .bind(&tenant)
        .bind(source)
        .fetch_one(&db)
        .await
        .unwrap();
        assert_eq!(actions, 1);
    }
}
