// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use chatos_ai_runtime::{memory_context::DeviceMemory, MemoryScope};
use chatos_memory_core::{record_project, Error, LocalMemory, Scope};
use memory_engine_sdk::{
    ComposeContextError, ComposeContextResponse, RunThreadActiveSummaryResponse,
};

mod generation;
pub use generation::DeviceSummaryWorker;

#[derive(Clone)]
struct Device(LocalMemory);

impl LocalMemoryRuntimeServices {
    /// Explicit device-only assembly. Does not construct a Memory HTTP client, sign assertions,
    /// or need an access token. The existing outbox delivers only committed model steps here.
    pub fn on_device<S: LocalMemoryOutboxStore + 'static>(
        store: Arc<S>,
        db: LocalMemory,
    ) -> Result<Self, String> {
        let source_id = db.source().to_owned();
        let device = Arc::new(Device(db.clone()));
        let composer = MemoryContextComposer::on_device(source_id.clone(), device.clone());
        let writer = LocalMemoryOutboxWriter::new(store.clone(), source_id.clone())?;
        Ok(Self {
            runner: AiRuntime::builder()
                .with_memory_composer(composer)
                .with_record_writer(writer)
                .build_contextual_turn_runner(),
            sync_worker: LocalMemorySyncWorker::new(store, device.clone(), db.owner())?
                .with_source(source_id.clone()),
            transcript_source: device,
            project_history: LocalMemoryProjectHistory(HistoryBackend::Device(db)),
            source_id,
        })
    }
}
impl Device {
    fn scope(&self, s: &MemoryScope) -> Result<Scope, String> {
        if s.tenant_id != self.0.owner() || s.source_id != self.0.source() {
            return Err("device memory identity mismatch".into());
        }
        let agent = s
            .subject_id
            .as_deref()
            .and_then(|v| v.strip_prefix("agent:"))
            .ok_or("device memory requires an agent subject")?;
        let result = Scope {
            thread: s.thread_id.clone(),
            agent: agent.into(),
            project: s.project_partition_key()?,
        };
        result.key().map_err(|e| e.to_string())?;
        Ok(result)
    }
}

#[async_trait]
impl DeviceMemory for Device {
    async fn compose(
        &self,
        s: &MemoryScope,
    ) -> Result<ComposeContextResponse, ComposeContextError> {
        self.0
            .compose(
                &self.scope(s)?,
                s.current_turn_id.as_deref(),
                &s.model_capability_revision,
                s.policy
                    .as_ref()
                    .ok_or_else(|| "device compose needs an explicit model budget".to_string())?,
            )
            .await
            .map_err(|e| match e {
                Error::Stale => ComposeContextError::RecallChanged,
                _ => e.to_string().into(),
            })
    }
    async fn ensure_thread(&self, s: &MemoryScope, record: &SaveRecordInput) -> Result<(), String> {
        let scope = self.scope(s)?;
        let meta = record
            .metadata
            .as_ref()
            .ok_or("missing device memory metadata")?;
        if meta["tenant_id"].as_str() != Some(self.0.owner())
            || record_project(meta).map_err(|e| e.to_string())? != scope.project
        {
            return Err("device memory record does not match its scope".into());
        }
        self.0.ensure_scope(&scope).await.map_err(|e| e.to_string())
    }
    async fn request_summary(
        &self,
        s: &MemoryScope,
    ) -> Result<RunThreadActiveSummaryResponse, String> {
        let scope = self.scope(s)?;
        self.0
            .request_summary(&scope)
            .await
            .map_err(|e| e.to_string())?;
        Ok(RunThreadActiveSummaryResponse {
            thread_id: s.thread_id.clone(),
            accepted: true,
            running: false,
            completed: false,
            failed: false,
            job_run_id: None,
            generated: false,
            summary_id: None,
            source_record_count: 0,
            pending_before_count: None,
            pending_after_count: None,
            compacted: false,
            error_message: None,
        })
    }
}

#[async_trait]
impl MemoryRecordWriter for Device {
    async fn save_record(&self, input: SaveRecordInput) -> Result<(), String> {
        let mut meta = input.packed_metadata().ok_or("missing memory metadata")?;
        if meta["tenant_id"].as_str() != Some(self.0.owner()) {
            return Err("device memory owner mismatch".into());
        }
        // Model continuations/tool calls and reasoning records are never portable messages.
        if !matches!(input.role.as_str(), "user" | "assistant")
            || input.response_status.as_deref() == Some("tool_calls")
            || input
                .tool_calls
                .as_ref()
                .is_some_and(|v| !v.is_null() && v.as_array().is_none_or(|a| !a.is_empty()))
        {
            return Ok(());
        }
        if meta["tool_calls"].as_array().is_some_and(Vec::is_empty) {
            meta["tool_calls"] = Value::Null;
        }
        let scope = Scope {
            thread: input.conversation_id.clone(),
            agent: required("agent_id", meta["agent_id"].as_str().unwrap_or_default())?,
            project: record_project(&meta).map_err(|e| e.to_string())?,
        };
        // Background tasks can have no owning chat. Their private execution thread is still stable.
        if meta["conversation_id"].is_null() {
            meta["conversation_id"] = json!(scope.thread);
        }
        let mut id = input
            .message_id
            .ok_or("device memory needs a durable message id")?;
        let created_at = input
            .created_at
            .ok_or("device memory needs a durable timestamp")?;
        if meta["memory_projection_mutable"] == true {
            use sha2::{Digest, Sha256};
            meta["ui_message_id"] = json!(id);
            let identity = serde_json::to_vec(&(&id, &created_at, &input.role, &input.content))
                .map_err(|e| e.to_string())?;
            id = format!("projection-event:{:x}", Sha256::digest(identity));
        }
        let row = EngineRecord {
            id,
            thread_id: input.conversation_id,
            tenant_id: self.0.owner().to_owned(),
            source_id: self.0.source().to_owned(),
            external_record_id: None,
            role: input.role,
            record_type: "message".into(),
            content: input.content,
            metadata: Some(meta),
            structured_payload: None,
            summary_status: "pending".into(),
            summary_id: None,
            summarized_at: None,
            created_at,
        };
        self.0
            .import(&scope, &[row])
            .await
            .map_err(|e| e.to_string())?;
        Ok(())
    }
}

#[async_trait]
impl LocalConversationTranscriptSource for Device {
    fn local_history_owner(&self) -> Option<&str> {
        Some(self.0.owner())
    }

    async fn list_conversation_records(
        &self,
        owner: &str,
        thread: &str,
        conversation: &str,
        before: Option<&str>,
        limit: u32,
    ) -> Result<AuthoritativeConversationPage, String> {
        if owner != self.0.owner() {
            return Err("device memory owner mismatch".into());
        }
        let page = self
            .0
            .transcript(thread, conversation, before, limit)
            .await
            .map_err(|e| e.to_string())?;
        Ok(AuthoritativeConversationPage {
            records: page
                .records
                .into_iter()
                .map(|r| AuthoritativeConversationRecord {
                    record_id: r.id,
                    role: r.role,
                    content: r.content,
                    metadata: r.metadata,
                    created_at: r.created_at,
                    structured_payload: r.structured_payload,
                })
                .collect(),
            // Memory records contain visible text only, never complete UI turns.
            complete_turn_ids: Vec::new(),
            unavailable_turn_ids: Vec::new(),
            next_before_cursor: page.before,
        })
    }
}

#[cfg(test)]
mod tests;
