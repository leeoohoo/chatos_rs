// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use std::sync::Arc;

use axum::{
    extract::{Path, Query, State},
    http::StatusCode,
    Json,
};
use serde::Deserialize;
use serde_json::json;

use super::{memory_auth::MemoryAuthContext, source_guard};
use crate::models::{
    EngineSummary, GetThreadActiveSummaryStatusRequest, ListSummariesByThreadLabelRequest,
    MarkSummariesSubjectMemoryRequest, MarkSummariesSubjectMemoryResponse,
    RunPendingSummaryRebuildRequest, RunPendingSummaryRebuildResponse,
    RunThreadActiveSummaryRequest, RunThreadActiveSummaryResponse, RunThreadSummaryRequest,
    RunThreadSummaryResponse,
};
use crate::repositories::summaries;
use crate::services::summary;
use crate::state::AppState;

#[derive(Debug, Deserialize)]
pub struct ListSummariesQuery {
    tenant_id: String,
    source_id: String,
    project_partition_key: String,
    runtime_context_assertion: String,
    summary_type: Option<String>,
    status: Option<String>,
    level: Option<i64>,
    after_level: Option<i64>,
    after_created_at: Option<String>,
    after_id: Option<String>,
    limit: Option<i64>,
    offset: Option<i64>,
}

#[derive(Debug, Deserialize)]
pub struct AdminListSummariesQuery {
    tenant_id: Option<String>,
    source_id: Option<String>,
    project_id: Option<String>,
    #[serde(default)]
    project_id_missing: bool,
    summary_type: Option<String>,
    status: Option<String>,
    level: Option<i64>,
    after_level: Option<i64>,
    after_created_at: Option<String>,
    after_id: Option<String>,
    limit: Option<i64>,
    offset: Option<i64>,
}

#[derive(Debug, Deserialize)]
pub struct ThreadScopeQuery {
    tenant_id: String,
    source_id: String,
    project_partition_key: String,
    runtime_context_assertion: String,
}

pub async fn run_thread_summary(
    State(state): State<Arc<AppState>>,
    auth: MemoryAuthContext,
    Path(thread_id): Path<String>,
    Json(req): Json<RunThreadSummaryRequest>,
) -> Result<Json<RunThreadSummaryResponse>, (axum::http::StatusCode, String)> {
    auth.ensure_tenant_scope(req.tenant_id.as_str())?;
    source_guard::ensure_write_source_allowed(&state.pool, req.source_id.as_str()).await?;
    crate::api::runtime_context::verify(
        &state,
        req.runtime_context_assertion.as_str(),
        req.tenant_id.as_str(),
        req.source_id.as_str(),
        thread_id.as_str(),
        req.project_partition_key.as_str(),
        "summarize",
    )
    .await?;
    summary::run_thread_summary(
        &state.config,
        &state.pool,
        req.tenant_id.as_str(),
        req.source_id.as_str(),
        thread_id.as_str(),
        req.project_partition_key.as_str(),
    )
    .await
    .map(Json)
    .map_err(internal_error)
}

pub async fn run_pending_summary_rebuild(
    State(state): State<Arc<AppState>>,
    auth: MemoryAuthContext,
    Path(thread_id): Path<String>,
    Json(req): Json<RunPendingSummaryRebuildRequest>,
) -> Result<Json<RunPendingSummaryRebuildResponse>, (axum::http::StatusCode, String)> {
    auth.ensure_tenant_scope(req.tenant_id.as_str())?;
    source_guard::ensure_write_source_allowed(&state.pool, req.source_id.as_str()).await?;
    crate::api::runtime_context::verify(
        &state,
        req.runtime_context_assertion.as_str(),
        req.tenant_id.as_str(),
        req.source_id.as_str(),
        thread_id.as_str(),
        req.project_partition_key.as_str(),
        "repair",
    )
    .await?;
    summary::run_pending_summary_rebuild(
        &state.config,
        &state.pool,
        req.tenant_id.as_str(),
        req.source_id.as_str(),
        thread_id.as_str(),
        req.project_partition_key.as_str(),
    )
    .await
    .map(Json)
    .map_err(internal_error)
}

