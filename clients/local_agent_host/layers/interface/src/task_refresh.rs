// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use serde::{Deserialize, Serialize};

/// Read-only policy for this graph snapshot. The client owns the subscription,
/// outstanding request and remaining retry count.
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
pub struct LocalTaskGraphRefreshPolicy {
    pub has_active_tasks: bool,
    pub realtime_interval_ms: u32,
    pub fallback_interval_ms: u32,
    pub empty_retry_interval_ms: u32,
    pub empty_retry_limit: u8,
}

/// Timeline data only. Run and Turn IDs include visible prerequisites so a
/// dependent launcher can refresh before its inspector has been opened.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct LocalMessageTaskGraphSummary {
    pub owner_user_id: String,
    pub source_conversation_id: String,
    pub source_turn_id: String,
    pub source_user_message_id: Option<String>,
    pub preferred_task_id: Option<String>,
    pub display_statuses: Vec<String>,
    pub run_ids: Vec<String>,
    pub task_turn_ids: Vec<String>,
    pub refresh_policy: LocalTaskGraphRefreshPolicy,
}

/// Only fields shown by the delivery list. Details remain behind the task lookup.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct LocalDeliveryTask {
    pub owner_user_id: String,
    pub graph_id: String,
    pub task_id: String,
    pub title: String,
    pub input: serde_json::Value,
    pub status: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display_status: Option<String>,
    pub version: u64,
    pub updated_at_unix_ms: i64,
    pub result_summary: Option<String>,
}
