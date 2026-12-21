// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use async_trait::async_trait;
use chatos_ai_runtime::{MemoryContextCache, MemoryRecordWriter, MemoryScope, SaveRecordInput};
use chatos_local_agent_ports::{
    ClientStorageError, LocalMemoryContextCacheStore, LocalMemoryOutboxStore, LocalMemoryRunClaim,
};
use chrono::{DateTime, Utc};
use memory_engine_sdk::ComposeContextResponse;
use serde_json::Value;
use std::{sync::Arc, time::Duration};
use thiserror::Error;
use uuid::Uuid;

type SyncClock = Arc<dyn Fn() -> Result<i64, String> + Send + Sync>;
pub(super) const MEMORY_CONTEXT_CACHE_TTL: Duration = Duration::from_secs(5 * 60);

#[derive(Clone)]
pub struct LocalMemoryContextCache {
    store: Arc<dyn LocalMemoryContextCacheStore>,
    clock: SyncClock,
}

impl LocalMemoryContextCache {
    pub fn new(store: Arc<dyn LocalMemoryContextCacheStore>) -> Self {
        Self::with_clock(store, Arc::new(system_now_unix_ms))
    }

    pub fn with_clock(store: Arc<dyn LocalMemoryContextCacheStore>, clock: SyncClock) -> Self {
        Self { store, clock }
    }
}

#[async_trait]
impl MemoryContextCache for LocalMemoryContextCache {
    async fn load(&self, scope: &MemoryScope) -> Result<Option<ComposeContextResponse>, String> {
        let key = scope_cache_key(scope)?;
        self.store
            .get_memory_context_cache(&key)
            .await
            .map_err(|error| error.to_string())?
            .filter(|entry| {
                let now = (self.clock)().unwrap_or(i64::MAX);
                let age = now.saturating_sub(entry.refreshed_at_unix_ms);
                age >= 0
                    && age <= MEMORY_CONTEXT_CACHE_TTL.as_millis() as i64
                    && entry.current_message_high_water == entry.cached_message_high_water
            })
            .map(|entry| {
                serde_json::from_value(entry.response)
                    .map_err(|error| format!("decode local Memory context cache failed: {error}"))
            })
            .transpose()
    }

    async fn store(
        &self,
        scope: &MemoryScope,
        response: &ComposeContextResponse,
    ) -> Result<(), String> {
        let key = scope_cache_key(scope)?;
        let response = serde_json::to_value(response)
            .map_err(|error| format!("encode local Memory context cache failed: {error}"))?;
        self.store
            .put_memory_context_cache(
                &key,
                &scope.tenant_id,
                &scope.source_id,
                &scope.thread_id,
                &response,
                (self.clock)()?,
            )
            .await
            .map_err(|error| error.to_string())
    }
}

#[derive(Clone)]
pub struct LocalMemoryOutboxWriter {
    store: Arc<dyn LocalMemoryOutboxStore>,
    source_id: String,
    clock: SyncClock,
}

impl LocalMemoryOutboxWriter {
    pub fn new(
        store: Arc<dyn LocalMemoryOutboxStore>,
        source_id: impl Into<String>,
    ) -> Result<Self, String> {
        Self::with_clock(store, source_id, Arc::new(system_now_unix_ms))
    }

    pub fn with_clock(
        store: Arc<dyn LocalMemoryOutboxStore>,
        source_id: impl Into<String>,
        clock: SyncClock,
    ) -> Result<Self, String> {
        let source_id = source_id.into().trim().to_string();
        if source_id.is_empty() {
            return Err("Memory outbox source_id must not be empty".to_string());
        }
        Ok(Self {
            store,
            source_id,
            clock,
        })
    }
}

