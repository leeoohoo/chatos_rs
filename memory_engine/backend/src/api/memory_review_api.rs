// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use std::sync::Arc;

use axum::{extract::State, http::StatusCode, Json};
use memory_engine_sdk::{
    MemoryRecallEpoch, MemoryReviewContext, MemoryReviewReceipt, MemoryReviewRequest,
    MemoryReviewScope, MemoryReviewWriteRequest, MEMORY_RECALL_EPOCH_OPERATION,
    MEMORY_REVIEW_READ_OPERATION, MEMORY_REVIEW_WRITE_OPERATION,
};
use uuid::Uuid;

use crate::repositories::memory_dream_history::{self, TimelineObservation, TimelineScope};
use crate::repositories::memory_user_controls::{self, Change, ControlError, ReviewBoundary};
use crate::state::AppState;

use super::{memory_auth::MemoryAuthContext, runtime_context, source_guard};

type ApiError = (StatusCode, String);

pub(crate) async fn review(
    State(state): State<Arc<AppState>>,
    auth: MemoryAuthContext,
    Json(request): Json<MemoryReviewRequest>,
) -> Result<Json<Vec<TimelineObservation>>, ApiError> {
    require_human_owner(&auth, &request.context.tenant_id)?;
    let grant = grant(&state, &request.context, MEMORY_REVIEW_READ_OPERATION).await?;
    let boundary = grant.boundary(&request.context, request.scope)?;
    let Some(id) = memory_user_controls::scope_id(&state.pool, &boundary)
        .await
        .map_err(database_error)?
    else {
        return Ok(Json(Vec::new()));
    };
    let as_of = request
        .as_of
        .as_deref()
        .map(str::parse)
        .transpose()
        .map_err(|_| invalid("as_of must be an RFC 3339 time"))?;
    memory_dream_history::timeline(
        &state.pool,
        TimelineScope {
            tenant: boundary.tenant,
            source: boundary.source,
            id,
            as_of,
            fact_key: request
                .fact_key
                .as_deref()
                .map(str::trim)
                .filter(|key| !key.is_empty()),
            limit: request.limit.unwrap_or(50),
        },
    )
    .await
    .map(Json)
    .map_err(database_error)
}

pub(crate) async fn change(
    State(state): State<Arc<AppState>>,
    auth: MemoryAuthContext,
    Json(request): Json<MemoryReviewWriteRequest>,
) -> Result<Json<MemoryReviewReceipt>, ApiError> {
    let actor = require_human_owner(&auth, &request.context.tenant_id)?;
    let fact_id = request.fact_id.trim();
    if fact_id.is_empty()
        || fact_id.len() > 256
        || fact_id.chars().any(char::is_control)
        || request.expected_revision < 0
    {
        return Err(invalid("invalid fact identity or revision"));
    }
    let operation_id = Uuid::parse_str(&request.operation_id)
        .map_err(|_| invalid("operation_id must be a UUID"))?;
    let grant = grant(&state, &request.context, MEMORY_REVIEW_WRITE_OPERATION).await?;
    let boundary = grant.boundary(&request.context, request.scope)?;
    memory_user_controls::change(
        &state.pool,
        Change {
            boundary,
            actor,
            fact_id,
            operation_id,
            expected_revision: request.expected_revision,
            action: request.action,
        },
    )
    .await
    .map(Json)
    .map_err(|error| match error {
        ControlError::Invalid(message) => invalid(&message),
        ControlError::Missing => (
            StatusCode::NOT_FOUND,
            "memory fact is unavailable in this scope".into(),
        ),
        ControlError::Changed => (
            StatusCode::CONFLICT,
            "memory fact has changed; reload before editing it".into(),
        ),
        ControlError::Database(error) => database_error(error),
    })
}

pub(crate) async fn recall_epoch(
    State(state): State<Arc<AppState>>,
    auth: MemoryAuthContext,
    Json(request): Json<MemoryReviewContext>,
) -> Result<Json<MemoryRecallEpoch>, ApiError> {
    auth.ensure_tenant_scope(&request.tenant_id)?;
    read_epoch(&state, &request).await.map(Json)
}

pub(crate) async fn read_epoch(
    state: &AppState,
    request: &MemoryReviewContext,
) -> Result<MemoryRecallEpoch, ApiError> {
    grant(state, request, MEMORY_RECALL_EPOCH_OPERATION).await?;
    let recall_epoch =
        memory_user_controls::epoch(&state.pool, &request.tenant_id, &request.source_id)
            .await
            .map_err(database_error)?;
    Ok(MemoryRecallEpoch { recall_epoch })
}

fn require_human_owner<'a>(auth: &'a MemoryAuthContext, tenant: &str) -> Result<&'a str, ApiError> {
    if let MemoryAuthContext::User(principal) = auth {
        if principal.principal_type == "human_user" && principal.user_id.as_deref() == Some(tenant)
        {
            return principal
                .user_id
                .as_deref()
                .ok_or_else(|| forbidden("memory review requires the human owner"));
        }
    }
    Err(forbidden("memory review requires the human owner"))
}

struct ScopeGrant {
    project_partition_key: String,
    agent_subject: String,
}

impl ScopeGrant {
    fn boundary<'a>(
        &'a self,
        context: &'a MemoryReviewContext,
        scope: MemoryReviewScope,
    ) -> Result<ReviewBoundary<'a>, ApiError> {
        let partition = self.project_partition_key.as_str();
        let (kind, key, partition) = match scope {
            MemoryReviewScope::Thread => ("thread", context.thread_id.as_str(), Some(partition)),
            MemoryReviewScope::Project if partition.starts_with("project:") => {
                ("project", partition, Some(partition))
            }
            MemoryReviewScope::Project => {
                return Err(forbidden("select a project to review its memory"))
            }
            MemoryReviewScope::Agent => ("agent", self.agent_subject.as_str(), None),
        };
        Ok(ReviewBoundary {
            tenant: &context.tenant_id,
            source: &context.source_id,
            kind,
            key,
            partition,
        })
    }
}

async fn grant(
    state: &AppState,
    context: &MemoryReviewContext,
    operation: &str,
) -> Result<ScopeGrant, ApiError> {
    source_guard::ensure_write_source_allowed(&state.pool, &context.source_id).await?;
    let partition = runtime_context::partition_from_project_subject(
        context.context_project_subject_id.as_deref(),
    )?;
    let claims = runtime_context::verify(
        state,
        &context.runtime_context_assertion,
        &context.tenant_id,
        &context.source_id,
        &context.thread_id,
        &partition,
        operation,
    )
    .await?;
    if claims.principal_id != context.tenant_id {
        return Err(forbidden("memory assertion must identify the scope owner"));
    }
    crate::services::context::verify_review_thread(
        &state.pool,
        &context.tenant_id,
        &context.source_id,
        &context.thread_id,
        &claims.canonical_agent_subject_id,
        &partition,
    )
    .await
    .map_err(|message| forbidden(&message))?;
    Ok(ScopeGrant {
        project_partition_key: partition,
        agent_subject: claims.canonical_agent_subject_id,
    })
}

fn invalid(message: &str) -> ApiError {
    (StatusCode::BAD_REQUEST, message.to_owned())
}
fn forbidden(message: &str) -> ApiError {
    (StatusCode::FORBIDDEN, message.to_owned())
}
fn database_error(error: sqlx::Error) -> ApiError {
    tracing::warn!(%error,"Memory review database request failed");
    (
        StatusCode::INTERNAL_SERVER_ERROR,
        "memory review database request failed".into(),
    )
}
