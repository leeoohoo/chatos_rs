// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use async_trait::async_trait;
use chatos_ai_runtime::{
    AiRuntime, ContextualTurnRunner, MemoryContextComposer, MemoryEngineRecordWriter,
    MemoryRecordScope, MemoryRecordWriter, RuntimeContextAssertionProvider,
    RuntimeContextAssertionRequest, SaveRecordInput,
};
use chatos_local_agent_ports::{
    AuthoritativeConversationPage, AuthoritativeConversationRecord,
    LocalConversationTranscriptSource, LocalMemoryContextCacheStore, LocalMemoryOutboxRecord,
    LocalMemoryOutboxStore,
};
use futures::{stream, StreamExt};
use memory_engine_sdk::{
    CompactTurnsResponse, EngineRecord, MemoryEngineClient, ProjectHistoryMessage,
    ProjectHistoryPage, ProjectHistoryQuery, ProjectHistoryRequest,
    SdkGetTurnProcessRecordsRequest, SdkListCompactTurnsRequest, TurnProcessRecordsResponse,
    PROJECT_HISTORY_MESSAGE_CHARS, PROJECT_HISTORY_OPERATION,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{collections::HashMap, sync::Arc, time::Duration};

use crate::{LocalMemoryContextCache, LocalMemoryOutboxWriter, LocalMemorySyncWorker};

mod device;
pub use device::DeviceSummaryWorker;

const TRANSCRIPT_PROCESS_RECORD_CONCURRENCY: usize = 4;

pub struct LocalMemoryRuntimeServices {
    pub runner: ContextualTurnRunner,
    pub sync_worker: LocalMemorySyncWorker,
    pub transcript_source: Arc<dyn LocalConversationTranscriptSource>,
    pub project_history: LocalMemoryProjectHistory,
    pub source_id: String,
}

pub struct LocalMemoryProjectHistory(HistoryBackend);

enum HistoryBackend {
    Device(chatos_memory_core::LocalMemory),
    Remote(Box<RemoteHistory>),
}

struct RemoteHistory {
    client: MemoryEngineClient,
    assertion_provider: LocalConnectorRuntimeContextAssertionProvider,
    outbox: Arc<dyn LocalMemoryOutboxStore>,
    source_id: String,
}

impl LocalMemoryProjectHistory {
    pub(crate) fn device(&self) -> Option<chatos_memory_core::LocalMemory> {
        match &self.0 {
            HistoryBackend::Device(db) => Some(db.clone()),
            HistoryBackend::Remote(_) => None,
        }
    }

    pub(crate) async fn search(
        &self,
        tenant_id: &str,
        project_id: &str,
        agent_id: &str,
        thread_id: &str,
        lookup: ProjectHistoryQuery,
    ) -> Result<Value, String> {
        match &self.0 {
            HistoryBackend::Remote(remote) => {
                remote
                    .search(tenant_id, project_id, agent_id, thread_id, lookup)
                    .await
            }
            HistoryBackend::Device(db) => {
                if db.owner() != tenant_id {
                    return Err("project history owner mismatch".into());
                }
                let partition = format!(
                    "project:{}",
                    project_id.strip_prefix("project:").unwrap_or(project_id)
                );
                let page = db
                    .project_history(&partition, &lookup)
                    .await
                    .map_err(|e| e.to_string())?;
                serde_json::to_value(page).map_err(|e| e.to_string())
            }
        }
    }
}

impl RemoteHistory {
    async fn search(
        &self,
        tenant_id: &str,
        project_id: &str,
        agent_id: &str,
        thread_id: &str,
        lookup: ProjectHistoryQuery,
    ) -> Result<Value, String> {
        let terms: Vec<_> = lookup
            .query
            .as_deref()
            .unwrap_or_default()
            .split_whitespace()
            .collect();
        // Capture the queue before HTTP in case synchronization finishes during the request.
        let pending = if lookup.cursor.is_none() {
            self.outbox
                .find_pending_project_memory_records(
                    tenant_id,
                    &self.source_id,
                    project_id,
                    &terms,
                    lookup.message_id.as_deref(),
                )
                .await
                .map_err(|error| error.to_string())?
        } else {
            Vec::new()
        };
        let mut local = pending
            .into_iter()
            .filter_map(pending_history_message)
            .collect::<Vec<_>>();
        for message in &mut local {
            if let Some(query) = lookup.query.as_deref() {
                message.excerpt(query);
            } else {
                message.page_text(lookup.offset.unwrap_or(0), PROJECT_HISTORY_MESSAGE_CHARS);
            }
        }
        let remote = self
            .remote(tenant_id, project_id, agent_id, thread_id, lookup)
            .await;
        match remote {
            Ok(mut page) => {
                local.retain(|message| {
                    !page
                        .messages
                        .iter()
                        .any(|remote| remote.message_id == message.message_id)
                });
                let has_pending = !local.is_empty();
                local.append(&mut page.messages);
                Ok(
                    json!({"messages":local,"next_cursor":page.next_cursor,"includes_pending_local":has_pending}),
                )
            }
            Err(_) => Ok(
                json!({"messages":local,"next_cursor":null,"coverage":"pending_local_only",
                    "notice":"Memory Engine is unavailable. Only this device's pending records could be searched."}),
            ),
        }
    }

    async fn remote(
        &self,
        tenant_id: &str,
        project_id: &str,
        agent_id: &str,
        thread_id: &str,
        lookup: ProjectHistoryQuery,
    ) -> Result<ProjectHistoryPage, String> {
        let partition = format!(
            "project:{}",
            project_id.strip_prefix("project:").unwrap_or(project_id)
        );
        let agent = format!("agent:{agent_id}");
        let assertion = self
            .assertion_provider
            .issue(RuntimeContextAssertionRequest {
                source_id: &self.source_id,
                canonical_agent_subject_id: &agent,
                thread_id,
                project_partition_key: &partition,
                operation: PROJECT_HISTORY_OPERATION,
                tenant_id,
                principal_id: tenant_id,
            })
            .await?;
        self.client
            .search_project_history(&ProjectHistoryRequest {
                tenant_id: tenant_id.into(),
                source_id: self.source_id.clone(),
                project_id: project_id.into(),
                requesting_thread_id: thread_id.into(),
                runtime_context_assertion: assertion,
                lookup,
            })
            .await
    }
}

fn pending_history_message(record: LocalMemoryOutboxRecord) -> Option<ProjectHistoryMessage> {
    let payload: SaveRecordInput = serde_json::from_value(record.payload).ok()?;
    let metadata = payload.packed_metadata();
    let created_at = payload.created_at.or_else(|| {
        chrono::DateTime::from_timestamp_millis(record.created_at_unix_ms)
            .map(|value| value.to_rfc3339())
    })?;
    ProjectHistoryMessage::from_record(EngineRecord {
        id: record.record_id,
        thread_id: record.thread_id,
        tenant_id: record.tenant_id,
        source_id: record.source_id,
        record_type: "message".into(),
        role: payload.role,
        content: payload.content,
        created_at,
        metadata,
        structured_payload: None,
        external_record_id: None,
        summary_id: None,
        summarized_at: None,
        summary_status: "pending".into(),
    })
}

#[derive(Clone)]
struct LocalConnectorRuntimeContextAssertionProvider {
    client: MemoryEngineClient,
    endpoint: String,
}

#[derive(Serialize)]
struct LocalRuntimeContextAssertionRequest<'a> {
    runtime_kind: &'static str,
    project_id: Option<&'a str>,
    runtime_id: &'a str,
    operation: &'a str,
    source_id: &'a str,
    canonical_agent_subject_id: &'a str,
    thread_id: &'a str,
}