pub async fn list_thread_summaries(
    State(state): State<Arc<AppState>>,
    auth: MemoryAuthContext,
    Path(thread_id): Path<String>,
    Json(query): Json<ListSummariesQuery>,
) -> Result<Json<serde_json::Value>, (axum::http::StatusCode, String)> {
    auth.ensure_tenant_scope(query.tenant_id.as_str())?;
    source_guard::ensure_write_source_allowed(&state.pool, query.source_id.as_str()).await?;
    crate::api::runtime_context::verify(
        &state,
        query.runtime_context_assertion.as_str(),
        query.tenant_id.as_str(),
        query.source_id.as_str(),
        thread_id.as_str(),
        query.project_partition_key.as_str(),
        "summarize",
    )
    .await?;
    let values = summaries::ListSummariesQuery {
        thread_id: thread_id.as_str(),
        tenant_id: Some(query.tenant_id.as_str()),
        source_id: Some(query.source_id.as_str()),
        project_id: (query.project_partition_key != "__none__")
            .then_some(query.project_partition_key.as_str()),
        project_id_missing: query.project_partition_key == "__none__",
        summary_type: query.summary_type.as_deref(),
        status: query.status.as_deref(),
        level: query.level,
        after_level: query.after_level,
        after_created_at: query.after_created_at.as_deref(),
        after_id: query.after_id.as_deref(),
        limit: query.limit.unwrap_or(100),
        offset: query.offset.unwrap_or(0),
    };
    values
        .cursor()
        .map_err(|message| (StatusCode::BAD_REQUEST, message))?;
    let (items, has_more): (Vec<EngineSummary>, bool) =
        summaries::list_thread_summaries(&state.pool, values)
            .await
            .map_err(internal_error)?;
    Ok(Json(json!({ "items": items, "has_more": has_more })))
}

pub async fn admin_list_thread_summaries(
    State(state): State<Arc<AppState>>,
    auth: MemoryAuthContext,
    Path(thread_id): Path<String>,
    Query(query): Query<AdminListSummariesQuery>,
) -> Result<Json<serde_json::Value>, (axum::http::StatusCode, String)> {
    let tenant_id = auth
        .resolve_tenant_scope(query.tenant_id.as_deref())?
        .ok_or_else(|| (StatusCode::BAD_REQUEST, "tenant_id is required".to_string()))?;
    let source_id = query
        .source_id
        .as_deref()
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .ok_or_else(|| (StatusCode::BAD_REQUEST, "source_id is required".to_string()))?;
    let values = summaries::ListSummariesQuery {
        thread_id: thread_id.as_str(),
        tenant_id: Some(tenant_id.as_str()),
        source_id: Some(source_id),
        project_id: query.project_id.as_deref(),
        project_id_missing: query.project_id_missing,
        summary_type: query.summary_type.as_deref(),
        status: query.status.as_deref(),
        level: query.level,
        after_level: query.after_level,
        after_created_at: query.after_created_at.as_deref(),
        after_id: query.after_id.as_deref(),
        limit: query.limit.unwrap_or(100),
        offset: query.offset.unwrap_or(0),
    };
    values
        .cursor()
        .map_err(|message| (StatusCode::BAD_REQUEST, message))?;
    let (items, has_more) = summaries::list_thread_summaries(&state.pool, values)
        .await
        .map_err(internal_error)?;
    Ok(Json(json!({ "items": items, "has_more": has_more })))
}

pub async fn list_summaries_by_thread_label(
    State(state): State<Arc<AppState>>,
    auth: MemoryAuthContext,
    Json(req): Json<ListSummariesByThreadLabelRequest>,
) -> Result<Json<serde_json::Value>, (axum::http::StatusCode, String)> {
    auth.ensure_tenant_scope(req.tenant_id.as_str())?;
    let items = summaries::list_summaries_by_thread_label(
        &state.pool,
        req.tenant_id.as_str(),
        req.source_id.as_str(),
        req.thread_label.as_str(),
        req.summary_type.as_deref(),
        req.status.as_deref(),
        req.level,
        req.subject_memory_summarized,
        req.limit.unwrap_or(200),
        req.offset.unwrap_or(0),
    )
    .await
    .map_err(internal_error)?;
    Ok(Json(json!({ "items": items })))
}

