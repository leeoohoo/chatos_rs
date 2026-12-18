// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use memory_engine_sdk::{EngineRecord, TurnRecordSlice};
use serde_json::json;
use std::sync::{
    atomic::{AtomicUsize, Ordering},
    Mutex,
};

struct TranscriptClientFixture {
    compact_page: Mutex<Option<CompactTurnsResponse>>,
    process_pages: Mutex<HashMap<String, TurnProcessRecordsResponse>>,
    compact_requests: Mutex<Vec<SdkListCompactTurnsRequest>>,
}

struct ConcurrentTranscriptClientFixture {
    compact_page: Mutex<Option<CompactTurnsResponse>>,
    active_process_requests: AtomicUsize,
    peak_process_requests: AtomicUsize,
}

#[async_trait]
impl MemoryTranscriptClient for TranscriptClientFixture {
    async fn list_compact_turns(
        &self,
        _thread_id: &str,
        request: SdkListCompactTurnsRequest,
    ) -> Result<CompactTurnsResponse, String> {
        self.compact_requests.lock().unwrap().push(request);
        self.compact_page
            .lock()
            .unwrap()
            .take()
            .ok_or_else(|| "compact page already consumed".to_string())
    }

    async fn get_turn_process_records(
        &self,
        _thread_id: &str,
        turn_id: &str,
        _request: SdkGetTurnProcessRecordsRequest,
    ) -> Result<TurnProcessRecordsResponse, String> {
        self.process_pages
            .lock()
            .unwrap()
            .remove(turn_id)
            .ok_or_else(|| format!("missing process page for {turn_id}"))
    }
}

#[async_trait]
impl MemoryTranscriptClient for ConcurrentTranscriptClientFixture {
    async fn list_compact_turns(
        &self,
        _thread_id: &str,
        _request: SdkListCompactTurnsRequest,
    ) -> Result<CompactTurnsResponse, String> {
        self.compact_page
            .lock()
            .unwrap()
            .take()
            .ok_or_else(|| "compact page already consumed".to_string())
    }

    async fn get_turn_process_records(
        &self,
        _thread_id: &str,
        turn_id: &str,
        _request: SdkGetTurnProcessRecordsRequest,
    ) -> Result<TurnProcessRecordsResponse, String> {
        let active = self.active_process_requests.fetch_add(1, Ordering::SeqCst) + 1;
        self.peak_process_requests
            .fetch_max(active, Ordering::SeqCst);
        tokio::time::sleep(Duration::from_millis(10)).await;
        self.active_process_requests.fetch_sub(1, Ordering::SeqCst);
        Ok(TurnProcessRecordsResponse {
            turn_id: turn_id.to_string(),
            items: Vec::new(),
        })
    }
}

fn record(
    id: &str,
    turn_id: &str,
    conversation_id: &str,
    role: &str,
    content: &str,
    created_at: &str,
) -> EngineRecord {
    EngineRecord {
        id: id.to_string(),
        thread_id: "client-agent:agent:jiguli".to_string(),
        tenant_id: "tenant-1".to_string(),
        source_id: "chatos".to_string(),
        external_record_id: None,
        role: role.to_string(),
        record_type: "message".to_string(),
        content: content.to_string(),
        structured_payload: None,
        metadata: Some(json!({
            "conversation_id": conversation_id,
            "conversation_turn_id": turn_id,
        })),
        summary_status: "pending".to_string(),
        summary_id: None,
        summarized_at: None,
        created_at: created_at.to_string(),
    }
}

#[test]
fn validates_non_secret_memory_configuration() {
    let config = LocalMemoryRuntimeConfig::new(
        "http://127.0.0.1:8080",
        "local_agent",
        Duration::from_secs(1),
    );
    assert_eq!(config.source_id(), "local_agent");
    config.build_client().expect("client");

    let invalid = LocalMemoryRuntimeConfig::new(" ", "local_agent", Duration::from_secs(1));
    assert!(invalid.build_client().is_err());
}

#[test]
fn derives_user_service_refresh_endpoint_from_gateway_memory_url() {
    assert_eq!(
        user_service_refresh_endpoint("https://gateway.example/api/memory").expect("url"),
        "https://gateway.example/api/user/auth/refresh"
    );
    assert_eq!(
        user_service_refresh_endpoint("https://gateway.example/prefix/api/memory-engine/v1")
            .expect("url"),
        "https://gateway.example/prefix/api/user/auth/refresh"
    );
}

