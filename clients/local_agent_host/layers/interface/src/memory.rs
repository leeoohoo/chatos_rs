// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use crate::validate_identifier;
use serde::{Deserialize, Serialize};

/// Only the normalized execution context can select a group memory partition.
/// The participant still uses the original Contact identity for authorization.
pub fn group_memory_identity(input: &serde_json::Value) -> Option<&str> {
    if input["agent_direct_message_id"].is_string() {
        let identity = input.get("agent_identity")?;
        let id = identity.get("group_memory_id")?.as_str()?;
        let digest = id.strip_prefix("group-")?;
        return (identity["agent_id"] == input["agent_id"]
            && digest.len() == 64
            && digest.bytes().all(|c| c.is_ascii_hexdigit()))
        .then_some(id);
    }
    let context = input.get("agent_execution_context")?;
    let room = context.get("room_id")?.as_str()?;
    let project = context.get("project_id")?.as_str()?;
    let id = context.get("group_memory_id")?.as_str()?;
    let digest = id.strip_prefix("group-")?;
    (project.strip_prefix("group:") == Some(room)
        && digest.len() == 64
        && digest.bytes().all(|c| c.is_ascii_hexdigit()))
    .then_some(id)
}

/// Local compose payload safety bound, never a model capacity or API parameter.
pub const MAX_DEVICE_COMPOSE_TOKENS: usize = 2_000_000;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct GetMemorySyncStatusCommand {
    pub tenant_id: String,
    pub source_id: String,
}

