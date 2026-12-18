// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use serde::{Deserialize, Serialize};

pub const MEMORY_REVIEW_READ_OPERATION: &str = "memory_review_read";
pub const MEMORY_REVIEW_WRITE_OPERATION: &str = "memory_review_write";
pub const MEMORY_RECALL_EPOCH_OPERATION: &str = "memory_recall_epoch";

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MemoryReviewContext {
    pub tenant_id: String,
    pub source_id: String,
    pub thread_id: String,
    pub context_project_subject_id: Option<String>,
    pub runtime_context_assertion: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MemoryReviewScope {
    Thread,
    Project,
    Agent,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MemoryReviewRequest {
    pub context: MemoryReviewContext,
    pub scope: MemoryReviewScope,
    pub fact_key: Option<String>,
    pub as_of: Option<String>,
    pub limit: Option<i64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MemoryReviewFact {
    pub fact_id: String,
    pub fact_key: String,
    pub value: serde_json::Value,
    pub observed_at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_at: Option<String>,
    pub recorded_at: String,
    pub confidence: String,
    pub state: String,
    pub replaces: Vec<String>,
    pub conflicts_with: Vec<String>,
    pub equivalent_to: Vec<String>,
    pub source_refs: Vec<String>,
    pub revision: i64,
    pub corrected: bool,
    pub pinned: bool,
    pub deprioritized: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum MemoryReviewAction {
    Correct { replacement: String },
    ClearCorrection,
    Pin,
    Unpin,
    Deprioritize,
    RestorePriority,
    Forget,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MemoryReviewWriteRequest {
    pub context: MemoryReviewContext,
    pub scope: MemoryReviewScope,
    pub fact_id: String,
    pub operation_id: String,
    pub expected_revision: i64,
    pub action: MemoryReviewAction,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MemoryReviewReceipt {
    pub operation_id: String,
    pub revision: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MemoryRecallEpoch {
    pub recall_epoch: i64,
}