#[derive(Deserialize)]
struct LocalRuntimeContextAssertionResponse {
    runtime_context_assertion: String,
    source_id: String,
    canonical_agent_subject_id: String,
    thread_id: String,
    project_partition_key: String,
    runtime_identity_revision: String,
}

impl LocalConnectorRuntimeContextAssertionProvider {
    fn new(endpoint: String, client: MemoryEngineClient) -> Self {
        Self { client, endpoint }
    }
}

#[async_trait]
impl RuntimeContextAssertionProvider for LocalConnectorRuntimeContextAssertionProvider {
    async fn issue(&self, request: RuntimeContextAssertionRequest<'_>) -> Result<String, String> {
        let project_id = match request.project_partition_key {
            "__none__" => None,
            value => Some(
                value
                    .strip_prefix("project:")
                    .ok_or_else(|| "Memory project partition is not canonical".to_string())?,
            ),
        };
        let response: LocalRuntimeContextAssertionResponse = self
            .client
            .post_retryable_with_user_auth(
                self.endpoint.as_str(),
                &LocalRuntimeContextAssertionRequest {
                    runtime_kind: "local_agent",
                    project_id,
                    runtime_id: request.thread_id,
                    operation: request.operation,
                    source_id: request.source_id,
                    canonical_agent_subject_id: request.canonical_agent_subject_id,
                    thread_id: request.thread_id,
                },
            )
            .await
            .map_err(|error| format!("issue Memory runtime context assertion failed: {error}"))?;
        if response.runtime_context_assertion.trim().is_empty()
            || response.source_id != request.source_id
            || response.canonical_agent_subject_id != request.canonical_agent_subject_id
            || response.thread_id != request.thread_id
            || response.project_partition_key != request.project_partition_key
            || response.runtime_identity_revision.trim().is_empty()
        {
            return Err("Memory runtime context assertion scope mismatch".to_string());
        }
        Ok(response.runtime_context_assertion)
    }
}

