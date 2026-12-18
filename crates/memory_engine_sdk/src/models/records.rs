// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use serde::{Deserialize, Serialize};
use serde_json::Value;

use super::{default_pending, SdkUpsertThreadRequest};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EngineRecord {
    pub id: String,
    pub thread_id: String,
    pub tenant_id: String,
    pub source_id: String,
    pub external_record_id: Option<String>,
    pub role: String,
    pub record_type: String,
    pub content: String,
    pub structured_payload: Option<Value>,
    pub metadata: Option<Value>,
    #[serde(default = "default_pending")]
    pub summary_status: String,
    pub summary_id: Option<String>,
    pub summarized_at: Option<String>,
    pub created_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct UpsertRecordInput {
    pub id: String,
    pub external_record_id: Option<String>,
    pub role: String,
    pub record_type: String,
    pub content: String,
    pub structured_payload: Option<Value>,
    pub metadata: Option<Value>,
    pub created_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SdkBatchSyncRecordsRequest {
    pub tenant_id: String,
    pub project_partition_key: String,
    pub runtime_context_assertion: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub thread: Option<SdkUpsertThreadRequest>,
    pub records: Vec<UpsertRecordInput>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BatchSyncRecordsResponse {
    pub thread_id: String,
    pub received_count: usize,
    pub upserted_count: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SdkDeleteThreadRecordsRequest {
    pub tenant_id: String,
    pub record_type: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SdkCountThreadRecordsRequest {
    pub tenant_id: String,
    pub role: Option<String>,
    pub record_type: Option<String>,
    pub summary_status: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SdkListThreadRecordsRequest {
    pub tenant_id: String,
    pub project_id: Option<String>,
    #[serde(default)]
    pub project_id_missing: bool,
    pub conversation_id: Option<String>,
    #[serde(default)]
    pub conversation_id_missing: bool,
    pub role: Option<String>,
    pub record_type: Option<String>,
    pub summary_status: Option<String>,
    pub after_created_at: Option<String>,
    pub after_id: Option<String>,
    pub limit: Option<i64>,
    pub offset: Option<i64>,
    pub order: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SdkListCompactTurnsRequest {
    /// Include visible follow-ups and callbacks for this conversation in the same page.
    #[serde(default)]
    pub include_transcript: bool,
    pub tenant_id: String,
    pub conversation_id: Option<String>,
    pub record_type: Option<String>,
    pub limit: Option<i64>,
    pub before_turn_id: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SdkGetTurnProcessRecordsRequest {
    pub tenant_id: String,
    pub record_type: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SdkGetRecordRequest {
    pub tenant_id: String,
    pub thread_id: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CountThreadRecordsResponse {
    pub count: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ThreadRecordsPageResponse {
    pub items: Vec<EngineRecord>,
    pub total: i64,
    #[serde(default)]
    pub has_more: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TurnRecordSlice {
    /// Some (including an empty list) completes user_record and final_assistant_record.
    /// None means a compact-only response from a legacy server or caller.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub transcript_extras: Option<Vec<EngineRecord>>,
    pub turn_id: String,
    pub user_record: EngineRecord,
    pub final_assistant_record: Option<EngineRecord>,
    pub has_process: bool,
    pub tool_call_count: usize,
    pub thinking_count: usize,
    pub process_message_count: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CompactTurnsResponse {
    /// A scoped transcript can omit unreadable Turns while preserving its cursor.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub unavailable_turn_ids: Vec<String>,
    pub items: Vec<TurnRecordSlice>,
    pub has_more: bool,
    pub next_before: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TurnProcessRecordsResponse {
    pub turn_id: String,
    pub items: Vec<EngineRecord>,
}

#[cfg(test)]
mod tests {
    use super::{EngineRecord, SdkBatchSyncRecordsRequest, UpsertRecordInput};

    #[test]
    fn engine_record_defaults_summary_status_to_pending() {
        let record: EngineRecord = serde_json::from_value(serde_json::json!({
            "id": "rec-1",
            "thread_id": "thread-1",
            "tenant_id": "tenant-1",
            "source_id": "source-1",
            "external_record_id": null,
            "role": "user",
            "record_type": "message",
            "content": "hello",
            "structured_payload": null,
            "metadata": null,
            "summary_id": null,
            "summarized_at": null,
            "created_at": "2026-05-21T00:00:00Z"
        }))
        .expect("record");

        assert_eq!(record.summary_status, "pending");
    }

    #[test]
    fn batch_sync_accepts_an_embedded_thread_without_a_source_id() {
        let request: SdkBatchSyncRecordsRequest = serde_json::from_value(serde_json::json!({
            "tenant_id": "tenant-1",
            "project_partition_key": "__none__",
            "runtime_context_assertion": "assertion",
            "thread": {
                "tenant_id": "tenant-1",
                "subject_id": "agent:agent-1",
                "thread_type": "conversation",
                "external_thread_id": "thread-1",
                "title": null,
                "labels": ["memory-schema:v2", "agent:agent-1"],
                "metadata": null,
                "status": "active",
                "created_at": null,
                "updated_at": null,
                "archived_at": null
            },
            "records": []
        }))
        .expect("batch request with thread identity");

        assert_eq!(
            request
                .thread
                .as_ref()
                .map(|thread| thread.subject_id.as_str()),
            Some("agent:agent-1")
        );
    }

    #[test]
    fn record_write_contract_rejects_client_owned_summary_lifecycle() {
        let error = serde_json::from_value::<UpsertRecordInput>(serde_json::json!({
            "id": "rec-1",
            "external_record_id": null,
            "role": "assistant",
            "record_type": "message",
            "content": "done",
            "structured_payload": null,
            "metadata": null,
            "summary_status": "ignored",
            "created_at": "2026-11-05T00:00:00Z"
        }))
        .expect_err("summary lifecycle is server-owned");

        assert!(error.to_string().contains("summary_status"));
    }
}
