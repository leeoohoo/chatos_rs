// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! Pure transcript projection. No storage, network, or runtime handles.

use crate::LocalAgentRuntimeError;
use chatos_local_agent_ports::{
    AuthoritativeConversationPage, AuthoritativeConversationRecord, LocalMemoryOutboxRecord,
};
use chatos_local_agent_protocol::{
    LocalConversationAttachmentRecord, LocalConversationAttachmentSpec,
    LocalConversationHistoryPage, LocalConversationMessageRecord, LocalConversationMessageRole,
    LocalConversationRecord, LocalConversationTurnRecord, LocalConversationTurnStatus,
};
use chrono::{DateTime, Utc};
use serde_json::json;
use std::collections::{HashMap, HashSet};

pub(super) fn visible_pending(
    turns: &[LocalConversationTurnRecord],
    ids: Vec<String>,
) -> Vec<String> {
    let pending = ids.into_iter().collect::<HashSet<_>>();
    turns
        .iter()
        .filter(|turn| pending.contains(&turn.turn_id))
        .map(|turn| turn.turn_id.clone())
        .collect()
}

pub(super) struct Transcript {
    complete_turns: HashSet<String>,
    unavailable: HashSet<String>,
    latest: bool,
    pending: Vec<String>,
    messages: Vec<LocalConversationMessageRecord>,
    attachments: Vec<LocalConversationAttachmentRecord>,
    local_turns: Vec<LocalConversationTurnRecord>,
    next_before_cursor: Option<String>,
}

impl Transcript {
    pub(super) fn decode(
        conversation_id: &str,
        remote: AuthoritativeConversationPage,
        pending: Vec<LocalMemoryOutboxRecord>,
        latest: bool,
    ) -> Result<Self, LocalAgentRuntimeError> {
        let mut complete_turns: HashSet<_> = remote.complete_turn_ids.into_iter().collect();
        let mut records = remote.records;
        let mut pending_ids = Vec::new();
        for pending in pending {
            if latest {
                if let Some(id) = pending.payload["conversation_turn_id"].as_str() {
                    pending_ids.push(id.to_owned());
                }
            }
            // Older pages only need unacknowledged guidance for their own Turns.
            // Never overlay callbacks or unrelated Turns from the live outbox.
            if !latest
                && (pending.payload["role"] != "user"
                    || !pending.payload["conversation_turn_id"]
                        .as_str()
                        .is_some_and(|turn| complete_turns.contains(turn)))
            {
                continue;
            }
            let input: chatos_ai_runtime::SaveRecordInput = serde_json::from_value(pending.payload)
                .map_err(|error| {
                    LocalAgentRuntimeError::InvalidRunState(format!(
                        "decode committed conversation update failed: {error}"
                    ))
                })?;
            let metadata = input.packed_metadata();
            let created_at = match input.created_at {
                Some(created_at) => created_at,
                None => DateTime::<Utc>::from_timestamp_millis(pending.created_at_unix_ms)
                    .ok_or_else(|| {
                        LocalAgentRuntimeError::InvalidRunState(
                            "committed conversation update has an invalid durable timestamp"
                                .to_string(),
                        )
                    })?
                    .to_rfc3339(),
            };
            records.push(AuthoritativeConversationRecord {
                record_id: input.message_id.unwrap_or(pending.record_id),
                role: input.role,
                content: input.content,
                structured_payload: input.structured_payload,
                metadata,
                created_at,
            });
        }
        let mut unavailable = remote
            .unavailable_turn_ids
            .into_iter()
            .collect::<HashSet<_>>();
        let mut messages = authoritative_messages(conversation_id, &records, &mut unavailable)?;
        let mut attachments =
            authoritative_attachments(conversation_id, &messages, &mut unavailable);
        // A partially decoded Turn must not be treated as complete or resurrected
        // from an older PostgreSQL copy during the recent-page overlay.
        if !unavailable.is_empty() {
            messages.retain(|message| !unavailable.contains(&message.turn_id));
            attachments.retain(|attachment| !unavailable.contains(&attachment.turn_id));
            complete_turns.extend(unavailable.iter().cloned());
        }
        Ok(Self {
            complete_turns,
            unavailable,
            latest,
            pending: pending_ids,
            messages,
            attachments,
            local_turns: Vec::new(),
            next_before_cursor: remote.next_before_cursor,
        })
    }