impl GetMemorySyncStatusCommand {
    pub fn validate(&self) -> Result<(), String> {
        validate_identifier("tenant_id", &self.tenant_id)?;
        validate_identifier("source_id", &self.source_id)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct LocalMemorySyncStatus {
    pub tenant_id: String,
    pub source_id: String,
    pub pending_count: u64,
    pub syncing_count: u64,
    pub retry_scheduled_count: u64,
    pub synced_count: u64,
    #[serde(default)]
    pub quarantined_count: u64,
    pub oldest_unsynced_at_unix_ms: Option<i64>,
    pub next_retry_at_unix_ms: Option<i64>,
    pub last_synced_at_unix_ms: Option<i64>,
    pub last_error: Option<String>,
    pub last_error_at_unix_ms: Option<i64>,
}

impl LocalMemorySyncStatus {
    pub const fn unsynced_count(&self) -> u64 {
        self.pending_count
            .saturating_add(self.syncing_count)
            .saturating_add(self.retry_scheduled_count)
            .saturating_add(self.quarantined_count)
    }
}

/// Only the native client can submit this command. The owner and source are
/// checked against the running worker. Tools and raw provider payloads are
/// deliberately absent from the portable text projection.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct DeviceAgentMemoryCommand {
    pub tenant_id: String,
    pub source_id: String,
    pub thread_id: String,
    pub subject_id: String,
    pub project_subject_id: Option<String>,
    pub operation: DeviceAgentMemoryOperation,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum DeviceAgentMemoryOperation {
    Ensure,
    Import {
        records: Vec<DeviceAgentMessage>,
    },
    Compose {
        current_turn_id: String,
        revision: String,
        budget: usize,
    },
    RequestSummary,
    Overview,
    Review {
        scope: String,
    },
    Change {
        scope: String,
        fact_id: String,
        expected_revision: i64,
        operation_id: String,
        action: serde_json::Value,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct DeviceAgentMessage {
    pub run_id: String,
    pub index: u64,
    pub turn_id: String,
    pub role: String,
    pub content: String,
    pub created_at: String,
}

impl DeviceAgentMemoryCommand {
    pub fn validate(&self) -> Result<(), String> {
        for (name, value) in [
            ("tenant", &self.tenant_id),
            ("source", &self.source_id),
            ("thread", &self.thread_id),
            ("subject", &self.subject_id),
        ] {
            validate_identifier(name, value)?;
        }
        let agent = self
            .subject_id
            .strip_prefix("agent:")
            .ok_or("missing agent")?;
        validate_identifier("agent", agent)?;
        let project = self
            .project_subject_id
            .as_deref()
            .map(|s| {
                let id = s.strip_prefix("project:").ok_or("invalid project")?;
                validate_identifier("project", id)?;
                Ok::<_, String>(id)
            })
            .transpose()?;
        let story = project.and_then(|p| {
            (agent == format!("story-studio:{p}"))
                .then(|| {
                    self.thread_id
                        .strip_prefix(&format!("client-agent:story:{p}:"))
                })
                .flatten()
        });
        if let Some(run) = story {
            validate_identifier("story run", run)?;
        } else if let Some(todo) = self.thread_id.strip_prefix("client-agent:todo:") {
            validate_identifier("todo", todo)?;
            if project.is_none() {
                return Err("missing project".into());
            }
        } else if self.thread_id != format!("client-agent:agent:{agent}") {
            return Err("invalid device memory thread".into());
        }
        match &self.operation {
            DeviceAgentMemoryOperation::Import { records } => {
                if !(1..=32).contains(&records.len()) {
                    return Err("invalid batch".into());
                }
                for m in records {
                    validate_identifier("run", &m.run_id)?;
                    validate_identifier("turn", &m.turn_id)?;
                    if story.is_some_and(|id| id != m.run_id)
                        || m.run_id.contains(':')
                        || !matches!(m.role.as_str(), "user" | "assistant")
                        || m.content.len() > 4 * 1024 * 1024
                    {
                        return Err("invalid device memory message".into());
                    }
                }
            }
            DeviceAgentMemoryOperation::Compose {
                current_turn_id,
                revision,
                budget,
            } => {
                validate_identifier("current turn", current_turn_id)?;
                validate_identifier("revision", revision)?;
                if !(1..=MAX_DEVICE_COMPOSE_TOKENS).contains(budget) {
                    return Err("invalid memory budget".into());
                }
            }
            _ => {}
        }
        Ok(())
    }
}

/// Ephemeral, client-only IPC. Neither credentials nor recovery codes may
/// appear in Debug output, command receipts, tools or the relay packet.
#[derive(Clone, Serialize, Deserialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct DeviceTransferCommand {
    pub tenant_id: String,
    pub action: DeviceTransferAction,
}
#[derive(Clone, Serialize, Deserialize, PartialEq)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum DeviceTransferAction {
    ImportHistory { page: serde_json::Value },
    History { query: String, offset: u32 },
    Generate,
    Enroll { code: String },
    Exchange { credential: String },
    Revoke { credential: String, target: String },
    Apply { response: serde_json::Value },
}
#[derive(Clone, Default, Serialize, Deserialize, PartialEq)]
pub struct DeviceTransferResult {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub code: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub credential: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub packet: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub status: Option<serde_json::Value>,
}
impl std::fmt::Debug for DeviceTransferCommand {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("DeviceTransferCommand([redacted])")
    }
}
impl std::fmt::Debug for DeviceTransferResult {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("DeviceTransferResult([redacted])")
    }
}
impl DeviceTransferCommand {
    pub fn validate(&self) -> Result<(), String> {
        validate_identifier("tenant_id", &self.tenant_id)?;
        match &self.action {
            DeviceTransferAction::Enroll { code } if code.len() > 100 => {
                Err("invalid recovery code".into())
            }
            DeviceTransferAction::Exchange { credential }
            | DeviceTransferAction::Revoke { credential, .. }
                if credential.len() > 4096 =>
            {
                Err("invalid device credential".into())
            }
            DeviceTransferAction::Revoke { target, .. } => validate_identifier("device", target),
            _ => Ok(()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn validates_scope_and_counts_unsynced_records() {
        let command = GetMemorySyncStatusCommand {
            tenant_id: "user-1".to_string(),
            source_id: "local_agent".to_string(),
        };
        assert!(command.validate().is_ok());
        assert!(GetMemorySyncStatusCommand {
            tenant_id: " ".to_string(),
            source_id: "local_agent".to_string(),
        }
        .validate()
        .is_err());

        let status = LocalMemorySyncStatus {
            tenant_id: command.tenant_id,
            source_id: command.source_id,
            pending_count: 2,
            syncing_count: 1,
            retry_scheduled_count: 3,
            synced_count: 5,
            quarantined_count: 1,
            oldest_unsynced_at_unix_ms: Some(1),
            next_retry_at_unix_ms: Some(2),
            last_synced_at_unix_ms: Some(3),
            last_error: None,
            last_error_at_unix_ms: None,
        };
        assert_eq!(status.unsynced_count(), 7);
    }
}
