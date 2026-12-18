use super::*;
use crate::host_lifecycle::HostManager;
use chatos_local_agent_protocol::{
    DeviceAgentMemoryCommand, DeviceAgentMemoryOperation, DeviceAgentMessage, HostCommand,
    HostResult,
};
use tauri::Manager;

fn device_messages(
    records: &[memory_engine_sdk::UpsertRecordInput],
) -> Result<Vec<DeviceAgentMessage>, String> {
    let invalid = || "剧情记录缺少运行标识。".to_owned();
    records
        .iter()
        .filter(|r| {
            matches!(r.role.as_str(), "user" | "assistant")
                && r.structured_payload
                    .as_ref()
                    .is_none_or(|v| v.get("tool_calls").is_none())
        })
        .map(|r| {
            let metadata = r.metadata.as_ref().ok_or_else(invalid)?;
            Ok(DeviceAgentMessage {
                run_id: metadata["client_agent_run_id"]
                    .as_str()
                    .ok_or_else(invalid)?
                    .into(),
                index: metadata["client_agent_message_index"]
                    .as_u64()
                    .ok_or_else(invalid)?,
                turn_id: metadata["conversation_turn_id"]
                    .as_str()
                    .ok_or_else(invalid)?
                    .into(),
                role: r.role.clone(),
                content: r.content.clone(),
                created_at: r.created_at.clone(),
            })
        })
        .collect()
}

