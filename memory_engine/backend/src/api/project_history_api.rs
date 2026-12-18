// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use std::sync::Arc;

use axum::{extract::State, http::StatusCode, Json};
use memory_engine_sdk::{ProjectHistoryPage, ProjectHistoryRequest, PROJECT_HISTORY_OPERATION};

use super::{memory_auth::MemoryAuthContext, runtime_context, source_guard};
use crate::{repositories::project_history, state::AppState};

pub(crate) async fn search(
    State(state): State<Arc<AppState>>,
    auth: MemoryAuthContext,
    Json(request): Json<ProjectHistoryRequest>,
) -> Result<Json<ProjectHistoryPage>, (StatusCode, String)> {
    auth.ensure_tenant_scope(&request.tenant_id)?;
    source_guard::ensure_write_source_allowed(&state.pool, &request.source_id).await?;
    let partition = runtime_context::partition_from_project_subject(Some(&request.project_id))?;
    if partition == "__none__" {
        return Err((StatusCode::BAD_REQUEST, "a project is required".into()));
    }
    let lookup = project_history::Lookup::parse(&request.lookup)
        .map_err(|error| (StatusCode::BAD_REQUEST, error.into()))?;
    runtime_context::verify(
        &state,
        &request.runtime_context_assertion,
        &request.tenant_id,
        &request.source_id,
        &request.requesting_thread_id,
        &partition,
        PROJECT_HISTORY_OPERATION,
    )
    .await?;
    project_history::read(
        &state.pool,
        &request.tenant_id,
        &request.source_id,
        &partition,
        lookup,
    )
    .await
    .map(Json)
    .map_err(|error| {
        tracing::warn!(%error, "project history lookup failed");
        (
            StatusCode::INTERNAL_SERVER_ERROR,
            "project history lookup failed".into(),
        )
    })
}
