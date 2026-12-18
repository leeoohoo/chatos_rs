use super::*;

impl StoryPlanningRuntime<'_> {
    pub(super) async fn synchronize_memory(
        &self,
        run: &mut StoryPlanningRun,
        lease: &StoryPlanningExecutionLease,
        adapter: &StoryMemoryAdapter,
    ) -> Result<(), String> {
        loop {
            let memory = run
                .checkpoint
                .memory
                .as_ref()
                .ok_or_else(|| "剧情规划历史记录无效。".to_owned())?
                .clone();
            if !memory.thread_created {
                self.persist(run, lease, "memory_connecting", "正在连接当前运行的历史")
                    .await?;
                tokio::select! {
                    _ = lease.cancellation.cancelled() => return Err("剧情规划已取消。".into()),
                    result = adapter.ensure_thread(self.owner_user_id, &memory.scope) => result?,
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
        self.authentication
            .save_model_credential(self.owner_user_id, &model_id, &model.api_key)?;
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