impl StoryPlanningRuntime<'_> {
    async fn device_memory(
        &self,
        scope: &crate::story_studio::planning::StoryAgentMemoryScope,
        operation: DeviceAgentMemoryOperation,
    ) -> Result<(), String> {
        self.require_current().await?;
        let host = self
            .app
            .try_state::<HostManager>()
            .ok_or("本机记忆服务未启动。")?;
        let result = host
            .execute(HostCommand::DeviceAgentMemory(DeviceAgentMemoryCommand {
                tenant_id: self.owner_user_id.into(),
                source_id: scope.source_id.clone(),
                thread_id: scope.thread_id.clone(),
                subject_id: scope.subject_id.clone(),
                project_subject_id: Some(scope.project_subject_id.clone()),
                operation,
            }))
            .await?;
        match result {
            HostResult::DeviceAgentMemory {
                thread_id,
                context: None,
            } if thread_id == scope.thread_id => Ok(()),
            _ => Err("本机记忆范围不匹配。".into()),
        }
    }

    pub(super) async fn synchronize_memory(
        &self,
        run: &mut StoryPlanningRun,
        lease: &StoryPlanningExecutionLease,
        adapter: Option<&StoryMemoryAdapter>,
    ) -> Result<(), String> {
        loop {
            let memory = run
                .checkpoint
                .memory
                .as_ref()
                .ok_or_else(|| "剧情规划历史记录无效。".to_owned())?
                .clone();
            if memory.device == adapter.is_some() {
                return Err("记忆存储模式不一致。".into());
            }
            if !memory.thread_created {
                self.persist(run, lease, "memory_connecting", "正在连接当前运行的历史")
                    .await?;
                tokio::select! {
                    _ = lease.cancellation.cancelled() => return Err("剧情规划已取消。".into()),
                    result = async {
                        if let Some(adapter) = adapter {
                            adapter.ensure_thread(self.owner_user_id, &memory.scope).await
                        } else {
                            self.device_memory(&memory.scope, DeviceAgentMemoryOperation::Ensure).await
                        }
                    } => result?,
                }
                self.require_active(lease).await?;
                run.checkpoint
                    .memory
                    .as_mut()
                    .ok_or_else(|| "剧情规划历史记录无效。".to_owned())?
                    .thread_created = true;
                self.persist(run, lease, "memory_connected", "运行历史已连接")
                    .await?;
                continue;
            }
            if memory.synced_message_count >= run.checkpoint.messages.len() {
                return Ok(());
            }
            let start = memory.synced_message_count;
            let reconciling = memory.sync_in_flight_end.is_some();
            let end = memory
                .sync_in_flight_end
                .unwrap_or_else(|| (start + 32).min(run.checkpoint.messages.len()));
            if !reconciling {
                run.checkpoint
                    .memory
                    .as_mut()
                    .ok_or_else(|| "剧情规划历史记录无效。".to_owned())?
                    .sync_in_flight_end = Some(end);
                self.persist(
                    run,
                    lease,
                    "memory_syncing",
                    &format!("正在同步运行记录 {}–{}", start + 1, end),
                )
                .await?;
            }
            let records = memory_records(run, start, end)?;
            if let Some(adapter) = adapter {
                if reconciling {
                    tokio::select! {
                        _ = lease.cancellation.cancelled() => return Err("剧情规划已取消。".into()),
                        result = adapter.reconcile_records(self.owner_user_id, &memory.scope, &records) => result?,
                    }
                } else {
                    tokio::select! {
                        _ = lease.cancellation.cancelled() => return Err("剧情规划已取消。".into()),
                        result = adapter.sync_records(self.owner_user_id, &memory.scope, records) => result?,
                    }
                }
            } else {
                let records = device_messages(&records)?;
                if !records.is_empty() {
                    tokio::select! {
                        _ = lease.cancellation.cancelled() => return Err("剧情规划已取消。".into()),
                        result = self.device_memory(&memory.scope, DeviceAgentMemoryOperation::Import {records}) => result?,
                    }
                }
            }
            self.require_active(lease).await?;
            let digest = synced_digest(run, end)?;
            let checkpoint = run
                .checkpoint
                .memory
                .as_mut()
                .ok_or_else(|| "剧情规划历史记录无效。".to_owned())?;
            checkpoint.synced_message_count = end;
            checkpoint.sync_in_flight_end = None;
            checkpoint.synced_digest = digest;
            self.persist(
                run,
                lease,
                "memory_synced",
                &format!("已同步 {end} 条运行记录"),
            )
            .await?;
        }
    }

    pub(super) async fn fail_memory(
        &self,
        run: &mut StoryPlanningRun,
        lease: &StoryPlanningExecutionLease,
        message: &str,
    ) -> Result<(), String> {
        run.checkpoint.status = StoryPlanningStatus::Failed;
        run.checkpoint.stop_reason = Some(message.to_owned());
        self.persist(
            run,
            lease,
            "memory_failed",
            "历史服务暂时不可用，运行记录已保存",
        )
        .await
    }

    pub(super) async fn resolve_model(
        &self,
        run: &StoryPlanningRun,
    ) -> Result<ResolvedStoryModel, String> {
        let model_id = run.draft.models.text_model_id.clone();
        let mut values = self
            .authentication
            .resolved_models_for_owner(self.owner_user_id, vec![model_id.clone()])
            .await
            .map_err(|error| error.message)?;
        self.require_current().await?;
        if values.len() != 1 {
            return Err("所选文字模型已不可用。".into());
        }
        let model = resolved_model(self.owner_user_id, &model_id, values.remove(0))?;
        if !crate::authentication::device::enabled() {
            self.authentication.save_model_credential(
                self.owner_user_id,
                &model_id,
                &model.api_key,
            )?;
        }
        self.require_current().await?;
        Ok(model)
    }

    pub(super) async fn apply_completed(
        &self,
        run: &mut StoryPlanningRun,
        lease: &StoryPlanningExecutionLease,
    ) -> Result<StoryPlanningOutcome, String> {
        self.require_active(lease).await?;
        let store = self.manager.store();
        let owner = self.owner_user_id.to_owned();
        let apply_run = run.clone();
        let now = current_unix_milliseconds();
        let (applied, project) = tauri::async_runtime::spawn_blocking(move || {
            store.apply_planning_run(&owner, &apply_run, now)
        })
        .await
        .map_err(|_| "剧情规划应用任务异常退出。".to_owned())??;
        self.require_active(lease).await?;
        *run = applied;
        self.publish(run, lease)?;
        Ok(StoryPlanningOutcome {
            run: run.snapshot(self.owner_user_id),
            project: Some(StoryProjectSnapshot::from_project(&project)),
            stop_reason: None,
        })
    }

    pub(super) async fn fail_model(
        &self,
        run: &mut StoryPlanningRun,
        lease: &StoryPlanningExecutionLease,
        message: &str,
    ) -> Result<(), String> {
        run.checkpoint.status = StoryPlanningStatus::Failed;
        run.checkpoint.stop_reason = Some(safe_provider_error(message));
        self.persist(
            run,
            lease,
            "model_request_failed",
            "模型请求失败，运行记录已保存",
        )
        .await?;
        Err(run
            .checkpoint
            .stop_reason
            .clone()
            .unwrap_or_else(|| "模型请求失败。".into()))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn device_story_projection_excludes_tool_calls_and_opaque_provider_data() {
        let records = [
            ("user", false),
            ("assistant", true),
            ("tool", false),
            ("assistant", false),
        ]
        .into_iter()
        .enumerate()
        .map(
            |(index, (role, call))| memory_engine_sdk::UpsertRecordInput {
                id: format!("client-agent:run:message:{index}"),
                external_record_id: None,
                role: role.into(),
                content: format!("record-{index}"),
                record_type: "message".into(),
                structured_payload: call.then(|| json!({"tool_calls":[{"name":"tool"}]})),
                metadata: Some(
                    json!({"client_agent_run_id":"run","client_agent_message_index":index,
                    "conversation_turn_id":"turn","responses_output":"opaque"}),
                ),
                created_at: "2026-01-01T00:00:00Z".into(),
            },
        )
        .collect::<Vec<_>>();
        let projected = device_messages(&records).unwrap();
        assert_eq!(
            projected.iter().map(|m| m.index).collect::<Vec<_>>(),
            [0, 3]
        );
        assert!(!serde_json::to_string(&projected)
            .unwrap()
            .contains("opaque"));
    }
}
