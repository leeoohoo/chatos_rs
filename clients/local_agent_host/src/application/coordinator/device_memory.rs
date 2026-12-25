// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{HostError, HostResult, LocalAgentHostCoordinator};
use chatos_local_agent_protocol::{
    DeviceAgentMemoryCommand as Command, DeviceAgentMemoryOperation as Operation,
};
use chatos_memory_core::{Error, LocalMemory, Scope};
use memory_engine_sdk::{ComposeContextPolicy, EngineRecord};
use serde_json::json;

impl LocalAgentHostCoordinator {
    pub(super) async fn handle_device_memory(
        &self,
        cmd: &Command,
    ) -> Result<HostResult, HostError> {
        let Some(db) = &self.device_memory else {
            return Err(HostError::new(
                "device_memory_unavailable",
                "device memory worker is not running",
                false,
            ));
        };
        execute(db, cmd).await.map_err(|e| {
            HostError::new(
                "device_memory_failed",
                "device memory request failed",
                matches!(e, Error::Stale | Error::Storage(_)),
            )
        })
    }
}

async fn execute(db: &LocalMemory, cmd: &Command) -> Result<HostResult, Error> {
    if db.owner() != cmd.tenant_id || db.source() != cmd.source_id {
        return Err(Error::Conflict);
    }
    let scope = Scope {
        thread: cmd.thread_id.clone(),
        agent: cmd
            .subject_id
            .strip_prefix("agent:")
            .ok_or(Error::Conflict)?
            .into(),
        project: cmd
            .project_subject_id
            .clone()
            .unwrap_or_else(|| "__none__".into()),
    };
    let mut context = None;
    match &cmd.operation {
        Operation::Ensure => db.ensure_scope(&scope).await?,
        Operation::Import { records } => {
            let rows = records
                .iter()
                .map(|r| EngineRecord {
                    id: format!("client-agent:{}:message:{}", r.run_id, r.index),
                    tenant_id: db.owner().into(),
                    source_id: db.source().into(),
                    thread_id: scope.thread.clone(),
                    external_record_id: None,
                    role: r.role.clone(),
                    record_type: "message".into(),
                    content: r.content.clone(),
                    metadata: Some(json!({
                        "agent_id":scope.agent, "memory_project_id":cmd.project_subject_id,
                        "conversation_id":r.run_id, "conversation_turn_id":r.turn_id,
                        "thread_kind":"client_agent"
                    })),
                    structured_payload: None,
                    summary_status: "pending".into(),
                    summary_id: None,
                    summarized_at: None,
                    created_at: r.created_at.clone(),
                })
                .collect::<Vec<_>>();
            db.import(&scope, &rows).await?;
        }
        Operation::Review { scope: layer } => {
            let kind = serde_json::from_value(json!(layer))?;
            context = Some(serde_json::to_value(db.review(&scope, kind).await?)?);
        }
        Operation::Change {
            scope: layer,
            fact_id,
            expected_revision,
            operation_id,
            action,
        } => {
            let kind = serde_json::from_value(json!(layer))?;
            let receipt = db
                .change(
                    &scope,
                    kind,
                    fact_id,
                    operation_id,
                    *expected_revision,
                    serde_json::from_value(action.clone())?,
                )
                .await?;
            context = Some(serde_json::to_value(receipt)?);
        }
        Operation::RequestSummary => db.request_summary(&scope).await?,
        Operation::Overview => {
            context = Some(serde_json::to_value(db.overview(&scope).await?)?);
        }
        Operation::Compose {
            current_turn_id,
            revision,
            budget,
        } => {
            let response = db
                .compose(
                    &scope,
                    Some(current_turn_id),
                    revision,
                    &ComposeContextPolicy {
                        max_memory_tokens: *budget,
                        max_recent_record_tokens: *budget,
                        max_thread_summary_tokens: *budget,
                        max_project_memory_tokens: *budget,
                        max_agent_memory_tokens: *budget,
                    },
                )
                .await?;
            context = Some(serde_json::to_value(response)?);
        }
    }
    Ok(HostResult::DeviceAgentMemory {
        thread_id: scope.thread,
        context,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::infrastructure::PostgresClientStorage;
    use chatos_local_agent_protocol::DeviceAgentMessage;

    #[tokio::test]
    async fn scoped_import_replay_and_compose_exclude_the_current_turn() {
        let temp = tempfile::tempdir().unwrap();
        let store =
            PostgresClientStorage::connect_local(temp.path().join("host.pgstore").as_path())
                .await
                .unwrap();
        let db = store.device_memory("owner", "chatos").await.unwrap();
        let mut cmd = Command {
            tenant_id: "owner".into(),
            source_id: "chatos".into(),
            thread_id: "client-agent:agent:a".into(),
            subject_id: "agent:a".into(),
            project_subject_id: Some("project:p".into()),
            operation: Operation::Ensure,
        };
        cmd.validate().unwrap();
        execute(&db, &cmd).await.unwrap();
        let mut record = DeviceAgentMessage {
            run_id: "r".into(),
            index: 1,
            turn_id: "t".into(),
            role: "tool".into(),
            content: "message".into(),
            created_at: "2026-01-01T00:00:00Z".into(),
        };
        cmd.operation = Operation::Import {
            records: vec![record.clone()],
        };
        assert!(cmd.validate().is_err());
        record.role = "user".into();
        cmd.operation = Operation::Import {
            records: vec![record],
        };
        cmd.validate().unwrap();
        for _ in 0..2 {
            execute(&db, &cmd).await.unwrap();
        }
        for (turn, project, count) in [("t", "p", 0), ("next", "p", 1), ("next", "q", 0)] {
            cmd.project_subject_id = Some(format!("project:{project}"));
            cmd.operation = Operation::Compose {
                current_turn_id: turn.into(),
                revision: "r".into(),
                budget: 2048,
            };
            let HostResult::DeviceAgentMemory {
                context: Some(response),
                ..
            } = execute(&db, &cmd).await.unwrap()
            else {
                panic!()
            };
            assert_eq!(response["recent_records"].as_array().unwrap().len(), count);
        }
        cmd.tenant_id = "other".into();
        assert!(execute(&db, &cmd).await.is_err());
        cmd.tenant_id = "owner".into();
        cmd.source_id = "elsewhere".into();
        assert!(execute(&db, &cmd).await.is_err());
        cmd.subject_id = "agent:other".into();
        assert!(cmd.validate().is_err());
    }
}
