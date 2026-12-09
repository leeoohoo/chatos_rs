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
        let query: ProjectHistoryQuery = serde_json::from_value(invocation.arguments.clone())
            .map_err(|error| format!("invalid project history input: {error}"))?;
        query.validate().map_err(str::to_owned)?;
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
