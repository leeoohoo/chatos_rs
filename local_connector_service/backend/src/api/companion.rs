// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use std::collections::BTreeMap;
use std::time::Duration;

use axum::extract::{Path, Query, State};
use axum::response::Response;
use axum::{Extension, Json};
use serde::Deserialize;
use serde_json::{json, Value};
use uuid::Uuid;

use crate::models::CurrentUser;
use crate::relay::RelayRequest;
use crate::state::AppState;

use super::{dispatch_companion_relay, load_owned_device, relay_response_to_http, ApiError};

const COMPANION_RELAY_TIMEOUT: Duration = Duration::from_secs(30);

#[derive(Debug, Deserialize)]
pub(super) struct ResolveCompanionResourceRequest {
    resource_id: Option<String>,
}

#[derive(Debug, Deserialize)]
pub(super) struct ResolveCompanionApprovalRequest {
    decision: Option<String>,
}

#[derive(Debug, Deserialize)]
pub(super) struct CompanionAgentMessagesQuery {
    before_message_id: Option<String>,
    after_message_id: Option<String>,
    limit: Option<usize>,
}

#[derive(Debug, Deserialize)]
pub(super) struct SendCompanionAgentMessageRequest {
    content: Option<String>,
    #[serde(default)]
    mentioned_agent_ids: Vec<String>,
    client_message_id: Option<String>,
}

#[derive(Debug, Deserialize)]
pub(super) struct CompanionConversationHistoryQuery {
    before: Option<u64>,
    limit: Option<usize>,
}

#[derive(Debug, Deserialize)]
pub(super) struct CompanionMessageTasksQuery {
    task_id: Option<String>,
}

#[derive(Debug, Deserialize)]
pub(super) struct SendCompanionConversationMessageRequest {
    client_message_id: Option<Uuid>,
    review_task_id: Option<String>,
    content: Option<String>,
    turn_id: Option<String>,
}

#[derive(Debug, Deserialize)]
pub(super) struct GuideCompanionConversationRequest {
    client_message_id: Option<Uuid>,
    review_task_id: Option<String>,
    content: Option<String>,
    turn_id: Option<String>,
}

#[derive(Debug, Deserialize)]
pub(super) struct StopCompanionConversationRequest {
    turn_id: Option<String>,
}

#[derive(Debug, Deserialize)]
pub(super) struct SubmitCompanionAskUserPromptRequest {
    #[serde(default)]
    values: BTreeMap<String, String>,
    selection: Option<Value>,
}

pub(super) async fn list_companion_resources(
    State(state): State<AppState>,
    Extension(user): Extension<CurrentUser>,
    Path(device_id): Path<String>,
) -> Result<Response, ApiError> {
    companion_relay(
        &state,
        &user,
        device_id,
        "companion_resources_request",
        "/companion/resources",
        "GET",
        Value::Null,
    )
    .await
}

pub(super) async fn resolve_companion_resource(
    State(state): State<AppState>,
    Extension(user): Extension<CurrentUser>,
    Path(device_id): Path<String>,
    Json(body): Json<ResolveCompanionResourceRequest>,
) -> Result<Response, ApiError> {
    let resource_id = body
        .resource_id
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
        .ok_or_else(|| ApiError::bad_request("resource_id is required"))?;
    companion_relay(
        &state,
        &user,
        device_id,
        "companion_resolve_resource_request",
        "/companion/resources/resolve",
        "POST",
        json!({ "resource_id": resource_id }),
    )
    .await
}

pub(super) async fn get_companion_agent_workspace(
    State(state): State<AppState>,
    Extension(user): Extension<CurrentUser>,
    Path(device_id): Path<String>,
) -> Result<Response, ApiError> {
    companion_relay(
        &state,
        &user,
        device_id,
        "companion_agent_workspace_request",
        "/companion/agent-workspace",
        "GET",
        Value::Null,
    )
    .await
}