#[async_trait]
impl MemoryRecordWriter for LocalMemoryOutboxWriter {
    async fn save_record(&self, mut input: SaveRecordInput) -> Result<(), String> {
        let now_unix_ms = (self.clock)()?;
        if input.created_at.is_none() {
            input.created_at = Some(
                DateTime::<Utc>::from_timestamp_millis(now_unix_ms)
                    .ok_or_else(|| "Memory outbox clock is outside the RFC 3339 range".to_string())?
                    .to_rfc3339(),
            );
        }
        let record_id = required(input.message_id.as_deref(), "message_id")?.to_string();
        let thread_id =
            required(Some(input.conversation_id.as_str()), "conversation_id")?.to_string();
        let tenant_id = input
            .metadata
            .as_ref()
            .and_then(|metadata| metadata.get("tenant_id"))
            .and_then(Value::as_str);
        let tenant_id = required(tenant_id, "metadata.tenant_id")?.to_string();
        // This is local transaction provenance, never remote Memory metadata.
        let step_claim = input
            .metadata
            .as_mut()
            .and_then(Value::as_object_mut)
            .and_then(|metadata| metadata.remove("local_agent_step_claim"))
            .map(serde_json::from_value::<LocalMemoryRunClaim>)
            .transpose()
            .map_err(|error| format!("decode Memory step claim failed: {error}"))?;
        let payload = serde_json::to_value(input)
            .map_err(|error| format!("serialize Memory outbox record failed: {error}"))?;
        if let Some(claim) = step_claim {
            let stage = |now| {
                self.store.stage_step_memory_record(
                    &claim,
                    &record_id,
                    &tenant_id,
                    &self.source_id,
                    &thread_id,
                    &payload,
                    now,
                )
            };
            let result = match stage(now_unix_ms).await {
                Err(ClientStorageError::WriteUnavailable(_)) => stage((self.clock)()?).await,
                result => result,
            };
            return result.map_err(|error| error.to_string());
        }
        self.store
            .enqueue_memory_record(
                &record_id,
                &tenant_id,
                &self.source_id,
                &thread_id,
                &payload,
                now_unix_ms,
            )
            .await
            .map(|_| ())
            .map_err(|error| error.to_string())
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MemorySyncTick {
    Idle,
    Synced { record_id: String },
    RetryScheduled { record_id: String, retry_at: i64 },
}

#[derive(Debug, Error)]
pub enum LocalMemorySyncError {
    #[error(transparent)]
    Storage(#[from] ClientStorageError),
    #[error("Memory sync clock failed: {0}")]
    Clock(String),
}

#[derive(Clone)]
pub struct LocalMemorySyncWorker {
    store: Arc<dyn LocalMemoryOutboxStore>,
    remote: Arc<dyn MemoryRecordWriter>,
    expected_source: Option<String>,
    tenant_id: String,
    clock: SyncClock,
    lease_duration: Duration,
    #[cfg(test)]
    pub(crate) fail_next_deadline: std::sync::Arc<std::sync::atomic::AtomicBool>,
}

impl LocalMemorySyncWorker {
    pub fn new(
        store: Arc<dyn LocalMemoryOutboxStore>,
        remote: Arc<dyn MemoryRecordWriter>,
        tenant_id: impl Into<String>,
    ) -> Result<Self, String> {
        Self::with_clock(store, remote, tenant_id, Arc::new(system_now_unix_ms))
    }

    pub fn with_clock(
        store: Arc<dyn LocalMemoryOutboxStore>,
        remote: Arc<dyn MemoryRecordWriter>,
        tenant_id: impl Into<String>,
        clock: SyncClock,
    ) -> Result<Self, String> {
        let tenant_id = tenant_id.into();
        let tenant_id = tenant_id.trim();
        if tenant_id.is_empty() || tenant_id.len() > 256 || tenant_id.chars().any(char::is_control)
        {
            return Err("Memory sync tenant id must be 1..=256 non-control characters".to_string());
        }
        Ok(Self {
            store,
            remote,
            expected_source: None,
            tenant_id: tenant_id.to_string(),
            clock,
            lease_duration: Duration::from_secs(60),
            #[cfg(test)]
            fail_next_deadline: Default::default(),
        })
    }

    pub(crate) fn with_source(mut self, source: String) -> Self {
        self.expected_source = Some(source);
        self
    }

    pub fn with_lease_duration(mut self, lease_duration: Duration) -> Result<Self, String> {
        if lease_duration < Duration::from_secs(1) {
            return Err("Memory sync lease must be at least one second".to_string());
        }
        self.lease_duration = lease_duration;
        Ok(self)
    }

    pub(crate) fn tenant_id(&self) -> &str {
        &self.tenant_id
    }

    pub(crate) fn outbox_revision(&self) -> u64 {
        self.store.memory_outbox_revision()
    }

    pub(crate) async fn wait_for_outbox_revision(
        &self,
        observed_revision: u64,
    ) -> Result<u64, LocalMemorySyncError> {
        Ok(self
            .store
            .wait_for_memory_outbox_revision(observed_revision)
            .await?)
    }

    pub async fn run_once(&self) -> Result<MemorySyncTick, LocalMemorySyncError> {
        let now = (self.clock)().map_err(LocalMemorySyncError::Clock)?;
        let lease_ms = i64::try_from(self.lease_duration.as_millis()).unwrap_or(i64::MAX);
        let claim_token = Uuid::new_v4().to_string();
        let Some(record) = self
            .store
            .claim_next_memory_record(
                &self.tenant_id,
                &claim_token,
                now,
                now.saturating_add(lease_ms),
            )
            .await?
        else {
            return Ok(MemorySyncTick::Idle);
        };
        let input: SaveRecordInput = match serde_json::from_value(record.payload.clone()) {
            Ok(input) => input,
            Err(error) => {
                let completed_at = (self.clock)().map_err(LocalMemorySyncError::Clock)?;
                return self
                    .schedule_retry(
                        &record,
                        &claim_token,
                        &format!("decode durable Memory record failed: {error}"),
                        completed_at,
                    )
                    .await;
            }
        };
        if let Some(source) = &self.expected_source {
            if record.source_id != *source
                || record.tenant_id != self.tenant_id
                || record.thread_id != input.conversation_id
                || input.message_id.as_deref() != Some(&record.record_id)
            {
                return self
                    .schedule_retry(
                        &record,
                        &claim_token,
                        "device memory outbox identity mismatch",
                        (self.clock)().map_err(LocalMemorySyncError::Clock)?,
                    )
                    .await;
            }
        }
        let result = self.remote.save_record(input).await;
        let completed_at = (self.clock)().map_err(LocalMemorySyncError::Clock)?;
        match result {
            Ok(()) => {
                self.store
                    .complete_memory_record(
                        &record.source_id,
                        &record.record_id,
                        &claim_token,
                        record.version,
                        completed_at,
                    )
                    .await?;
                Ok(MemorySyncTick::Synced {
                    record_id: record.record_id,
                })
            }
            Err(error) => {
                self.schedule_retry(&record, &claim_token, &error, completed_at)
                    .await
            }
        }
    }

    async fn schedule_retry(
        &self,
        record: &chatos_local_agent_ports::LocalMemoryOutboxRecord,
        claim_token: &str,
        error: &str,
        completed_at_unix_ms: i64,
    ) -> Result<MemorySyncTick, LocalMemorySyncError> {
        let retry_at = completed_at_unix_ms.saturating_add(retry_delay_ms(record.attempt_count));
        self.store
            .retry_memory_record(
                &record.source_id,
                &record.record_id,
                claim_token,
                record.version,
                error,
                retry_at,
                completed_at_unix_ms,
            )
            .await?;
        Ok(MemorySyncTick::RetryScheduled {
            record_id: record.record_id.clone(),
            retry_at,
        })
    }

    pub async fn next_retry_at(&self) -> Result<Option<i64>, LocalMemorySyncError> {
        #[cfg(test)]
        if self
            .fail_next_deadline
            .swap(false, std::sync::atomic::Ordering::SeqCst)
        {
            return Err(LocalMemorySyncError::Storage(
                ClientStorageError::InvalidState(
                    "one simulated outbox deadline read failure".into(),
                ),
            ));
        }
        Ok(self.store.next_memory_retry_at(&self.tenant_id).await?)
    }
}

fn retry_delay_ms(completed_attempts: u32) -> i64 {
    let shift = completed_attempts.min(9);
    5_000_i64
        .saturating_mul(1_i64 << shift)
        .min(30 * 60 * 1_000)
}

fn scope_cache_key(scope: &MemoryScope) -> Result<String, String> {
    serde_json::to_string(scope)
        .map_err(|error| format!("encode Memory scope cache key failed: {error}"))
}

fn required<'a>(value: Option<&'a str>, label: &str) -> Result<&'a str, String> {
    value
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .ok_or_else(|| format!("Memory record {label} is required"))
}

fn system_now_unix_ms() -> Result<i64, String> {
    let duration = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_err(|error| error.to_string())?;
    i64::try_from(duration.as_millis()).map_err(|_| "Unix time overflow".to_string())
}
