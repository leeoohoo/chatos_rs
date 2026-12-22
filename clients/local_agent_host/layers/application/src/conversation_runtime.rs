// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

mod agent_context;
mod capability_selection;
mod commands;
mod history;
mod history_merge;
mod team_context;

const JIGULI_AGENT_ID: &str = "jiguli";

#[cfg(test)]
mod tests {
    use super::{
        agent_context::{
            normalized_agent_execution_context, normalized_conversation_agent_identity,
        },
        team_context::normalized_team_executor_context,
        JIGULI_AGENT_ID,
    };
    use crate::LocalAgentRuntime;
    use async_trait::async_trait;
    use chatos_client_storage::PostgresClientStorage;
    use chatos_local_agent_ports::AuthoritativeConversationRecord;
    use chatos_local_agent_ports::{
        AuthoritativeConversationPage, LocalConversationTranscriptSource, LocalMemoryOutboxStore,
    };
    use chatos_local_agent_protocol::{
        CancelConversationTurnCommand, ClaimNextRunCommand, CommitStepCommand,
        GetConversationCommand, GetConversationHistoryCommand, GuideConversationTurnCommand,
        HostRequestEnvelope, ListConversationsCommand, LocalAgentStepOutcome,
        LocalConversationAttachmentSpec, LocalConversationMessageRole, LocalConversationTurnStatus,
        ResumeConversationTurnCommand, LOCAL_AGENT_PROTOCOL_VERSION,
    };
    use chatos_local_agent_protocol::{
        CreateConversationCommand, HostCommand, HostResult, LocalAgentRunStatus,
        LocalConversationHistoryPage, LocalConversationMessageRecord,
        LocalConversationResourceBinding, LocalConversationResourceKind,
        StartConversationTurnCommand,
    };
    use serde_json::json;
    use std::collections::HashSet;
    use std::sync::Arc;

    include!("conversation_runtime/tests/fixtures.rs");
    include!("conversation_runtime/tests/history.rs");
    include!("conversation_runtime/tests/context.rs");
    include!("conversation_runtime/tests/commands.rs");
}
