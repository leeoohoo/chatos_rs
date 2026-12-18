// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use uuid::Uuid;

use crate::models::{AuditEventRecord, CurrentUser};
use crate::state::AppState;

mod replay_targets;

use replay_targets::replay_plugin_management;

#[derive(Debug, Clone, Deserialize)]
pub struct QueueReplayRequest {
    pub service: String,
    pub stream: String,
    pub item_id: String,
    pub version: Option<i64>,
    pub reason: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct QueueReplayResponse {
    pub operation_id: String,
    pub service: String,
    pub stream: String,
    pub item_id: String,
    pub version: Option<i64>,
    pub event_enqueued: bool,
    pub dead_letter_archived: bool,
}

pub async fn replay(
    state: &AppState,
    environment: &str,
    user: &CurrentUser,
    authorization: &str,
    input: QueueReplayRequest,
) -> Result<QueueReplayResponse, String> {
    let environment = environment.trim();
    let service = input.service.trim();
    let stream = input.stream.trim();
    let item_id = input.item_id.trim();
    let reason = input.reason.trim();
    if environment.is_empty()
        || item_id.is_empty()
        || item_id.len() > 200
        || reason.len() < 8
        || reason.len() > 500
    {
        return Err("environment, item_id and an 8..500 character reason are required".to_string());
    }
    if !authorization.starts_with("Bearer ") {
        return Err("administrator bearer token is required for queue replay".to_string());
    }
    let release = state
        .store
        .get_active_release(environment)
        .await?
        .ok_or_else(|| format!("active configuration release not found for {environment}"))?;
    let operation_id = Uuid::new_v4().to_string();
    let replay = match (service, stream) {
        ("plugin-management", "catalog_sync") => {
            replay_plugin_management(
                state,
                &release.values,
                authorization,
                operation_id.as_str(),
                item_id,
                input.version,
                reason,
            )
            .await?
        }
        _ => {
            return Err(format!(
                "queue operation is not implemented for {service}/{stream}"
            ));
        }
    };
    let audit_action = "queue.dead_letter.replay";
    state
        .store
        .insert_audit(&AuditEventRecord {
            id: operation_id,
            environment: Some(environment.to_string()),
            action: audit_action.to_string(),
            actor_user_id: user.user_id.clone(),
            actor_display_name: user.display_name.clone(),
            release_id: Some(release.id),
            changed_keys: Vec::new(),
            detail: Some(json!({
                "service": service,
                "stream": stream,
                "item_id": item_id,
                "version": replay.version,
                "reason": reason,
                "event_enqueued": replay.event_enqueued,
                "dead_letter_archived": replay.dead_letter_archived,
            })),
            created_at: chrono::Utc::now().to_rfc3339(),
        })
        .await?;
    Ok(replay)
}

pub(crate) fn required_text(values: &BTreeMap<String, Value>, key: &str) -> Result<String, String> {
    values
        .get(key)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(str::to_string)
        .ok_or_else(|| format!("active configuration value {key} is required"))
}