pub(super) async fn get_companion_agent_conversation(
    State(state): State<AppState>,
    Extension(user): Extension<CurrentUser>,
    Path((device_id, conversation_id)): Path<(String, String)>,
) -> Result<Response, ApiError> {
    let room_id = required_path_value(conversation_id, "conversation_id")?;
    let relay_path = format!("/companion/agent-conversations/{room_id}");
    companion_relay(
        &state,
        &user,
        device_id,
        "companion_agent_conversation_request",
        relay_path.as_str(),
        "GET",
        json!({ "room_id": room_id }),
    )
    .await
}

pub(super) async fn list_companion_agent_messages(
    State(state): State<AppState>,
    Extension(user): Extension<CurrentUser>,
    Path((device_id, conversation_id)): Path<(String, String)>,
    Query(query): Query<CompanionAgentMessagesQuery>,
) -> Result<Response, ApiError> {
    let room_id = required_path_value(conversation_id, "conversation_id")?;
    if query.before_message_id.is_some() && query.after_message_id.is_some() {
        return Err(ApiError::bad_request(
            "before_message_id and after_message_id are mutually exclusive",
        ));
    }
    let relay_path = format!("/companion/agent-conversations/{room_id}/messages");
    companion_relay(
        &state,
        &user,
        device_id,
        "companion_agent_messages_request",
        relay_path.as_str(),
        "GET",
        json!({
            "room_id": room_id,
            "before_message_id": query.before_message_id,
            "after_message_id": query.after_message_id,
            "limit": query.limit.unwrap_or(40).clamp(1, 100),
        }),
    )
    .await
}

pub(super) async fn send_companion_agent_message(
    State(state): State<AppState>,
    Extension(user): Extension<CurrentUser>,
    Path((device_id, conversation_id)): Path<(String, String)>,
    Json(body): Json<SendCompanionAgentMessageRequest>,
) -> Result<Response, ApiError> {
    let room_id = required_path_value(conversation_id, "conversation_id")?;
    let content = body
        .content
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
        .ok_or_else(|| ApiError::bad_request("content is required"))?;
    let client_message_id = body
        .client_message_id
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty() && value.len() <= 128)
        .ok_or_else(|| ApiError::bad_request("client_message_id is required"))?;
    if body.mentioned_agent_ids.len() > 32
        || body
            .mentioned_agent_ids
            .iter()
            .any(|value| value.trim().is_empty() || value.trim() != value)
    {
        return Err(ApiError::bad_request("mentioned_agent_ids is invalid"));
    }
    let relay_path = format!("/companion/agent-conversations/{room_id}/messages");
    companion_relay(
        &state,
        &user,
        device_id,
        "companion_agent_send_message_request",
        relay_path.as_str(),
        "POST",
        json!({
            "room_id": room_id,
            "content": content,
            "mentioned_agent_ids": body.mentioned_agent_ids,
            "client_message_id": client_message_id,
        }),
    )
    .await
}

pub(super) async fn open_companion_agent_direct_conversation(
    State(state): State<AppState>,
    Extension(user): Extension<CurrentUser>,
    Path((device_id, agent_id)): Path<(String, String)>,
) -> Result<Response, ApiError> {
    let agent_id = required_path_value(agent_id, "agent_id")?;
    let relay_path = format!("/companion/agents/{agent_id}/direct-conversation");
    companion_relay(
        &state,
        &user,
        device_id,
        "companion_agent_open_direct_request",
        relay_path.as_str(),
        "POST",
        json!({ "agent_id": agent_id }),
    )
    .await
}

pub(super) async fn get_companion_conversation(
    State(state): State<AppState>,
    Extension(user): Extension<CurrentUser>,
    Path((device_id, conversation_id)): Path<(String, String)>,
) -> Result<Response, ApiError> {
    let conversation_id = required_path_value(conversation_id, "conversation_id")?;
    let relay_path = format!("/companion/conversations/{conversation_id}");
    companion_relay(
        &state,
        &user,
        device_id,
        "companion_conversation_request",
        relay_path.as_str(),
        "GET",
        json!({ "conversation_id": conversation_id }),
    )
    .await
}

