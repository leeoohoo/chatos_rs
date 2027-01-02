// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use serde::{Deserialize, Serialize};

/// Private Host-to-platform proof. Never return command text, environment or logs.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct LegacyTerminalLaunch {
    pub run_id: String,
    pub terminal_id: String,
    pub path: String,
    pub executable: String,
    pub arguments_sha256: String,
    pub claimed_at_ms: i64,
    pub completed_at_ms: i64,
}

/// Only fields intended for the inspector. Never serialize tool payloads here.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct LocalTaskRunEvidence {
    pub run_id: String,
    pub task_id: String,
    pub process_entries: Vec<LocalTaskProcessEntry>,
    pub acceptance: LocalTaskAcceptanceProgress,
    pub capability_usage: Option<serde_json::Value>,
    pub review_error: Option<String>,
    /// Last message accepted for this attempt and last one included in a claim.
    /// A claim is not proof that a tool ran or a business goal was met.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub queued_context_revision: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub claimed_context_revision: Option<i64>,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum LocalTaskProcessKind {
    Append,
    Replace,
    Checkpoint,
    InspectionRequested,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct LocalTaskProcessEntry {
    pub id: String,
    pub kind: LocalTaskProcessKind,
    pub created_at_unix_ms: i64,
    pub heading: Option<String>,
    pub content: Option<String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct LocalTaskAcceptanceProgress {
    pub checks: Vec<LocalTaskAcceptanceCheck>,
    pub passed: usize,
    pub applicable: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct LocalTaskAcceptanceCheck {
    pub criterion_index: usize,
    pub criterion: String,
    pub status: String,
    pub evidence: String,
}
