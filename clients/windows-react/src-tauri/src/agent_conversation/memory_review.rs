use super::*;
use memory_engine_sdk::{
    MemoryReviewAction, MemoryReviewContext, MemoryReviewFact, MemoryReviewRequest,
    MemoryReviewScope, MemoryReviewWriteRequest, MEMORY_REVIEW_READ_OPERATION,
    MEMORY_REVIEW_WRITE_OPERATION,
};

#[derive(Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub(crate) enum AgentMemoryReviewTarget {
    Direct { room_id: String },
    Team { team_id: String, agent_id: String },
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct AgentMemoryReviewMutation {
    fact_id: String,
    revision: String,
    operation_id: String,
    action: MemoryReviewAction,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct AgentMemoryReviewObservation {
    fact_id: String,
    fact_key: String,
    value: serde_json::Value,
    observed_at: Option<String>,
    state: String,
    conflicts_with: Vec<String>,
    source_refs: Vec<String>,
    revision: String,
    pinned: bool,
    corrected: bool,
    deprioritized: bool,
}

impl From<MemoryReviewFact> for AgentMemoryReviewObservation {
    fn from(fact: MemoryReviewFact) -> Self {
        Self {
            fact_id: fact.fact_id,
            fact_key: fact.fact_key,
            value: fact.value,
            observed_at: fact.observed_at,
            state: fact.state,
            conflicts_with: fact.conflicts_with,
            source_refs: fact.source_refs,
            revision: fact.revision.to_string(),
            pinned: fact.pinned,
            corrected: fact.corrected,
            deprioritized: fact.deprioritized,
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct AgentMemoryReviewInput {
    owner_user_id: String,
    target: AgentMemoryReviewTarget,
    scope: MemoryReviewScope,
    mutation: Option<AgentMemoryReviewMutation>,
}

#[tauri::command]
pub(crate) async fn review_agent_memory(
    input: AgentMemoryReviewInput,
    authentication: State<'_, AuthenticationManager>,
    host: State<'_, HostManager>,
    conversations: State<'_, AgentConversationStore>,
) -> Result<Option<Vec<AgentMemoryReviewObservation>>, String> {
    validate_owner(&input.owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&input.owner_user_id)
        .await?;
    let store = conversations.inner().clone();
    let owner = input.owner_user_id.clone();
    let scope = input.scope;
    let (agent, project) = tauri::async_runtime::spawn_blocking(move || match input.target {
        AgentMemoryReviewTarget::Direct { room_id } => {
            validate_identifier(&room_id)?;
            if scope == MemoryReviewScope::Project {
                return Err("请选择项目团队中的 Agent。".to_owned());
            }
            let binding = store.load_execution_binding(&owner, &room_id)?;
            Ok((binding.agent_id, None))
        }
        AgentMemoryReviewTarget::Team { team_id, agent_id } => {
            let binding = store.load_project_team_execution_binding(&owner, &team_id, &agent_id)?;
            Ok((binding.agent.agent_id, Some(binding.project_id)))
        }
    })
    .await
    .map_err(|_| "记忆范围读取任务异常退出。".to_owned())??;

    if crate::authentication::device::enabled() {
        use chatos_local_agent_protocol::{
            DeviceAgentMemoryCommand, DeviceAgentMemoryOperation as Operation,
        };
        let owner = &input.owner_user_id;
        authentication
            .require_session_generation(owner, generation)
            .await?;
        let layer = serde_json::to_value(scope).map_err(|_| "记忆范围无效。")?;
        let scope = layer.as_str().ok_or("记忆范围无效。")?.to_owned();
        let write = input.mutation.is_some();
        let operation = if let Some(m) = input.mutation {
            Operation::Change {
                scope,
                fact_id: m.fact_id,
                expected_revision: m.revision.parse().map_err(|_| "记忆修订版本无效。")?,
                operation_id: m.operation_id,
                action: serde_json::to_value(m.action).map_err(|_| "无效的记忆操作。")?,
            }
        } else {
            Operation::Review { scope }
        };
        let thread = format!("client-agent:agent:{agent}");
        let response = host
            .execute(HostCommand::DeviceAgentMemory(DeviceAgentMemoryCommand {
                tenant_id: owner.clone(),
                source_id: "chatos".into(),
                thread_id: thread.clone(),
                subject_id: format!("agent:{agent}"),
                project_subject_id: project.map(|p| format!("project:{p}")),
                operation,
            }))
            .await?;
        authentication
            .require_session_generation(owner, generation)
            .await?;
        if let HostResult::DeviceAgentMemory {
            thread_id,
            context: Some(items),
        } = response
        {
            if thread_id == thread {
                if write {
                    return Ok(None);
                }
                let facts: Vec<MemoryReviewFact> =
                    serde_json::from_value(items).map_err(|_| "本机记忆读取失败。")?;
                return Ok(Some(facts.into_iter().map(Into::into).collect()));
            }
        }
        return Err("本机记忆范围无效。".into());
    }
    let operation = if input.mutation.is_some() {
        MEMORY_REVIEW_WRITE_OPERATION
    } else {
        MEMORY_REVIEW_READ_OPERATION
    };
    let context: MemoryReviewContext = authentication
        .memory_review_context(
            &input.owner_user_id,
            generation,
            &agent,
            project.as_deref(),
            operation,
        )
        .await?;
    if let Some(mutation) = input.mutation {
        let revision = mutation
            .revision
            .parse::<i64>()
            .ok()
            .filter(|value| *value >= 0)
            .ok_or_else(|| "记忆修订版本无效。".to_owned())?;
        let operation_id = uuid::Uuid::parse_str(&mutation.operation_id)
            .map_err(|_| "记忆操作标识无效。".to_owned())?;
        authentication
            .change_memory_review(
                &input.owner_user_id,
                generation,
                &MemoryReviewWriteRequest {
                    context,
                    scope,
                    fact_id: mutation.fact_id,
                    operation_id: operation_id.to_string(),
                    expected_revision: revision,
                    action: mutation.action,
                },
            )
            .await?;
        Ok(None)
    } else {
        let items = authentication
            .read_memory_review(
                &input.owner_user_id,
                generation,
                &MemoryReviewRequest {
                    context,
                    scope,
                    limit: Some(80),
                    fact_key: None,
                    as_of: None,
                },
            )
            .await?;
        Ok(Some(
            items
                .into_iter()
                .map(AgentMemoryReviewObservation::from)
                .collect(),
        ))
    }
}
