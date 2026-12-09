// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use std::sync::Arc;

use async_trait::async_trait;
use chatos_local_agent_protocol::{
    bound_history_project, LocalAgentRunRecord, LocalAgentToolInvocationRecord,
    LocalAgentToolOutcome,
};
use memory_engine_sdk::ProjectHistoryQuery;
use serde_json::{json, Value};

use crate::infrastructure::LocalMemoryProjectHistory;
use crate::{LocalToolExecutor, MAIN_CHAT_PROFILE_KEY, TASK_EXECUTION_PROFILE_KEY};
use chatos_local_agent_runtime::LocalAgentRuntime;

pub(super) struct LocalProjectHistoryTool {
    pub(super) runtime: Arc<LocalAgentRuntime>,
    pub(super) owner_user_id: String,
    pub(super) memory: Option<LocalMemoryProjectHistory>,
}

impl LocalProjectHistoryTool {
    async fn read(&self, invocation: &LocalAgentToolInvocationRecord) -> Result<Value, String> {
        let query = parse_tool_lookup(&invocation.arguments)?;
        let run = self
            .runtime
            .get_run_for_host_worker(&invocation.run_id)
            .await
            .map_err(|error| error.to_string())?
            .filter(|run| run.owner_user_id == self.owner_user_id)
            .ok_or("project history Run is unavailable")?;
        let project = bound_history_project(&run.input).ok_or("this Run has no project binding")?;
        let memory = self
            .memory
            .as_ref()
            .ok_or("project history Memory is unavailable")?;
        let (agent_id, thread) = memory_identity(&run)?;
        memory
            .search(&run.owner_user_id, project, &agent_id, &thread, query)
            .await
    }
}

fn parse_tool_lookup(arguments: &Value) -> Result<ProjectHistoryQuery, String> {
    let legacy: ProjectHistoryQuery = serde_json::from_value(arguments.clone())
        .map_err(|error| format!("invalid project history input: {error}"))?;
    // Durable calls created with the old schema may still carry empty fields.
    if legacy
        .message_id
        .as_deref()
        .is_some_and(|id| !id.trim().is_empty())
        || legacy.offset.unwrap_or(0) != 0
    {
        return Err("search_project_history accepts query and an optional search cursor".into());
    }
    let query = legacy
        .query
        .ok_or("search_project_history requires a query keyword string")?;
    let lookup = ProjectHistoryQuery {
        query: Some(query),
        message_id: None,
        cursor: legacy.cursor.filter(|cursor| !cursor.trim().is_empty()),
        offset: None,
    };
    lookup.validate().map_err(str::to_owned)?;
    Ok(lookup)
}

#[async_trait]
impl LocalToolExecutor for LocalProjectHistoryTool {
    async fn execute_tool(
        &self,
        invocation: &LocalAgentToolInvocationRecord,
    ) -> Result<LocalAgentToolOutcome, String> {
        Ok(match self.read(invocation).await {
            Ok(output) => LocalAgentToolOutcome::Succeeded { output },
            Err(error) => LocalAgentToolOutcome::Failed {
                error,
                detail: json!({}),
            },
        })
    }
}

fn memory_identity(run: &LocalAgentRunRecord) -> Result<(String, String), String> {
    let agent_id = run
        .input
        .get("agent_id")
        .and_then(Value::as_str)
        .or_else(|| {
            [
                "agent_execution_context",
                "agent_team_execution",
                "team_executor_context",
            ]
            .into_iter()
            .find_map(|key| run.input[key]["agent_id"].as_str())
        })
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .ok_or("project history Run has no Agent binding")?;
    let thread = match run.profile_key.as_str() {
        MAIN_CHAT_PROFILE_KEY => format!("client-agent:agent:{agent_id}"),
        TASK_EXECUTION_PROFILE_KEY => run.input["memory_thread_id"]
            .as_str()
            .map(str::trim)
            .filter(|value| !value.is_empty())
            .unwrap_or(&run.owner_entity_id)
            .to_owned(),
        _ => return Err("project history is unavailable in this profile".into()),
    };
    Ok((agent_id.into(), thread))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn history_tool_accepts_query_and_old_calls_with_empty_padding() {
        let lookup = parse_tool_lookup(&json!({
            "query":"最开始", "message_id":"", "cursor":"", "offset":0
        }))
        .unwrap();
        assert_eq!(lookup.query.as_deref(), Some("最开始"));
        assert_eq!(
            (lookup.message_id, lookup.cursor, lookup.offset),
            (None, None, None)
        );

        let simple = parse_tool_lookup(&json!({"query":"最开始"})).unwrap();
        assert_eq!(simple.query.as_deref(), Some("最开始"));
        let next = parse_tool_lookup(&json!({"query":"最开始","cursor":"next-page"})).unwrap();
        assert_eq!(next.cursor.as_deref(), Some("next-page"));
    }

    #[test]
    fn history_tool_rejects_message_ids_offsets_and_model_project_ids() {
        for arguments in [
            json!({"query":"","message_id":"","cursor":"","offset":0}),
            json!({"query":"keyword","message_id":"old-message"}),
            json!({"message_id":"old-message"}),
            json!({"query":"keyword","offset":2}),
            json!({"cursor":"next"}),
            json!({"message_id":"old-message","cursor":"next"}),
            json!({"query":"keyword","project_id":"different-project"}),
        ] {
            assert!(parse_tool_lookup(&arguments).is_err(), "{arguments}");
        }
    }
}