#[derive(Clone)]
struct MemoryConversationTranscriptSource {
    client: Arc<dyn MemoryTranscriptClient>,
}

#[derive(Debug, Serialize, Deserialize)]
struct TranscriptCursor {
    before_turn_id: String,
}

#[async_trait]
trait MemoryTranscriptClient: Send + Sync {
    async fn list_compact_turns(
        &self,
        thread_id: &str,
        request: SdkListCompactTurnsRequest,
    ) -> Result<CompactTurnsResponse, String>;

    async fn get_turn_process_records(
        &self,
        thread_id: &str,
        turn_id: &str,
        request: SdkGetTurnProcessRecordsRequest,
    ) -> Result<TurnProcessRecordsResponse, String>;
}

#[async_trait]
impl MemoryTranscriptClient for MemoryEngineClient {
    async fn list_compact_turns(
        &self,
        thread_id: &str,
        request: SdkListCompactTurnsRequest,
    ) -> Result<CompactTurnsResponse, String> {
        self.list_compact_turns(thread_id, &request).await
    }

    async fn get_turn_process_records(
        &self,
        thread_id: &str,
        turn_id: &str,
        request: SdkGetTurnProcessRecordsRequest,
    ) -> Result<TurnProcessRecordsResponse, String> {
        self.get_turn_process_records(thread_id, turn_id, &request)
            .await
    }
}