pub async fn run_thread_active_summary(
    State(state): State<Arc<AppState>>,
    auth: MemoryAuthContext,
    Path(thread_id): Path<String>,
    Json(req): Json<RunThreadActiveSummaryRequest>,
) -> Result<Json<RunThreadActiveSummaryResponse>, (axum::http::StatusCode, String)> {
    auth.ensure_tenant_scope(req.tenant_id.as_str())?;
    source_guard::ensure_write_source_allowed(&state.pool, req.source_id.as_str()).await?;
    crate::api::runtime_context::verify(
        &state,
        req.runtime_context_assertion.as_str(),
        req.tenant_id.as_str(),
        req.source_id.as_str(),
        thread_id.as_str(),
        req.project_partition_key.as_str(),
        "summarize",
    )
    .await?;
    summary::run_thread_active_summary(
        &state.config,
        &state.pool,
        req.tenant_id.as_str(),
        req.source_id.as_str(),
        thread_id.as_str(),
        req.project_partition_key.as_str(),
        req.trigger_reason.as_deref(),
    )
    .await
    .map(Json)
    .map_err(internal_error)
}

pub async fn get_thread_active_summary_status(
    State(state): State<Arc<AppState>>,
    auth: MemoryAuthContext,
    Path(thread_id): Path<String>,
    Json(query): Json<GetThreadActiveSummaryStatusRequest>,
) -> Result<Json<RunThreadActiveSummaryResponse>, (axum::http::StatusCode, String)> {
    auth.ensure_tenant_scope(query.tenant_id.as_str())?;
    source_guard::ensure_write_source_allowed(&state.pool, query.source_id.as_str()).await?;
    crate::api::runtime_context::verify(
        &state,
        query.runtime_context_assertion.as_str(),
        query.tenant_id.as_str(),
        query.source_id.as_str(),
        thread_id.as_str(),
        query.project_partition_key.as_str(),
        "summarize",
    )
    .await?;
    summary::get_thread_active_summary_status(&state.pool, thread_id.as_str(), query)
        .await
        .map(Json)
        .map_err(internal_error)
}

pub async fn delete_thread_summary(
    State(state): State<Arc<AppState>>,
    auth: MemoryAuthContext,
    Path((thread_id, summary_id)): Path<(String, String)>,
    Json(query): Json<ThreadScopeQuery>,
) -> Result<Json<serde_json::Value>, (axum::http::StatusCode, String)> {
    auth.ensure_tenant_scope(query.tenant_id.as_str())?;
    source_guard::ensure_write_source_allowed(&state.pool, query.source_id.as_str()).await?;
    crate::api::runtime_context::verify(
        &state,
        query.runtime_context_assertion.as_str(),
        query.tenant_id.as_str(),
        query.source_id.as_str(),
        thread_id.as_str(),
        query.project_partition_key.as_str(),
        "summarize",
    )
    .await?;
    let reset_records = summaries::delete_thread_summary(
        &state.pool,
        thread_id.as_str(),
        summary_id.as_str(),
        Some(query.tenant_id.as_str()),
        Some(query.source_id.as_str()),
        query.project_partition_key.as_str(),
    )
    .await
    .map_err(internal_error)?;
    Ok(Json(json!({ "reset_records": reset_records })))
}

pub async fn mark_subject_memory_summarized(
    State(state): State<Arc<AppState>>,
    auth: MemoryAuthContext,
    Path(thread_id): Path<String>,
    Json(req): Json<MarkSummariesSubjectMemoryRequest>,
) -> Result<Json<MarkSummariesSubjectMemoryResponse>, (axum::http::StatusCode, String)> {
    auth.ensure_tenant_scope(req.tenant_id.as_str())?;
    let marked = summaries::mark_summaries_subject_memory_summarized(
        &state.pool,
        req.tenant_id.as_str(),
        req.source_id.as_str(),
        thread_id.as_str(),
        req.summary_ids.as_slice(),
    )
    .await
    .map_err(internal_error)?;
    Ok(Json(MarkSummariesSubjectMemoryResponse { marked }))
}

fn internal_error(message: String) -> (axum::http::StatusCode, String) {
    (axum::http::StatusCode::INTERNAL_SERVER_ERROR, message)
}
