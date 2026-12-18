// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use chrono::{DateTime, Utc};
use sqlx::types::Json as SqlJson;
use uuid::Uuid;

use super::*;

type ApiError = (StatusCode, String);

#[derive(Serialize, sqlx::FromRow)]
pub struct DreamReviewPair {
    left_fact_id: String,
    right_fact_id: String,
    left_key: String,
    right_key: String,
    left_value: SqlJson<Value>,
    right_value: SqlJson<Value>,
    left_refs: SqlJson<Vec<String>>,
    right_refs: SqlJson<Vec<String>>,
    left_at: Option<DateTime<Utc>>,
    right_at: Option<DateTime<Utc>>,
    left_confidence: String,
    right_confidence: String,
    left_scope: String,
    right_scope: String,
    relation: String,
    basis: String,
    from_fact_id: Option<String>,
    policy_revision: String,
}

#[derive(Serialize, sqlx::FromRow)]
struct Decision {
    relation: String,
    basis: String,
    from_fact_id: Option<String>,
    policy_revision: String,
}

#[derive(Clone, Copy, Deserialize)]
#[serde(rename_all = "snake_case")]
enum ReviewOperation {
    Equivalent,
    Distinct,
    Conflict,
    LeftSuperseded,
    RightSuperseded,
    Rollback,
}

#[derive(Deserialize)]
pub struct DreamReviewRequest {
    tenant_id: String,
    source_id: String,
    expected_published_revision: i64,
    left_fact_id: String,
    right_fact_id: String,
    expected_decision: String,
    operation: ReviewOperation,
    reason: String,
}

pub async fn list_dream_review_pairs(
    State(state): State<Arc<AppState>>,
    auth: MemoryAuthContext,
    Path(scope_id): Path<i64>,
    Query(query): Query<DreamScopeQuery>,
) -> Result<Json<Vec<DreamReviewPair>>, ApiError> {
    require_scope(&auth, &query.tenant_id, &query.source_id)?;
    sqlx::query_as(
        "SELECT r.left_fact_id,r.right_fact_id,r.left_key,r.right_key,r.left_value,r.right_value, \
                r.left_refs,r.right_refs,r.left_at,r.right_at,r.left_confidence,r.right_confidence, \
                r.left_scope,r.right_scope,r.relation,r.basis,r.from_fact_id,r.policy_revision \
           FROM engine_memory_dream_review_pairs r \
           JOIN engine_memory_dream_scopes s USING (tenant_id,source_id,scope_id) \
          WHERE r.tenant_id=$1 AND r.source_id=$2 AND r.scope_id=$3 \
            AND s.published_revision IS NOT NULL \
          ORDER BY (r.relation='review') DESC,r.decided_at DESC,r.left_fact_id,r.right_fact_id LIMIT $4",
    )
    .bind(query.tenant_id.trim())
    .bind(query.source_id.trim())
    .bind(scope_id)
    .bind(query.limit.unwrap_or(50).clamp(1, 200))
    .fetch_all(&state.pool)
    .await
    .map(Json)
    .map_err(internal_error)
}

pub async fn review_dream_pair(
    State(state): State<Arc<AppState>>,
    auth: MemoryAuthContext,
    Path(scope_id): Path<i64>,
    Json(request): Json<DreamReviewRequest>,
) -> Result<Json<Value>, ApiError> {
    review(&state.pool, &auth, scope_id, request).await
}