#[async_trait]
impl LocalConversationTranscriptSource for MemoryConversationTranscriptSource {
    async fn list_conversation_records(
        &self,
        tenant_id: &str,
        thread_id: &str,
        conversation_id: &str,
        before_cursor: Option<&str>,
        limit: u32,
    ) -> Result<AuthoritativeConversationPage, String> {
        let cursor = before_cursor
            .map(serde_json::from_str::<TranscriptCursor>)
            .transpose()
            .map_err(|error| format!("Memory transcript cursor is invalid: {error}"))?;
        let page = self
            .client
            .list_compact_turns(
                thread_id,
                SdkListCompactTurnsRequest {
                    include_transcript: true,
                    tenant_id: tenant_id.to_string(),
                    conversation_id: Some(conversation_id.to_string()),
                    record_type: Some("message".to_string()),
                    limit: Some(i64::from(limit.clamp(1, 100))),
                    before_turn_id: cursor.map(|value| value.before_turn_id),
                },
            )
            .await?;
        let process_turn_ids = page
            .items
            .iter()
            .filter(|item| item.has_process && item.transcript_extras.is_none())
            .map(|item| item.turn_id.clone())
            .collect::<Vec<_>>();
        let process_pages = stream::iter(process_turn_ids)
            .map(|turn_id| async move {
                let response = self
                    .client
                    .get_turn_process_records(
                        thread_id,
                        turn_id.as_str(),
                        SdkGetTurnProcessRecordsRequest {
                            tenant_id: tenant_id.to_string(),
                            record_type: Some("message".to_string()),
                        },
                    )
                    .await;
                (turn_id, response)
            })
            .buffer_unordered(TRANSCRIPT_PROCESS_RECORD_CONCURRENCY)
            .collect::<Vec<_>>()
            .await;
        let mut unavailable_turn_ids = page.unavailable_turn_ids;
        let mut process_by_turn = HashMap::new();
        for (turn, result) in process_pages {
            match result {
                Ok(response) if response.turn_id == turn => {
                    process_by_turn.insert(turn, response.items);
                }
                _ => unavailable_turn_ids.push(turn),
            }
        }
        let mut records = Vec::new();
        let mut complete_turn_ids = Vec::new();
        for item in page.items {
            if item.has_process
                && item.transcript_extras.is_none()
                && !process_by_turn.contains_key(&item.turn_id)
            {
                continue;
            }
            records.push(item.user_record);
            if let Some(extras) = item.transcript_extras {
                complete_turn_ids.push(item.turn_id);
                records.extend(extras);
            } else {
                records.extend(process_by_turn.remove(&item.turn_id).unwrap_or_default());
            }
            if let Some(final_assistant) = item.final_assistant_record {
                records.push(final_assistant);
            }
        }
        let next_before_cursor = page
            .next_before
            .map(|before_turn_id| serde_json::to_string(&TranscriptCursor { before_turn_id }))
            .transpose()
            .map_err(|error| format!("encode Memory transcript cursor failed: {error}"))?;
        Ok(AuthoritativeConversationPage {
            unavailable_turn_ids,
            complete_turn_ids,
            records: records
                .into_iter()
                .map(|record| AuthoritativeConversationRecord {
                    record_id: record.id,
                    role: record.role,
                    content: record.content,
                    structured_payload: record.structured_payload,
                    metadata: record.metadata,
                    created_at: record.created_at,
                })
                .collect(),
            next_before_cursor,
        })
    }
}

/// Process-local retained Memory adapter. Authentication values are accepted
/// only as transient strings and this type deliberately implements neither
/// serialization nor debug formatting.
pub struct LocalMemoryRuntimeConfig {
    base_url: String,
    source_id: String,
    timeout: Duration,
    access_token: Option<String>,
}

impl LocalMemoryRuntimeConfig {
    pub fn new(
        base_url: impl Into<String>,
        source_id: impl Into<String>,
        timeout: Duration,
    ) -> Self {
        Self {
            base_url: base_url.into(),
            source_id: source_id.into(),
            timeout,
            access_token: None,
        }
    }

    pub fn with_access_token(mut self, access_token: Option<String>) -> Self {
        self.access_token = normalized(access_token);
        self
    }

    pub fn source_id(&self) -> &str {
        self.source_id.trim()
    }