#[test]
fn derives_public_runtime_context_assertion_endpoint_from_gateway_memory_url() {
    assert_eq!(
        runtime_context_assertion_endpoint("https://gateway.example/api/memory").expect("url"),
        "https://gateway.example/api/local/runtime-context-assertions"
    );
    assert_eq!(
        runtime_context_assertion_endpoint(
            "https://gateway.example/prefix/api/memory-engine/v1?ignored=true"
        )
        .expect("url"),
        "https://gateway.example/prefix/api/local/runtime-context-assertions"
    );
}

#[tokio::test]
async fn transcript_pages_complete_interleaved_turns_with_their_user_messages() {
    let conversation_id = "conversation-1";
    let older_user = record(
        "older-user",
        "older-turn",
        conversation_id,
        "user",
        "older request",
        "2026-11-07T01:00:00Z",
    );
    let older_callback = record(
        "older-task-callback",
        "older-turn",
        conversation_id,
        "assistant",
        "older task cancelled",
        "2026-11-07T09:16:38Z",
    );
    let current_user = record(
        "current-user",
        "current-turn",
        conversation_id,
        "user",
        "current request",
        "2026-11-07T09:14:44Z",
    );
    let current_final = record(
        "current-final",
        "current-turn",
        conversation_id,
        "assistant",
        "current answer",
        "2026-11-07T09:17:16Z",
    );
    let fixture = Arc::new(TranscriptClientFixture {
        compact_page: Mutex::new(Some(CompactTurnsResponse {
            unavailable_turn_ids: Vec::new(),
            items: vec![
                TurnRecordSlice {
                    transcript_extras: None,
                    turn_id: "older-turn".to_string(),
                    user_record: older_user,
                    final_assistant_record: None,
                    has_process: true,
                    tool_call_count: 0,
                    thinking_count: 0,
                    process_message_count: 1,
                },
                TurnRecordSlice {
                    transcript_extras: None,
                    turn_id: "current-turn".to_string(),
                    user_record: current_user,
                    final_assistant_record: Some(current_final),
                    has_process: false,
                    tool_call_count: 0,
                    thinking_count: 0,
                    process_message_count: 0,
                },
            ],
            has_more: true,
            next_before: Some("older-turn".to_string()),
        })),
        process_pages: Mutex::new(HashMap::from([(
            "older-turn".to_string(),
            TurnProcessRecordsResponse {
                turn_id: "older-turn".to_string(),
                items: vec![older_callback],
            },
        )])),
        compact_requests: Mutex::new(Vec::new()),
    });
    let source = MemoryConversationTranscriptSource {
        client: fixture.clone(),
    };

    let page = source
        .list_conversation_records(
            "tenant-1",
            "client-agent:agent:jiguli",
            conversation_id,
            None,
            10,
        )
        .await
        .expect("complete transcript page");

    assert_eq!(
        page.records
            .iter()
            .filter(|record| record.role == "user")
            .map(|record| record.record_id.as_str())
            .collect::<Vec<_>>(),
        ["older-user", "current-user"]
    );
    assert!(page
        .records
        .iter()
        .any(|record| record.record_id == "older-task-callback"));
    let cursor: TranscriptCursor =
        serde_json::from_str(page.next_before_cursor.as_deref().expect("next cursor"))
            .expect("decode cursor");
    assert_eq!(cursor.before_turn_id, "older-turn");
    let requests = fixture.compact_requests.lock().unwrap();
    assert_eq!(
        requests[0].conversation_id.as_deref(),
        Some(conversation_id)
    );
    assert_eq!(requests[0].limit, Some(10));
}