    pub(super) fn turn_ids(&self) -> Vec<String> {
        let mut ids = self
            .messages
            .iter()
            .map(|message| message.turn_id.clone())
            .collect::<Vec<_>>();
        ids.sort_unstable();
        ids.dedup();
        ids
    }

    pub(super) fn overlay(&mut self, page: LocalConversationHistoryPage) {
        self.local_turns.extend(merge_local_durable_messages(
            &mut self.messages,
            &mut self.attachments,
            page,
            &self.complete_turns,
            self.latest,
        ));
    }

    pub(super) fn finish(
        self,
        conversation: LocalConversationRecord,
    ) -> LocalConversationHistoryPage {
        let turns = authoritative_turns(
            &conversation.conversation_id,
            &self.local_turns,
            &self.messages,
        );
        let mut unavailable_turn_ids = self.unavailable.into_iter().collect::<Vec<_>>();
        unavailable_turn_ids.sort_unstable();
        LocalConversationHistoryPage {
            pending_turn_ids: self.latest.then(|| visible_pending(&turns, self.pending)),
            unavailable_turn_ids,
            task_graph_turn_ids: None,
            active_task_turn_ids: None,
            conversation,
            turns,
            messages: self.messages,
            attachments: self.attachments,
            visible_replies: None,
            next_before_cursor: self.next_before_cursor,
        }
    }
}

fn authoritative_attachments(
    conversation_id: &str,
    messages: &[LocalConversationMessageRecord],
    unavailable: &mut HashSet<String>,
) -> Vec<LocalConversationAttachmentRecord> {
    let mut attachments = Vec::new();
    for message in messages {
        let Some(value) = message.metadata.get("ui_attachments") else {
            continue;
        };
        let Ok(specs) =
            serde_json::from_value::<Vec<LocalConversationAttachmentSpec>>(value.clone())
        else {
            unavailable.insert(message.turn_id.clone());
            continue;
        };
        // A syntactically valid but unusable reference or digest would cause
        // a strict client decoder to reject the entire page.
        if specs.iter().any(|spec| spec.validate().is_err()) {
            unavailable.insert(message.turn_id.clone());
            continue;
        }
        for (index, spec) in specs.into_iter().enumerate() {
            attachments.push(LocalConversationAttachmentRecord {
                attachment_id: spec.attachment_id,
                conversation_id: conversation_id.to_string(),
                turn_id: message.turn_id.clone(),
                message_id: message.message_id.clone(),
                ordinal: u64::try_from(index).unwrap_or(u64::MAX).saturating_add(1),
                display_name: spec.display_name,
                media_type: spec.media_type,
                byte_size: spec.byte_size,
                sha256: spec.sha256,
                authorized_local_ref: spec.authorized_local_ref,
                metadata: spec.metadata,
                created_at_unix_ms: message.created_at_unix_ms,
            });
        }
    }
    attachments
}

pub(super) fn merge_local_durable_messages(
    messages: &mut Vec<LocalConversationMessageRecord>,
    attachments: &mut Vec<LocalConversationAttachmentRecord>,
    local_page: LocalConversationHistoryPage,
    complete_turns: &HashSet<String>,
    include_all_missing: bool,
) -> Vec<LocalConversationTurnRecord> {
    let mut positions = messages
        .iter()
        .enumerate()
        .map(|(index, message)| (message.message_id.clone(), index))
        .collect::<HashMap<_, _>>();
    // A compact Memory turn contains only its first user message. Restore
    // follow-ups only for turns anchored in this page, never unrelated live
    // updates or assistant generations missing from an older transcript.
    let anchored_turns = local_page
        .turns
        .iter()
        .filter(|turn| positions.contains_key(&turn.user_message_id))
        .map(|turn| turn.turn_id.as_str())
        .collect::<HashSet<_>>();
    let mut added_ids = HashSet::new();
    for mut local in local_page.messages {
        let local_ordinal = local.ordinal;
        local.ordinal = authoritative_ordinal(local.created_at_unix_ms, &local.message_id);
        if let Some(index) = positions.get(&local.message_id).copied() {
            let existing = &mut messages[index];
            // Callback cards are mutable in PostgreSQL and can still be stale in Memory.
            if local.metadata.get("task_runner_async").is_some() {
                *existing = local;
            }
            existing.metadata["ui_history_local_ordinal"] = json!(local_ordinal.to_string());
        } else if complete_turns.contains(local.turn_id.as_str()) {
            // The live outbox was already merged. An omitted synced row may
            // have been hidden or retired since the local copy was written.
            continue;
        } else if include_all_missing
            || (local.role == LocalConversationMessageRole::User
                && anchored_turns.contains(local.turn_id.as_str()))
        {
            local.metadata["ui_history_local_ordinal"] = json!(local_ordinal.to_string());
            added_ids.insert(local.message_id.clone());
            positions.insert(local.message_id.clone(), messages.len());
            messages.push(local);
        }
    }
    attachments.extend(
        local_page
            .attachments
            .into_iter()
            .filter(|attachment| added_ids.contains(&attachment.message_id)),
    );
    messages.sort_by(|left, right| {
        left.created_at_unix_ms
            .cmp(&right.created_at_unix_ms)
            .then_with(|| left.message_id.cmp(&right.message_id))
    });
    local_page.turns
}