    pub fn build_services<S>(
        &self,
        store: Arc<S>,
        tenant_id: impl Into<String>,
    ) -> Result<LocalMemoryRuntimeServices, String>
    where
        S: LocalMemoryOutboxStore + LocalMemoryContextCacheStore + 'static,
    {
        let source_id = required("Memory source_id", &self.source_id)?;
        self.access_token.as_ref().ok_or_else(|| {
            "Memory access token is required for runtime context assertion issuance".to_string()
        })?;
        let client = self.build_client()?;
        let assertion_provider = LocalConnectorRuntimeContextAssertionProvider::new(
            runtime_context_assertion_endpoint(&self.base_url)?,
            client.clone(),
        );
        let cache_store: Arc<dyn LocalMemoryContextCacheStore> = store.clone();
        let composer = MemoryContextComposer::from_client(client.clone())
            .with_runtime_context_assertion_provider(assertion_provider.clone())
            .with_resilient_cache(LocalMemoryContextCache::new(cache_store));
        let remote_writer: Arc<dyn MemoryRecordWriter> = Arc::new(
            MemoryEngineRecordWriter::from_client(
                client.clone(),
                MemoryRecordScope::per_record_tenant("tenant_id"),
            )
            .with_runtime_context_assertion_provider(assertion_provider.clone()),
        );
        let outbox_store: Arc<dyn LocalMemoryOutboxStore> = store;
        let outbox_writer =
            LocalMemoryOutboxWriter::new(Arc::clone(&outbox_store), source_id.clone())?;
        Ok(LocalMemoryRuntimeServices {
            runner: AiRuntime::builder()
                .with_memory_composer(composer)
                .with_record_writer(outbox_writer)
                .build_contextual_turn_runner(),
            sync_worker: LocalMemorySyncWorker::new(
                Arc::clone(&outbox_store),
                remote_writer,
                tenant_id,
            )?
            .with_lease_duration(
                self.timeout
                    .saturating_add(Duration::from_secs(5))
                    .max(Duration::from_secs(30)),
            )?,
            transcript_source: Arc::new(MemoryConversationTranscriptSource {
                client: Arc::new(client.clone()),
            }),
            project_history: LocalMemoryProjectHistory(HistoryBackend::Remote(Box::new(
                RemoteHistory {
                    client,
                    assertion_provider,
                    outbox: outbox_store,
                    source_id: source_id.clone(),
                },
            ))),
            source_id,
        })
    }

    fn build_client(&self) -> Result<MemoryEngineClient, String> {
        let base_url = required("Memory base_url", &self.base_url)?;
        let source_id = required("Memory source_id", &self.source_id)?;
        if self.timeout.is_zero() {
            return Err("Memory timeout must be greater than zero".to_string());
        }
        let http = reqwest::Client::builder()
            .timeout(self.timeout)
            .build()
            .map_err(|error| format!("build Memory HTTP client failed: {error}"))?;
        let mut client = MemoryEngineClient::new_direct_with_http_client(base_url, source_id, http);
        if let Some(access_token) = self.access_token.as_deref() {
            client = client
                .with_bearer_token(access_token)
                .with_bearer_token_refresh_endpoint(user_service_refresh_endpoint(&self.base_url)?);
        }
        Ok(client)
    }
}

fn user_service_refresh_endpoint(memory_base_url: &str) -> Result<String, String> {
    let mut url = reqwest::Url::parse(memory_base_url.trim())
        .map_err(|error| format!("Memory base_url is invalid: {error}"))?;
    let path = url.path().trim_end_matches('/');
    let prefix = path
        .find("/api/memory")
        .map(|index| &path[..index])
        .unwrap_or(path);
    url.set_path(&format!("{prefix}/api/user/auth/refresh"));
    url.set_query(None);
    url.set_fragment(None);
    Ok(url.to_string())
}

fn runtime_context_assertion_endpoint(memory_base_url: &str) -> Result<String, String> {
    let mut url = reqwest::Url::parse(memory_base_url.trim())
        .map_err(|error| format!("Memory base_url is invalid: {error}"))?;
    let path = url.path().trim_end_matches('/');
    let prefix = path
        .find("/api/memory")
        .map(|index| &path[..index])
        .unwrap_or(path);
    url.set_path(&format!("{prefix}/api/local/runtime-context-assertions"));
    url.set_query(None);
    url.set_fragment(None);
    Ok(url.to_string())
}

fn required(label: &str, value: &str) -> Result<String, String> {
    let value = value.trim();
    if value.is_empty() {
        Err(format!("{label} must not be empty"))
    } else {
        Ok(value.to_string())
    }
}

fn normalized(value: Option<String>) -> Option<String> {
    value.and_then(|value| {
        let value = value.trim().to_string();
        (!value.is_empty()).then_some(value)
    })
}

#[cfg(test)]
#[path = "memory_auth_tests.rs"]
mod auth_tests;

#[cfg(test)]
mod tests;
