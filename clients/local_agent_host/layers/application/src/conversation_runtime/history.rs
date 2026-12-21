// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! Read the selected sources. Only a Memory response can advance a cloud cursor.

use super::{
    history_merge::{visible_pending, Transcript},
    JIGULI_AGENT_ID,
};
use crate::{LocalAgentRuntime, LocalAgentRuntimeError};
use chatos_local_agent_ports::ClientStorageError;
use chatos_local_agent_protocol::{
    GetConversationHistoryCommand, LocalConversationHistoryPage, LocalConversationRecord,
    LocalConversationResourceBinding, LocalConversationResourceKind,
};
use sha2::{Digest, Sha256};

enum HistoryRead<'a> {
    Transcript,
    RecentLocal,
    LocalTurns(&'a [String]),
}

impl<'a> From<&'a GetConversationHistoryCommand> for HistoryRead<'a> {
    fn from(command: &'a GetConversationHistoryCommand) -> Self {
        match command.local_turn_ids.as_deref() {
            None => Self::Transcript,
            Some([]) => Self::RecentLocal,
            Some(ids) => Self::LocalTurns(ids),
        }
    }
}

fn thread_id(conversation: &LocalConversationRecord) -> Result<String, LocalAgentRuntimeError> {
    let agent_id = match conversation.resource.as_ref() {
        Some(LocalConversationResourceBinding {
            kind: LocalConversationResourceKind::Project,
            ..
        }) => JIGULI_AGENT_ID,
        Some(LocalConversationResourceBinding {
            kind: LocalConversationResourceKind::Contact,
            resource_id,
        }) => resource_id.as_str(),
        None => {
            return Err(LocalAgentRuntimeError::InvalidRunState(
                "Conversation transcript requires an Agent-bound resource".to_string(),
            ))
        }
    };
    Ok(format!("client-agent:agent:{agent_id}"))
}

impl LocalAgentRuntime {
    pub(super) async fn conversation_history(
        &self,
        command: GetConversationHistoryCommand,
    ) -> Result<LocalConversationHistoryPage, LocalAgentRuntimeError> {
        let mut page = match HistoryRead::from(&command) {
            HistoryRead::Transcript => self.authoritative_conversation_history(command).await?,
            HistoryRead::RecentLocal => {
                let mut page = self.local_history_page(&command, None).await?;
                // A preview must never advance the authoritative cursor.
                page.next_before_cursor = None;
                page
            }
            HistoryRead::LocalTurns(ids) => {
                self.store
                    .get_conversation_turns(&command.owner_user_id, &command.conversation_id, ids)
                    .await?
            }
        };
        // A failed availability read must never prevent reading messages.
        // Absence preserves the original per-Turn client lookup.
        let turn_ids = page
            .turns
            .iter()
            .map(|turn| turn.turn_id.as_str())
            .collect::<Vec<_>>();
        if let Ok(presence) = self
            .store
            .task_graph_presence(
                &page.conversation.owner_user_id,
                &page.conversation.conversation_id,
                &turn_ids,
            )
            .await
        {
            let mut visible = Vec::with_capacity(presence.len());
            let mut active = Vec::new();
            for (id, unfinished) in presence {
                if unfinished {
                    active.push(id.clone());
                }
                visible.push(id);
            }
            page.task_graph_turn_ids = Some(visible);
            page.active_task_turn_ids = Some(active);
        }
        chatos_local_agent_domain::conversation_presentation::project_history(&mut page);
        Ok(page)
    }

    async fn local_history_page(
        &self,
        command: &GetConversationHistoryCommand,
        before: Option<u64>,
    ) -> Result<LocalConversationHistoryPage, LocalAgentRuntimeError> {
        let mut page = self
            .store
            .get_conversation_history(
                &command.owner_user_id,
                &command.conversation_id,
                before,
                command.limit,
            )
            .await?;
        if before.is_none() {
            if let Ok(thread) = thread_id(&page.conversation) {
                // Availability of the outbox must not gate offline reading.
                page.pending_turn_ids = self
                    .store
                    .pending_conversation_turn_ids(
                        &command.owner_user_id,
                        &thread,
                        &command.conversation_id,
                    )
                    .await
                    .ok()
                    .map(|ids| visible_pending(&page.turns, ids));
            }
        }
        Ok(page)
    }

    async fn device_history(
        &self,
        command: &GetConversationHistoryCommand,
    ) -> Result<LocalConversationHistoryPage, LocalAgentRuntimeError> {
        // Keep ordinals scoped to the device conversation. A Memory cursor or
        // a cursor from a different chat must not silently skip local turns.
        let scope = Sha256::new()
            .chain_update(command.owner_user_id.as_bytes())
            .chain_update([0])
            .chain_update(command.conversation_id.as_bytes())
            .finalize();
        let prefix = format!("local:{scope:x}:");
        let before = command
            .before_cursor
            .as_deref()
            .map(|raw| {
                raw.strip_prefix(&prefix)
                    .and_then(|value| value.parse::<u64>().ok())
                    .ok_or_else(|| {
                        LocalAgentRuntimeError::InvalidRunState(
                            "invalid local conversation cursor".into(),
                        )
                    })
            })
            .transpose()?;
        let mut page = self.local_history_page(command, before).await?;
        page.next_before_cursor = page
            .next_before_cursor
            .map(|ordinal| format!("{prefix}{ordinal}"));
        Ok(page)
    }

    pub(super) async fn authoritative_conversation_history(
        &self,
        command: GetConversationHistoryCommand,
    ) -> Result<LocalConversationHistoryPage, LocalAgentRuntimeError> {
        let source = self
            .conversation_transcript_source
            .as_ref()
            .ok_or_else(|| {
                LocalAgentRuntimeError::InvalidRunState(
                    "Memory transcript source is required for conversation history".to_string(),
                )
            })?;
        if let Some(owner) = source.local_history_owner() {
            if command.owner_user_id != owner {
                return Err(LocalAgentRuntimeError::InvalidRunState(
                    "device memory owner mismatch".into(),
                ));
            }
            return self.device_history(&command).await;
        }
        let local = self
            .store
            .get_conversation_record(&command.owner_user_id, &command.conversation_id)
            .await?
            .ok_or_else(|| ClientStorageError::NotFound(command.conversation_id.clone()))?;
        let thread_id = thread_id(&local)?;
        // Snapshot the committed outbox before reading Memory. Reading it after
        // the HTTP response could lose an update that synced between the reads.
        let pending = self
            .store
            .list_pending_conversation_memory_records(
                &command.owner_user_id,
                &thread_id,
                &command.conversation_id,
            )
            .await?;
        let remote = source
            .list_conversation_records(
                &command.owner_user_id,
                &thread_id,
                &command.conversation_id,
                command.before_cursor.as_deref(),
                command.limit,
            )
            .await
            .map_err(LocalAgentRuntimeError::InvalidRunState)?;
        let latest = command.before_cursor.is_none();
        let mut transcript = Transcript::decode(&command.conversation_id, remote, pending, latest)?;
        let turn_ids = transcript.turn_ids();
        if !turn_ids.is_empty() {
            let matching = self
                .store
                .get_conversation_turns(&command.owner_user_id, &command.conversation_id, &turn_ids)
                .await?;
            transcript.overlay(matching);
        }
        if latest {
            let recent = self
                .store
                .get_conversation_history(
                    &command.owner_user_id,
                    &command.conversation_id,
                    None,
                    command.limit,
                )
                .await?;
            transcript.overlay(recent);
        }
        // Keep the pre-Memory header version as the watermark for concurrent writebacks.
        Ok(transcript.finish(local))
    }
}