pub(super) fn authoritative_messages(
    conversation_id: &str,
    records: &[AuthoritativeConversationRecord],
    unavailable: &mut HashSet<String>,
) -> Result<Vec<LocalConversationMessageRecord>, LocalAgentRuntimeError> {
    let mut snapshots =
        HashMap::<String, ((i64, bool, String), LocalConversationMessageRecord)>::new();
    for record in records {
        let mut metadata = record.metadata.clone().unwrap_or_else(|| json!({}));
        if let Some(ui_metadata) = metadata
            .get("ui_message_metadata")
            .and_then(serde_json::Value::as_object)
            .cloned()
        {
            let metadata_object = metadata.as_object_mut().ok_or_else(|| {
                LocalAgentRuntimeError::InvalidRunState(format!(
                    "Memory transcript metadata is invalid for {}",
                    record.record_id
                ))
            })?;
            metadata_object.extend(ui_metadata);
        }
        if metadata.get("hidden").and_then(serde_json::Value::as_bool) == Some(true)
            || metadata
                .get("response_status")
                .and_then(serde_json::Value::as_str)
                == Some("tool_calls")
            || !matches!(record.role.as_str(), "user" | "assistant")
        {
            continue;
        }
        let Some(turn_id) = metadata
            .get("conversation_turn_id")
            .and_then(serde_json::Value::as_str)
            .map(str::trim)
            .filter(|value| !value.is_empty())
            .map(str::to_owned)
        else {
            continue;
        };
        let message_id = metadata
            .get("ui_message_id")
            .and_then(serde_json::Value::as_str)
            .map(str::trim)
            .filter(|value| !value.is_empty())
            .unwrap_or(record.record_id.as_str())
            .to_string();
        let Ok(created_at) = DateTime::parse_from_rfc3339(record.created_at.trim()) else {
            unavailable.insert(turn_id);
            continue;
        };
        let created_at_unix_ms = created_at.timestamp_millis();
        if created_at_unix_ms < 0 || message_id.trim().is_empty() {
            unavailable.insert(turn_id);
            continue;
        }
        let ordinal = authoritative_ordinal(created_at_unix_ms, message_id.as_str());
        // Several immutable Memory snapshots can represent one mutable UI card.
        // Callback time orders task states; survey snapshots carry their update
        // time in created_at. Never let hash/HTTP record order pick the UI state.
        let callback = metadata.get("task_runner_async");
        let snapshot_at = callback
            .and_then(|value| value.get("callback_at_unix_ms"))
            .and_then(serde_json::Value::as_i64)
            .unwrap_or(created_at_unix_ms);
        let terminal = callback
            .and_then(|value| value.get("event"))
            .and_then(serde_json::Value::as_str)
            .is_some_and(|event| {
                matches!(
                    event,
                    "task.completed" | "task.failed" | "task.blocked" | "task.cancelled"
                )
            });
        let revision = (snapshot_at, terminal, record.record_id.clone());
        let content = match record.role.as_str() {
            "user" => json!({"text": record.content}),
            _ => record
                .structured_payload
                .clone()
                .filter(|_| {
                    metadata
                        .get("ui_structured_content")
                        .and_then(serde_json::Value::as_bool)
                        == Some(true)
                })
                .unwrap_or_else(|| serde_json::Value::String(record.content.clone())),
        };
        metadata["ui_history_local_ordinal"] = serde_json::Value::Null;
        let message = LocalConversationMessageRecord {
            message_id: message_id.clone(),
            conversation_id: conversation_id.to_string(),
            turn_id,
            ordinal,
            role: if record.role == "assistant" {
                LocalConversationMessageRole::Assistant
            } else {
                LocalConversationMessageRole::User
            },
            content,
            metadata,
            created_at_unix_ms,
        };
        match snapshots.entry(message_id) {
            std::collections::hash_map::Entry::Vacant(entry) => {
                entry.insert((revision, message));
            }
            std::collections::hash_map::Entry::Occupied(mut entry) => {
                let (previous_revision, previous) = entry.get_mut();
                let first_created_at = previous.created_at_unix_ms.min(created_at_unix_ms);
                if revision > *previous_revision {
                    *previous_revision = revision;
                    *previous = message;
                }
                previous.created_at_unix_ms = first_created_at;
                previous.ordinal = authoritative_ordinal(first_created_at, &previous.message_id);
            }
        }
    }
    let mut messages = snapshots
        .into_values()
        .map(|(_, message)| message)
        .collect::<Vec<_>>();
    messages.sort_by(|left, right| {
        left.created_at_unix_ms
            .cmp(&right.created_at_unix_ms)
            .then_with(|| left.message_id.cmp(&right.message_id))
    });
    Ok(messages)
}