pub(super) async fn get_companion_conversation_history(
    State(state): State<AppState>,
    Extension(user): Extension<CurrentUser>,
    Path((device_id, conversation_id)): Path<(String, String)>,
    Query(query): Query<CompanionConversationHistoryQuery>,
) -> Result<Response, ApiError> {
    let conversation_id = required_path_value(conversation_id, "conversation_id")?;
    let relay_path = format!("/companion/conversations/{conversation_id}/history");
    companion_relay(
        &state,
        &user,
        device_id,
        "companion_conversation_history_request",
        relay_path.as_str(),
        "GET",
        json!({
            "conversation_id": conversation_id,
            "before_ordinal": query.before,
            "limit": query.limit.unwrap_or(40).clamp(1, 100),
        }),
    )
    .await
}

pub(super) async fn get_companion_conversation_state(
    State(state): State<AppState>,
    Extension(user): Extension<CurrentUser>,
    Path((device_id, conversation_id)): Path<(String, String)>,
) -> Result<Response, ApiError> {
    let conversation_id = required_path_value(conversation_id, "conversation_id")?;
    let relay_path = format!("/companion/conversations/{conversation_id}/state");
    companion_relay(
        &state,
        &user,
        device_id,
        "companion_conversation_state_request",
        relay_path.as_str(),
        "GET",
        json!({ "conversation_id": conversation_id }),
    )
    .await
}

pub(super) async fn list_companion_message_tasks(
    State(state): State<AppState>,
    Extension(user): Extension<CurrentUser>,
    Path((device_id, conversation_id, message_id)): Path<(String, String, String)>,
    Query(query): Query<CompanionMessageTasksQuery>,
) -> Result<Response, ApiError> {
    let conversation_id = required_path_value(conversation_id, "conversation_id")?;
    let message_id = required_path_value(message_id, "message_id")?;
    let task_id = query
        .task_id
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty());
    let relay_path =
        format!("/companion/conversations/{conversation_id}/messages/{message_id}/tasks");
    companion_relay(
        &state,
        &user,
        device_id,
        "companion_message_tasks_request",
        relay_path.as_str(),
        "GET",
        json!({
            "conversation_id": conversation_id,
            "message_id": message_id,
            "task_change_v2": true,
            "task_id": task_id,
        }),
    )
    .await
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct TaskChange {
    operation_id: Uuid,
    source_message_id: String,
    expected_task_version: String,
    expected_requirement_version: String,
    expected_review_id: String,
    mode: String,
    content: String,
}

