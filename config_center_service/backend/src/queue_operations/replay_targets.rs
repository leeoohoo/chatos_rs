use serde_json::json;

use super::*;

#[derive(Debug, Deserialize)]
struct PluginManagementReplayResponse {
    operation_id: String,
    marketplace_id: String,
    version: i64,
    event_enqueued: bool,
    dead_letter_archived: bool,
}

pub(super) async fn replay_plugin_management(
    state: &AppState,
    authorization: &str,
    operation_id: &str,
    marketplace_id: &str,
    version: Option<i64>,
    reason: &str,
) -> Result<QueueReplayResponse, String> {
    let version = version.filter(|value| *value > 0).ok_or_else(|| {
        "positive dead-letter version is required for Plugin Catalog replay".to_string()
    })?;
    let base_url = chatos_service_runtime::env_text("CONFIG_CENTER_PLUGIN_MANAGEMENT_BASE_URL")
        .unwrap_or_else(|| "http://127.0.0.1:39260/api".into());
    let response = state
        .http_client()
        .post(format!(
            "{}/admin/queue-operations/catalog-sync/replay",
            base_url.trim_end_matches('/')
        ))
        .header("authorization", authorization)
        .json(&json!({
            "operation_id": operation_id,
            "marketplace_id": marketplace_id,
            "version": version,
            "reason": reason,
        }))
        .send()
        .await
        .map_err(|err| format!("Plugin Management replay request failed: {err}"))?;
    if !response.status().is_success() {
        let status = response.status();
        let detail = response.text().await.unwrap_or_default();
        return Err(format!(
            "Plugin Management rejected queue replay with {status}: {}",
            detail.chars().take(500).collect::<String>()
        ));
    }
    let plugin_replay = response
        .json::<PluginManagementReplayResponse>()
        .await
        .map_err(|err| format!("decode Plugin Management replay response failed: {err}"))?;
    if plugin_replay.operation_id != operation_id
        || plugin_replay.marketplace_id != marketplace_id
        || plugin_replay.version != version
        || !plugin_replay.event_enqueued
    {
        return Err("Plugin Management replay response identity mismatch".to_string());
    }
    Ok(QueueReplayResponse {
        operation_id: operation_id.to_string(),
        service: "plugin-management".to_string(),
        stream: "catalog_sync".to_string(),
        item_id: marketplace_id.to_string(),
        version: Some(version),
        event_enqueued: true,
        dead_letter_archived: plugin_replay.dead_letter_archived,
    })
}