fn authoritative_ordinal(created_at_unix_ms: i64, record_id: &str) -> u64 {
    let millis = u64::try_from(created_at_unix_ms.max(1)).unwrap_or(1);
    let suffix = record_id.bytes().fold(0_u64, |value, byte| {
        value.wrapping_mul(31).wrapping_add(u64::from(byte))
    }) % 1_000;
    millis.saturating_mul(1_000).saturating_add(suffix)
}

fn authoritative_turns(
    conversation_id: &str,
    local_turns: &[LocalConversationTurnRecord],
    messages: &[LocalConversationMessageRecord],
) -> Vec<LocalConversationTurnRecord> {
    let local_by_id = local_turns
        .iter()
        .map(|turn| (turn.turn_id.as_str(), turn))
        .collect::<HashMap<_, _>>();
    let mut messages_by_turn: HashMap<&str, Vec<&LocalConversationMessageRecord>> = HashMap::new();
    for message in messages {
        messages_by_turn
            .entry(message.turn_id.as_str())
            .or_default()
            .push(message);
    }
    let mut turns = messages_by_turn
        .into_iter()
        .filter_map(|(turn_id, turn_messages)| {
            let user = turn_messages
                .iter()
                .find(|message| message.role == LocalConversationMessageRole::User);
            if let Some(local) = local_by_id.get(turn_id) {
                let mut turn = (*local).clone();
                if let Some(user) = user {
                    if !turn_messages
                        .iter()
                        .any(|message| message.message_id == turn.user_message_id)
                    {
                        turn.user_message_id = user.message_id.clone();
                    }
                }
                return Some(turn);
            }
            let user = user?;
            let created_at_unix_ms = turn_messages
                .iter()
                .map(|message| message.created_at_unix_ms)
                .min()
                .unwrap_or(user.created_at_unix_ms);
            let updated_at_unix_ms = turn_messages
                .iter()
                .map(|message| message.created_at_unix_ms)
                .max()
                .unwrap_or(created_at_unix_ms);
            Some(LocalConversationTurnRecord {
                turn_id: turn_id.to_string(),
                conversation_id: conversation_id.to_string(),
                user_message_id: user.message_id.clone(),
                run_id: format!("memory:{turn_id}"),
                status: LocalConversationTurnStatus::Succeeded,
                created_at_unix_ms,
                updated_at_unix_ms,
            })
        })
        .collect::<Vec<_>>();
    turns.sort_by(|left, right| {
        left.created_at_unix_ms
            .cmp(&right.created_at_unix_ms)
            .then_with(|| left.turn_id.cmp(&right.turn_id))
    });
    turns
}