impl TaskChange {
    fn validate(&self) -> Result<(), ApiError> {
        let valid = |s: &str, min: i64| {
            s.parse::<i64>()
                .is_ok_and(|n| n >= min && n.to_string() == s)
        };
        if !matches!(self.mode.as_str(), "record" | "dispatch")
            || !valid(&self.expected_task_version, 1)
            || !valid(&self.expected_requirement_version, 1)
            || !valid(&self.expected_review_id, 0)
        {
            return Err(ApiError::bad_request("invalid change mode or version"));
        }
        Ok(())
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct ReceiptQuery {
    source_message_id: String,
}

pub(super) async fn change_task(
    State(state): State<AppState>,
    Extension(user): Extension<CurrentUser>,
    Path((device, chat, task)): Path<(String, String, String)>,
    Json(body): Json<TaskChange>,
) -> Result<Response, ApiError> {
    body.validate()?;
    let task = required_path_value(task, "task_id")?;
    let chat = required_path_value(chat, "conversation_id")?;
    let path = format!("/companion/conversations/{chat}/tasks/{task}/changes");
    companion_relay(
        &state,
        &user,
        device,
        "companion_task_change_request",
        &path,
        "POST",
        json!({
            "conversation_id": chat, "task_id": task, "operation_id": body.operation_id,
            "source_message_id": required_path_value(body.source_message_id,"source_message_id")?,
            "expected_task_version": body.expected_task_version,
            "expected_requirement_version": body.expected_requirement_version,
            "expected_review_id": body.expected_review_id, "mode": body.mode,
            "content": required_body_text(Some(body.content), "content", 4000)?,
        }),
    )
    .await
}

pub(super) async fn change_receipt(
    State(state): State<AppState>,
    Extension(user): Extension<CurrentUser>,
    Path((device, chat, task, operation)): Path<(String, String, String, Uuid)>,
    Query(query): Query<ReceiptQuery>,
) -> Result<Response, ApiError> {
    let task = required_path_value(task, "task_id")?;
    let chat = required_path_value(chat, "conversation_id")?;
    let path = format!("/companion/conversations/{chat}/tasks/{task}/changes/{operation}");
    companion_relay(
        &state,
        &user,
        device,
        "companion_change_receipt_request",
        &path,
        "GET",
        json!({
            "conversation_id": chat, "task_id": task, "operation_id": operation,
            "source_message_id": required_path_value(query.source_message_id,"source_message_id")?,
        }),
    )
    .await
}

pub(super) async fn send_companion_conversation_message(
    State(state): State<AppState>,
    Extension(user): Extension<CurrentUser>,
    Path((device_id, conversation_id)): Path<(String, String)>,
    Json(body): Json<SendCompanionConversationMessageRequest>,
) -> Result<Response, ApiError> {
    let conversation_id = required_path_value(conversation_id, "conversation_id")?;
    let content = required_body_text(body.content, "content", 20_000)?;
    let turn_id =
        optional_identifier(body.turn_id, "turn_id")?.unwrap_or_else(|| Uuid::new_v4().to_string());
    let relay_path = format!("/companion/conversations/{conversation_id}/messages");
    companion_relay(
        &state,
        &user,
        device_id,
        if body.review_task_id.is_some() {
            "companion_legacy_receipt_request"
        } else {
            "companion_conversation_send_request"
        },
        relay_path.as_str(),
        "POST",
        json!({
            "conversation_id": conversation_id,
            "content": content,
            "client_message_id": body.client_message_id,
            "guidance": false,
            "review_task_id": body.review_task_id.map(|id| required_path_value(id, "review_task_id")).transpose()?,
            "turn_id": turn_id,
        }),
    )
    .await
}

pub(super) async fn guide_companion_conversation(
    State(state): State<AppState>,
    Extension(user): Extension<CurrentUser>,
    Path((device_id, conversation_id)): Path<(String, String)>,
    Json(body): Json<GuideCompanionConversationRequest>,
) -> Result<Response, ApiError> {
    let conversation_id = required_path_value(conversation_id, "conversation_id")?;
    let content = required_body_text(body.content, "content", 20_000)?;
    let turn_id = optional_identifier(body.turn_id, "turn_id")?
        .ok_or_else(|| ApiError::bad_request("turn_id is required"))?;
    let relay_path = format!("/companion/conversations/{conversation_id}/guidance");
    companion_relay(
        &state,
        &user,
        device_id,
        if body.review_task_id.is_some() {
            "companion_legacy_receipt_request"
        } else {
            "companion_conversation_guidance_request"
        },
        relay_path.as_str(),
        "POST",
        json!({
            "conversation_id": conversation_id,
            "content": content,
            "client_message_id": body.client_message_id,
            "guidance": true,
            "review_task_id": body.review_task_id.map(|id| required_path_value(id, "review_task_id")).transpose()?,
            "turn_id": turn_id,
        }),
    )
    .await
}

pub(super) async fn stop_companion_conversation(
    State(state): State<AppState>,
    Extension(user): Extension<CurrentUser>,
    Path((device_id, conversation_id)): Path<(String, String)>,
    Json(body): Json<StopCompanionConversationRequest>,
) -> Result<Response, ApiError> {
    let conversation_id = required_path_value(conversation_id, "conversation_id")?;
    let turn_id = optional_identifier(body.turn_id, "turn_id")?;
    let relay_path = format!("/companion/conversations/{conversation_id}/stop");
    companion_relay(
        &state,
        &user,
        device_id,
        "companion_conversation_stop_request",
        relay_path.as_str(),
        "POST",
        json!({ "conversation_id": conversation_id, "turn_id": turn_id }),
    )
    .await
}

pub(super) async fn list_companion_ask_user_prompts(
    State(state): State<AppState>,
    Extension(user): Extension<CurrentUser>,
    Path((device_id, conversation_id)): Path<(String, String)>,
) -> Result<Response, ApiError> {
    let conversation_id = required_path_value(conversation_id, "conversation_id")?;
    let relay_path = format!("/companion/conversations/{conversation_id}/ask-user-prompts");
    companion_relay(
        &state,
        &user,
        device_id,
        "companion_ask_user_prompts_request",
        relay_path.as_str(),
        "GET",
        json!({ "conversation_id": conversation_id, "limit": 100 }),
    )
    .await
}

pub(super) async fn submit_companion_ask_user_prompt(
    State(state): State<AppState>,
    Extension(user): Extension<CurrentUser>,
    Path((device_id, conversation_id, prompt_id)): Path<(String, String, String)>,
    Json(body): Json<SubmitCompanionAskUserPromptRequest>,
) -> Result<Response, ApiError> {
    let conversation_id = required_path_value(conversation_id, "conversation_id")?;
    let prompt_id = required_path_value(prompt_id, "prompt_id")?;
    let relay_path =
        format!("/companion/conversations/{conversation_id}/ask-user-prompts/{prompt_id}/submit");
    companion_relay(
        &state,
        &user,
        device_id,
        "companion_ask_user_submit_request",
        relay_path.as_str(),
        "POST",
        json!({
            "conversation_id": conversation_id,
            "prompt_id": prompt_id,
            "values": body.values,
            "selection": body.selection,
        }),
    )
    .await
}

pub(super) async fn cancel_companion_ask_user_prompt(
    State(state): State<AppState>,
    Extension(user): Extension<CurrentUser>,
    Path((device_id, conversation_id, prompt_id)): Path<(String, String, String)>,
) -> Result<Response, ApiError> {
    let conversation_id = required_path_value(conversation_id, "conversation_id")?;
    let prompt_id = required_path_value(prompt_id, "prompt_id")?;
    let relay_path =
        format!("/companion/conversations/{conversation_id}/ask-user-prompts/{prompt_id}/cancel");
    companion_relay(
        &state,
        &user,
        device_id,
        "companion_ask_user_cancel_request",
        relay_path.as_str(),
        "POST",
        json!({ "conversation_id": conversation_id, "prompt_id": prompt_id }),
    )
    .await
}

fn required_path_value(value: String, field: &str) -> Result<String, ApiError> {
    let value = value.trim().to_string();
    if value.is_empty() {
        Err(ApiError::bad_request(format!("{field} is required")))
    } else {
        Ok(value)
    }
}

fn optional_identifier(value: Option<String>, field: &str) -> Result<Option<String>, ApiError> {
    match value {
        Some(value) => {
            let value = value.trim().to_string();
            if value.is_empty() || value.len() > 128 {
                Err(ApiError::bad_request(format!("{field} is invalid")))
            } else {
                Ok(Some(value))
            }
        }
        None => Ok(None),
    }
}

fn required_body_text(
    value: Option<String>,
    field: &str,
    max_chars: usize,
) -> Result<String, ApiError> {
    let value = value
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
        .ok_or_else(|| ApiError::bad_request(format!("{field} is required")))?;
    if value.chars().count() > max_chars {
        return Err(ApiError::bad_request(format!("{field} is too long")));
    }
    Ok(value)
}

pub(super) async fn list_companion_approvals(
    State(state): State<AppState>,
    Extension(user): Extension<CurrentUser>,
    Path(device_id): Path<String>,
) -> Result<Response, ApiError> {
    companion_relay(
        &state,
        &user,
        device_id,
        "companion_approvals_request",
        "/companion/approvals",
        "GET",
        Value::Null,
    )
    .await
}

pub(super) async fn resolve_companion_approval(
    State(state): State<AppState>,
    Extension(user): Extension<CurrentUser>,
    Path((device_id, approval_id)): Path<(String, String)>,
    Json(body): Json<ResolveCompanionApprovalRequest>,
) -> Result<Response, ApiError> {
    let approval_id = approval_id.trim().to_string();
    if approval_id.is_empty() {
        return Err(ApiError::bad_request("approval_id is required"));
    }
    let decision = body
        .decision
        .map(|value| value.trim().to_string())
        .filter(|value| matches!(value.as_str(), "accept" | "acceptForSession" | "decline"))
        .ok_or_else(|| ApiError::bad_request("decision is invalid"))?;
    let relay_path = format!("/companion/approvals/{approval_id}/resolve");
    companion_relay(
        &state,
        &user,
        device_id,
        "companion_resolve_approval_request",
        relay_path.as_str(),
        "POST",
        json!({ "approval_id": approval_id, "decision": decision }),
    )
    .await
}

async fn companion_relay(
    state: &AppState,
    user: &CurrentUser,
    device_id: String,
    message_type: &str,
    path: &str,
    method: &str,
    body: Value,
) -> Result<Response, ApiError> {
    load_owned_device(state, user, device_id.as_str(), true).await?;
    let request = RelayRequest {
        message_type: message_type.to_string(),
        request_id: Uuid::new_v4().to_string(),
        owner_user_id: user.effective_owner_user_id().to_string(),
        device_id,
        workspace_id: String::new(),
        method: method.to_string(),
        path: path.to_string(),
        headers: BTreeMap::new(),
        body,
        platform_signature: None,
        platform_signature_key_id: None,
        platform_signature_alg: None,
        platform_timestamp: None,
        platform_nonce: None,
    };
    let client_session_id = user
        .token_jti
        .as_deref()
        .filter(|value| !value.trim().is_empty())
        .unwrap_or(user.user_id.as_str());
    let response = dispatch_companion_relay(
        state,
        request,
        COMPANION_RELAY_TIMEOUT.min(state.config.relay_request_timeout),
        client_session_id,
    )
    .await?;
    Ok(relay_response_to_http(response))
}

#[cfg(test)]
mod change_tests {
    use super::*;

    #[test]
    fn change_versions_are_exact_and_the_target_cannot_be_overridden() {
        let request = json!({
            "source_message_id":"msg", "operation_id":Uuid::new_v4(), "content":"Preview only",
            "mode":"record", "expected_task_version":i64::MAX.to_string(),
            "expected_requirement_version":"2", "expected_review_id":"0"
        });
        let valid = |body: Value| {
            serde_json::from_value::<TaskChange>(body).is_ok_and(|change| change.validate().is_ok())
        };
        assert!(valid(request.clone()));
        for (key, value) in [
            ("task_id", json!("different")),
            ("turn_id", json!("current")),
            ("owner_user_id", json!("other")),
            ("mode", json!("cancel")),
            ("expected_task_version", json!(9007199254740992_i64)),
            ("expected_task_version", json!("0")),
            ("expected_review_id", json!("01")),
            ("expected_requirement_version", json!("-1")),
            ("expected_task_version", json!("9223372036854775808")),
        ] {
            let mut bad = request.clone();
            bad[key] = value;
            assert!(!valid(bad), "{key}");
        }
    }
}