#[tokio::test]
async fn legacy_process_failure_excludes_only_the_failed_turn_and_preserves_the_cursor() {
    let items = ["bad", "good"]
        .into_iter()
        .map(|id| TurnRecordSlice {
            turn_id: id.into(),
            user_record: record(id, id, "c", "user", id, "2026-11-07T10:00:00Z"),
            final_assistant_record: None,
            transcript_extras: None,
            has_process: true,
            tool_call_count: 1,
            thinking_count: 0,
            process_message_count: 1,
        })
        .collect();
    let fixture = Arc::new(TranscriptClientFixture {
        compact_page: Mutex::new(Some(CompactTurnsResponse {
            unavailable_turn_ids: vec![],
            items,
            has_more: true,
            next_before: Some("bad".into()),
        })),
        process_pages: Mutex::new(HashMap::from([(
            "good".into(),
            TurnProcessRecordsResponse {
                turn_id: "good".into(),
                items: vec![],
            },
        )])),
        compact_requests: Mutex::new(Vec::new()),
    });
    let source = MemoryConversationTranscriptSource { client: fixture };
    let page = source
        .list_conversation_records("tenant-1", "client-agent:agent:jiguli", "c", None, 10)
        .await
        .unwrap();
    assert_eq!(page.unavailable_turn_ids, ["bad"]);
    assert_eq!(page.records.len(), 1);
    assert_eq!(page.records[0].record_id, "good");
    assert!(page.next_before_cursor.unwrap().contains("bad"));
}

#[tokio::test]
async fn transcript_process_records_use_bounded_concurrency() {
    let conversation_id = "conversation-1";
    let items = (0..10)
        .map(|index| {
            let turn_id = format!("turn-{index}");
            TurnRecordSlice {
                transcript_extras: None,
                turn_id: turn_id.clone(),
                user_record: record(
                    &format!("user-{index}"),
                    &turn_id,
                    conversation_id,
                    "user",
                    "request",
                    "2026-11-07T01:00:00Z",
                ),
                final_assistant_record: None,
                has_process: true,
                tool_call_count: 0,
                thinking_count: 0,
                process_message_count: 1,
            }
        })
        .collect();
    let fixture = Arc::new(ConcurrentTranscriptClientFixture {
        compact_page: Mutex::new(Some(CompactTurnsResponse {
            unavailable_turn_ids: Vec::new(),
            items,
            has_more: false,
            next_before: None,
        })),
        active_process_requests: AtomicUsize::new(0),
        peak_process_requests: AtomicUsize::new(0),
    });
    let source = MemoryConversationTranscriptSource {
        client: fixture.clone(),
    };

    source
        .list_conversation_records(
            "tenant-1",
            "client-agent:agent:jiguli",
            conversation_id,
            None,
            10,
        )
        .await
        .expect("read transcript");

    let peak = fixture.peak_process_requests.load(Ordering::SeqCst);
    assert!(peak > 1);
    assert!(peak <= TRANSCRIPT_PROCESS_RECORD_CONCURRENCY);
}

#[tokio::test]
async fn complete_transcript_reads_ten_turns_with_followups_in_one_request() {
    let items = (0..10).map(|index| {
        let turn = format!("turn-{index}");
        let message = |id: &str, role: &str| record(
            &format!("{id}-{index}"), &turn, "conversation-1", role, id,
            "2026-11-07T01:00:00Z",
        );
        serde_json::from_value(json!({
            "turn_id": turn,
            "user_record": message("user", "user"),
            "final_assistant_record": message("final", "assistant"),
            "transcript_extras": [message("guide", "user"), message("callback", "assistant")],
            "has_process": true, "tool_call_count": 1, "thinking_count": 0, "process_message_count": 2
        })).unwrap()
    }).collect();
    let fixture = Arc::new(TranscriptClientFixture {
        compact_page: Mutex::new(Some(CompactTurnsResponse {
            unavailable_turn_ids: Vec::new(),
            items,
            has_more: true,
            next_before: Some("turn-0".into()),
        })),
        process_pages: Mutex::new(HashMap::new()),
        compact_requests: Mutex::new(Vec::new()),
    });
    let source = MemoryConversationTranscriptSource {
        client: fixture.clone(),
    };
    let page = source
        .list_conversation_records(
            "tenant-1",
            "client-agent:agent:jiguli",
            "conversation-1",
            Some(r#"{"before_turn_id":"turn-10"}"#),
            10,
        )
        .await
        .unwrap();
    assert_eq!(page.records.len(), 40);
    assert_eq!(page.records[1].record_id, "guide-0");
    assert_eq!(page.records[2].record_id, "callback-0");
    let queries = fixture.compact_requests.lock().unwrap();
    assert_eq!(queries.len(), 1);
    assert_eq!(queries[0].before_turn_id.as_deref(), Some("turn-10"));
    assert_eq!(
        serde_json::to_value(&queries[0]).unwrap()["include_transcript"],
        true
    );
}