async fn review(
    db: &crate::db::Db,
    auth: &MemoryAuthContext,
    scope_id: i64,
    request: DreamReviewRequest,
) -> Result<Json<Value>, ApiError> {
    let tenant = request.tenant_id.trim();
    let source = request.source_id.trim();
    require_scope(auth, tenant, source)?;
    let reason = request.reason.trim();
    let left = request.left_fact_id.as_str();
    let right = request.right_fact_id.as_str();
    if !(8..=512).contains(&reason.chars().count())
        || left >= right
        || [left, right, request.expected_decision.as_str()]
            .iter()
            .any(|id| id.is_empty() || id.len() > 256 || id.chars().any(char::is_control))
        || request.expected_published_revision <= 0
    {
        return Err((
            StatusCode::BAD_REQUEST,
            "invalid reviewed pair, version, or reason".to_owned(),
        ));
    }

    let mut tx = db.begin().await.map_err(internal_error)?;
    let facts = sqlx::query_scalar::<_, String>(
        "SELECT fact_id FROM engine_memory_fact_projections \
          WHERE tenant_id=$1 AND source_id=$2 AND fact_id IN ($3,$4) \
          ORDER BY fact_id FOR SHARE",
    )
    .bind(tenant)
    .bind(source)
    .bind(left)
    .bind(right)
    .fetch_all(&mut *tx)
    .await
    .map_err(internal_error)?;
    if facts.len() != 2 {
        return Err(pair_unavailable());
    }
    let (published, partition) = sqlx::query_as::<_, (Option<i64>, String)>(
        "SELECT published_revision,project_partition_key FROM engine_memory_dream_scopes \
          WHERE tenant_id=$1 AND source_id=$2 AND scope_id=$3 FOR UPDATE",
    )
    .bind(tenant)
    .bind(source)
    .bind(scope_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(internal_error)?
    .ok_or_else(pair_unavailable)?;
    if published != Some(request.expected_published_revision) {
        return Err(decision_changed());
    }

    let current = sqlx::query_as::<_, Decision>(
        "SELECT relation,basis,from_fact_id,policy_revision FROM engine_memory_dream_review_pairs \
          WHERE (tenant_id,source_id,scope_id,left_fact_id,right_fact_id)=($1,$2,$3,$4,$5)",
    )
    .bind(tenant)
    .bind(source)
    .bind(scope_id)
    .bind(left)
    .bind(right)
    .fetch_optional(&mut *tx)
    .await
    .map_err(internal_error)?
    .ok_or_else(pair_unavailable)?;
    if current.policy_revision != request.expected_decision {
        return Err(decision_changed());
    }

    let judgment = match request.operation {
        ReviewOperation::Equivalent => Some(("equivalent", None)),
        ReviewOperation::Distinct => Some(("distinct", None)),
        ReviewOperation::Conflict => Some(("conflict", None)),
        ReviewOperation::LeftSuperseded => Some(("state_change", Some(left))),
        ReviewOperation::RightSuperseded => Some(("state_change", Some(right))),
        ReviewOperation::Rollback if current.basis == "operator" => None,
        ReviewOperation::Rollback => return Err(decision_changed()),
    };
    let action = if let Some((relation, from)) = judgment {
        sqlx::query(
            "INSERT INTO engine_memory_dream_relations(tenant_id,source_id,scope_id,left_fact_id, \
                 right_fact_id,relation,from_fact_id,basis,policy_revision,decided_at) \
             VALUES($1,$2,$3,$4,$5,$6,$7,'operator',$8,clock_timestamp())",
        )
        .bind(tenant)
        .bind(source)
        .bind(scope_id)
        .bind(left)
        .bind(right)
        .bind(relation)
        .bind(from)
        .bind(format!("operator:{}", Uuid::new_v4()))
        .execute(&mut *tx)
        .await
        .map_err(|error| {
            if error.as_database_error().and_then(|e| e.code()).as_deref() == Some("P0001") {
                (
                    StatusCode::UNPROCESSABLE_ENTITY,
                    "decision is incompatible with the scoped evidence or dates".to_owned(),
                )
            } else {
                internal_error(error)
            }
        })?;
        "dream_review_pair"
    } else {
        sqlx::query(
            "UPDATE engine_memory_dream_relations SET withdrawn_at=clock_timestamp() \
              WHERE (tenant_id,source_id,scope_id,left_fact_id,right_fact_id,policy_revision)=($1,$2,$3,$4,$5,$6)",
        )
        .bind(tenant).bind(source).bind(scope_id).bind(left).bind(right).bind(&current.policy_revision)
        .execute(&mut *tx)
        .await
        .map_err(internal_error)?;
        "dream_rollback_pair"
    };
    let after = sqlx::query_as::<_, Decision>(
        "SELECT relation,basis,from_fact_id,policy_revision FROM engine_memory_dream_effective_decisions \
          WHERE (tenant_id,source_id,scope_id,left_fact_id,right_fact_id)=($1,$2,$3,$4,$5)",
    )
    .bind(tenant)
    .bind(source)
    .bind(scope_id)
    .bind(left)
    .bind(right)
    .fetch_optional(&mut *tx)
    .await
    .map_err(internal_error)?;

    let operation_id = insert_operator_action(
        &mut tx,
        auth,
        tenant,
        source,
        action,
        "dream_pair",
        &format!("{scope_id}/{left}/{right}"),
        (!partition.is_empty()).then_some(partition.as_str()),
        reason,
        serde_json::json!({
            "scope_id":scope_id,"left_fact_id":left,"right_fact_id":right,"decision":current
        }),
        serde_json::json!(after),
    )
    .await?;
    tx.commit().await.map_err(internal_error)?;
    Ok(Json(
        serde_json::json!({"operation_id":operation_id,"decision":after}),
    ))
}

fn pair_unavailable() -> ApiError {
    (
        StatusCode::NOT_FOUND,
        "dream review pair unavailable".to_owned(),
    )
}

fn decision_changed() -> ApiError {
    (
        StatusCode::CONFLICT,
        "dream pair changed since it was inspected".to_owned(),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::api::memory_auth::MemoryPrincipal;
    use crate::models::UpsertThreadRequest;
    use crate::repositories::{erasure, memory_user_controls, summaries, threads};

    #[tokio::test]
    async fn operator_decision_overrides_model_and_rolls_back_only_that_pair() {
        let Ok(url) = std::env::var("MEMORY_ENGINE_DATABASE_URL") else {
            return;
        };
        let db = sqlx::PgPool::connect(&url).await.unwrap();
        let tenant = format!("dream-review-{}", Uuid::new_v4());
        let source = "test";
        let thread = "review-thread";
        let subject = "agent:review";
        threads::upsert_thread(
            &db,
            thread,
            UpsertThreadRequest {
                tenant_id: tenant.clone(),
                source_id: source.into(),
                subject_id: subject.into(),
                thread_type: "client_agent".into(),
                external_thread_id: None,
                title: None,
                labels: None,
                metadata: None,
                status: None,
                created_at: None,
                updated_at: None,
                archived_at: None,
            },
        )
        .await
        .unwrap();

        for (id, value, time) in [
            ("left", "Awaiting certification", "2026-12-08T10:00:00Z"),
            ("right", "Certified", "2026-12-09T10:00:00Z"),
        ] {
            let summary = summaries::insert_test_thread_summary(
                &db,
                &tenant,
                source,
                thread,
                subject,
                value,
                None,
                None,
                1,
                Some("project:one"),
            )
            .await
            .unwrap();
            sqlx::query(
                "INSERT INTO engine_memory_fact_projections(tenant_id,source_id,fact_id,output_kind, \
                 output_id,scope_kind,scope_key,project_partition_key,fact_key,normalized_value_hash, \
                 searchable_text,status,confidence,source_refs,fact_value,observed_at) VALUES \
                 ($1,$2,$3,'thread_summary',$4,'thread',$5,'project:one','release.status',$3, \
                  'completed ' || $6::text,'active','explicit_user','[]',to_jsonb($6::text),$7::text::timestamptz)",
            )
            .bind(&tenant).bind(source).bind(id).bind(summary.id).bind(thread).bind(value).bind(time)
            .execute(&db).await.unwrap();
        }
        let mut tx = db.begin().await.unwrap();
        let (scope, revision) = sqlx::query_as::<_, (i64, i64)>(
            "SELECT scope_id,input_revision FROM engine_memory_dream_scopes \
              WHERE tenant_id=$1 AND source_id=$2",
        )
        .bind(&tenant)
        .bind(source)
        .fetch_one(&mut *tx)
        .await
        .unwrap();
        sqlx::query(
            "INSERT INTO engine_memory_dream_versions(tenant_id,source_id,scope_id,input_revision, \
                policy_revision,input_count,merged_count) VALUES ($1,$2,$3,$4,'test',2,0)",
        )
        .bind(&tenant).bind(source).bind(scope).bind(revision).execute(&mut *tx).await.unwrap();
        sqlx::query(
            "UPDATE engine_memory_dream_scopes SET published_revision=$2 WHERE scope_id=$1",
        )
        .bind(scope)
        .bind(revision)
        .execute(&mut *tx)
        .await
        .unwrap();
        let job_id = Uuid::new_v4().to_string();
        sqlx::query(
            "INSERT INTO engine_job_runs(id,job_type,trigger_type,tenant_id,source_id, \
                 thread_id,status,started_at,data) \
             VALUES($1,'dream_adjudication','scheduler',$2,$3,$4,'running',now(),'{}')",
        )
        .bind(&job_id)
        .bind(&tenant)
        .bind(source)
        .bind(thread)
        .execute(&mut *tx)
        .await
        .unwrap();
        sqlx::query(
            "INSERT INTO engine_generation_commits(tenant_id,source_id,generation_id,job_run_id, \
                 generation_step_key,generation_kind,input_digest,input_manifest,config_snapshot,status) \
             VALUES($1,$2,'test-generation',$3,'test-step','dream_adjudication','test-digest','{}','{}','prepared')",
        )
        .bind(&tenant).bind(source).bind(&job_id).execute(&mut *tx).await.unwrap();
        sqlx::query(
            "INSERT INTO engine_memory_dream_judgments(tenant_id,source_id,generation_id,scope_id,input_revision,pair_count) \
             VALUES($1,$2,'test-generation',$3,$4,1)",
        )
        .bind(&tenant).bind(source).bind(scope).bind(revision).execute(&mut *tx).await.unwrap();
        sqlx::query(
            "INSERT INTO engine_memory_dream_relations(tenant_id,source_id,scope_id,left_fact_id, \
                 right_fact_id,relation,from_fact_id,basis,policy_revision,generation_id) \
             VALUES($1,$2,$3,'left','right','state_change','left','model','test','test-generation')",
        )
        .bind(&tenant)
        .bind(source)
        .bind(scope)
        .execute(&mut *tx)
        .await
        .unwrap();
        tx.commit().await.unwrap();

        let operator = MemoryAuthContext::Operator;
        let owner = MemoryAuthContext::User(MemoryPrincipal {
            principal_type: "human_user".into(),
            user_id: Some(tenant.clone()),
            role: None,
            owner_user_id: None,
        });
        let request = |operation, decision: &str, tenant: &str| DreamReviewRequest {
            tenant_id: tenant.to_owned(),
            source_id: source.to_owned(),
            expected_published_revision: revision,
            left_fact_id: "left".into(),
            right_fact_id: "right".into(),
            expected_decision: decision.into(),
            operation,
            reason: "Review confirmed two separate events".into(),
        };
        let expected = || request(ReviewOperation::Distinct, "test", &tenant);
        assert_eq!(
            review(&db, &owner, scope, expected()).await.unwrap_err().0,
            StatusCode::FORBIDDEN
        );
        assert_eq!(
            review(
                &db,
                &operator,
                scope,
                request(ReviewOperation::Distinct, "test", "foreign")
            )
            .await
            .unwrap_err()
            .0,
            StatusCode::NOT_FOUND
        );
        let recall = || {
            sqlx::query_scalar::<_, String>(
                "SELECT fact_id FROM engine_memory_dream_recall_facts \
                  WHERE tenant_id=$1 AND source_id=$2 ORDER BY fact_id",
            )
            .bind(&tenant)
            .bind(source)
            .fetch_all(&db)
        };
        assert_eq!(recall().await.unwrap(), ["right"]);
        let epoch = memory_user_controls::epoch(&db, &tenant, source)
            .await
            .unwrap();
        let (a, b) = tokio::join!(
            review(&db, &operator, scope, expected()),
            review(&db, &operator, scope, expected()),
        );
        let (applied, stale) = if a.is_ok() { (a, b) } else { (b, a) };
        assert_eq!(stale.unwrap_err().0, StatusCode::CONFLICT);
        let Json(result) = applied.unwrap();
        assert_eq!(result["decision"]["relation"], "distinct");
        assert_eq!(recall().await.unwrap(), ["left", "right"]);
        assert!(
            memory_user_controls::epoch(&db, &tenant, source)
                .await
                .unwrap()
                > epoch
        );

        let decision = result["decision"]["policy_revision"].as_str().unwrap();
        let Json(rolled_back) = review(
            &db,
            &operator,
            scope,
            request(ReviewOperation::Rollback, decision, &tenant),
        )
        .await
        .unwrap();
        assert_eq!(rolled_back["decision"]["policy_revision"], "test");
        assert_eq!(recall().await.unwrap(), ["right"]);

        erasure::erase_thread(&db, &tenant, source, thread, "user_delete")
            .await
            .unwrap();
        assert!(recall().await.unwrap().is_empty());
        let audit = sqlx::query_as::<_, (String, String)>(
            "SELECT action_kind,object_id FROM engine_reliability_operator_actions \
              WHERE tenant_id=$1 AND source_id=$2 ORDER BY action_kind",
        )
        .bind(&tenant)
        .bind(source)
        .fetch_all(&db)
        .await
        .unwrap();
        assert_eq!(
            audit,
            [
                ("dream_review_pair".into(), "erased".into()),
                ("dream_rollback_pair".into(), "erased".into()),
            ]
        );
    }
}
