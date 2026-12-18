#![cfg_attr(not(test), allow(dead_code))]

mod checkpoint;
mod memory;
mod model;
pub(super) use checkpoint::*;
#[cfg(test)]
mod tests;

use chatos_ai_runtime::{
    tool_call::{
        build_function_call_item, build_function_call_output_item, extract_tool_call_id,
        extract_tool_call_name, parse_tool_calls_value, tool_call_arguments_text,
    },
    AiRuntime, AiRuntimeOptions, AiSingleStepOutcome, AiSingleStepRequest, ModelRequest,
};
use serde::Serialize;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tauri::{AppHandle, Emitter};

use crate::authentication::{
    AuthenticationManager, GatewayModelConfig, GatewayNativeAgentRuntimeSettings,
};

use super::{
    execution::StoryPlanningExecutionLease,
    media::StoryStudioManager,
    memory::{
        assemble_memory_input, bind_memory, current_memory_query, memory_records, synced_digest,
        StoryMemoryAdapter,
    },
    planning::{
        project_fingerprint, StoryAgentContextPolicy, StoryAgentMessage, StoryAgentMessageRole,
        StoryAgentReceipt, StoryAgentRunPolicy, StoryAgentToolCall, StoryAgentUsage,
        StoryPlanningEvent, StoryPlanningRun, StoryPlanningRunSnapshot, StoryPlanningStage,
        StoryPlanningStatus,
    },
    projection::StoryProjectSnapshot,
    tools,
};

const STORY_PLANNING_EVENT: &str = "story-planning-run";
const MAXIMUM_TOOL_CALLS_PER_RESPONSE: usize = 32;

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct StoryPlanningOutcome {
    pub run: StoryPlanningRunSnapshot,
    pub project: Option<StoryProjectSnapshot>,
    pub stop_reason: Option<String>,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct StoryPlanningEventEnvelope {
    presentation_id: String,
    run: StoryPlanningRunSnapshot,
}

pub(super) struct StoryPlanningRuntime<'a> {
    pub authentication: &'a AuthenticationManager,
    pub manager: &'a StoryStudioManager,
    pub app: &'a AppHandle,
    pub owner_user_id: &'a str,
    pub authentication_generation: u64,
    pub presentation_id: &'a str,
}

impl StoryPlanningRuntime<'_> {
    pub(super) async fn start(
        &self,
        project_id: &str,
        stage: StoryPlanningStage,
        target_ids: Vec<String>,
        user_ideas: String,
    ) -> Result<StoryPlanningOutcome, String> {
        self.require_current().await?;
        let store = self.manager.store();
        let owner = self.owner_user_id.to_owned();
        let load_project_id = project_id.to_owned();
        let project = tauri::async_runtime::spawn_blocking(move || {
            store.load_native_project(&owner, &load_project_id)
        })
        .await
        .map_err(|_| "剧情项目读取任务异常退出。".to_owned())??;
        self.require_current().await?;
        let now = current_unix_milliseconds();
        let system_prompt = tools::system_prompt(&project);
        let source_length = project.source.chars().count();
        let target_count = target_ids.len();
        let goal_ideas = user_ideas.clone();
        let policy = self.managed_run_policy().await;
        let run = StoryPlanningRun::new(
            &project,
            self.owner_user_id,
            stage,
            target_ids,
            &user_ideas,
            policy,
            system_prompt,
            move |ideas| {
                tools::goal_prompt(
                    stage,
                    source_length,
                    target_count,
                    if ideas.is_empty() { &goal_ideas } else { ideas },
                )
            },
            now,
        )?;
        self.run(run, false).await
    }

    async fn managed_run_policy(&self) -> StoryAgentRunPolicy {
        let Ok(config) = self
            .authentication
            .managed_runtime_config_for_owner(self.owner_user_id)
            .await
        else {
            return StoryAgentRunPolicy::default();
        };
        config
            .native_agent_runtime_settings
            .as_ref()
            .and_then(story_policy_from_managed_settings)
            .unwrap_or_default()
    }

    pub(super) async fn resume(
        &self,
        project_id: &str,
        run_id: &str,
    ) -> Result<StoryPlanningOutcome, String> {
        self.require_current().await?;
        let store = self.manager.store();
        let owner = self.owner_user_id.to_owned();
        let project_id_owned = project_id.to_owned();
        let run_id_owned = run_id.to_owned();
        let (project, run) = tauri::async_runtime::spawn_blocking(move || {
            let project = store.load_native_project(&owner, &project_id_owned)?;
            let run = store.load_planning_run(&owner, &project_id_owned, &run_id_owned)?;
            Ok::<_, String>((project, run))
        })
        .await
        .map_err(|_| "剧情规划恢复任务异常退出。".to_owned())??;
        self.require_current().await?;
        if run.applied || run.abandoned_at_unix_ms.is_some() {
            return Err("剧情规划运行已经结束，不能恢复。".into());
        }
        let current = project_fingerprint(&project)?;
        let draft = project_fingerprint(&run.draft)?;
        if current != run.base_project_fingerprint
            && !(run.checkpoint.status == StoryPlanningStatus::Completed && current == draft)
        {
            return Err("项目已被修改，不能恢复旧规划；请保留草稿并启动新的规划。".into());
        }
        self.run(run, true).await
    }

    async fn run(
        &self,
        mut run: StoryPlanningRun,
        resume: bool,
    ) -> Result<StoryPlanningOutcome, String> {
        let lease = self.manager.planning_executions.begin(
            self.owner_user_id,
            self.authentication_generation,
            self.presentation_id,
            &run.project_id,
            run.id(),
        )?;
        let result = self.run_with_lease(&mut run, resume, &lease).await;
        self.manager.planning_executions.finish(&lease);
        result
    }

    async fn run_with_lease(
        &self,
        run: &mut StoryPlanningRun,
        resume: bool,
        lease: &StoryPlanningExecutionLease,
    ) -> Result<StoryPlanningOutcome, String> {
        if resume {
            prepare_for_resume(run)?;
        }
        bind_memory(
            run,
            self.owner_user_id,
            current_unix_milliseconds(),
            crate::authentication::device::enabled(),
        )?;
        let memory = if run.uses_cloud_memory {
            Some(StoryMemoryAdapter::for_owner(self.authentication, self.owner_user_id).await?)
        } else {
            None
        };
        self.persist(run, lease, "started", "Agent 运行开始 / 恢复")
            .await?;
        if run.checkpoint.status == StoryPlanningStatus::Completed {
            return self.apply_completed(run, lease).await;
        }
        run.checkpoint.status = StoryPlanningStatus::Running;
        run.checkpoint.stop_reason = None;
        self.persist(run, lease, "running", "剧情规划已进入运行状态")
            .await?;

        let model = match self.resolve_model(run).await {
            Ok(model) => model,
            Err(error) => {
                let message = error.clone();
                let _ = self.fail_model(run, lease, &message).await;
                return Err(error);
            }
        };
        match run.model_capability.as_ref() {
            Some(snapshot) if snapshot != &model.capability => {
                return Err("剧情规划运行的模型能力快照已变化，不能继续旧运行。".into())
            }
            Some(_) => {}
            None => {
                if run.checkpoint.model_calls > 0 {
                    return Err("剧情规划旧运行缺少冻结模型能力快照，不能继续发送模型请求。".into());
                }
                run.model_capability = Some(model.capability.clone());
                self.persist(run, lease, "model_capability_frozen", "已冻结模型能力快照")
                    .await?;
            }
        }
        let runtime = AiRuntime::builder()
            .with_max_iterations(run.policy.maximum_model_calls as usize)
            .with_request_read_timeout(Duration::from_secs(
                run.policy.request_timeout_seconds as u64,
            ))
            .build_runtime();
        let mut active_model_input: Option<Vec<Value>> = None;
        let mut active_checkpoint_message_count = run.checkpoint.messages.len();
        let mut last_accounting = Instant::now();
        loop {
            if let Err(message) = self.require_active(lease).await {
                run.checkpoint.status = StoryPlanningStatus::Paused;
                run.checkpoint.stop_reason = Some(message.clone());
                let _ = self
                    .persist(run, lease, "paused", "账号或页面状态已变化，运行已暂停")
                    .await;
                return Err(message);
            }
            if let Err(error) = self.synchronize_memory(run, lease, memory.as_ref()).await {
                let _ = self.fail_memory(run, lease, &error).await;
                return Err(error);
            }
            if let Some(input) = active_model_input.as_mut() {
                if active_checkpoint_message_count > run.checkpoint.messages.len() {
                    return Err("剧情规划历史记录与当前运行不匹配。".into());
                }
                if active_checkpoint_message_count < run.checkpoint.messages.len() {
                    input.extend(checkpoint_input(
                        &run.checkpoint.messages[active_checkpoint_message_count..],
                    )?);
                    active_checkpoint_message_count = run.checkpoint.messages.len();
                }
            }
            let now = Instant::now();
            run.checkpoint.elapsed_seconds += now.duration_since(last_accounting).as_secs_f64();
            last_accounting = now;
            if run.checkpoint.elapsed_seconds >= f64::from(run.policy.run_timeout_seconds) {
                return self
                    .stop(
                        run,
                        lease,
                        StoryPlanningStatus::Failed,
                        "剧情规划已达到运行时限。",
                        "timeout",
                    )
                    .await;
            }
            if run.checkpoint.pending_calls.is_empty() && tools::validate_completion(run).is_ok() {
                run.checkpoint.completion_result =
                    Some("本阶段规划完成，已通过客户端校验。".into());
                run.checkpoint.result = run.checkpoint.completion_result.clone();
                run.checkpoint.status = StoryPlanningStatus::Completed;
                self.persist(run, lease, "completed", "业务完成条件已确认")
                    .await?;
                return self.apply_completed(run, lease).await;
            }
            if !run.checkpoint.pending_calls.is_empty() {
                self.execute_pending_call(run, lease).await?;
                continue;
            }
            if run.checkpoint.model_calls >= run.policy.maximum_model_calls {
                return self
                    .stop(
                        run,
                        lease,
                        StoryPlanningStatus::LimitReached,
                        "已达到设置中的模型调用上限，未完成的操作需要人工确认。",
                        "limit_reached",
                    )
                    .await;
            }
            if run.checkpoint.no_progress_rounds >= u32::from(run.policy.maximum_no_progress_rounds)
            {
                return self
                    .stop(
                        run,
                        lease,
                        StoryPlanningStatus::Paused,
                        "连续无进展，已暂停。请检查工具错误或调整设置后继续。",
                        "no_progress",
                    )
                    .await;
            }
            if active_model_input.is_none() && memory.is_none() {
                // Each story thread is private to one run. Preserve the exact live tool
                // exchange on resume, including provider items omitted from portable memory.
                active_model_input = Some(checkpoint_input(&run.checkpoint.messages)?);
                active_checkpoint_message_count = run.checkpoint.messages.len();
            }
            if let (None, Some(memory)) = (&active_model_input, memory.as_ref()) {
                let scope = run
                    .checkpoint
                    .memory
                    .as_ref()
                    .ok_or_else(|| "剧情规划历史记录无效。".to_owned())?
                    .scope
                    .clone();
                let (query_text, current_turn_id) = current_memory_query(run)?;
                let response = match tokio::select! {
                    _ = lease.cancellation.cancelled() => Err("剧情规划已取消。".into()),
                    response = memory.compose(
                        self.owner_user_id,
                        &scope,
                        &model.capability,
                        query_text.as_str(),
                        current_turn_id.as_str(),
                    ) => response,
                } {
                    Ok(response) => response,
                    Err(error) => {
                        let _ = self.fail_memory(run, lease, &error).await;
                        return Err(error);
                    }
                };
                self.require_active(lease).await?;
                let assembled = match assemble_memory_input(run, &response) {
                    Ok(input) => input,
                    Err(error) => {
                        let _ = self.fail_memory(run, lease, &error).await;
                        return Err(error);
                    }
                };
                active_model_input = Some(assembled);
                active_checkpoint_message_count = run.checkpoint.messages.len();
                self.persist(run, lease, "memory_composed", "已装配当前运行的历史上下文")
                    .await?;
            }
            if let Err(error) = self
                .model_step(
                    run,
                    lease,
                    &model,
                    &runtime,
                    active_model_input
                        .as_mut()
                        .ok_or_else(|| "剧情规划历史上下文无效。".to_owned())?,
                )
                .await
            {
                if lease.cancellation.is_cancelled()
                    || !self.manager.planning_executions.accepts(lease)
                {
                    return Err(error);
                }
                if run.checkpoint.status == StoryPlanningStatus::Running {
                    let message = error.clone();
                    let _ = self.fail_model(run, lease, &message).await;
                }
                return Err(error);
            }
        }
    }

    async fn execute_pending_call(
        &self,
        run: &mut StoryPlanningRun,
        lease: &StoryPlanningExecutionLease,
    ) -> Result<(), String> {
        let call = run
            .checkpoint
            .pending_calls
            .first()
            .cloned()
            .ok_or_else(|| "剧情规划工具队列无效。".to_owned())?;
        if let Some(saved) = run.checkpoint.receipts.get(&call.id).cloned() {
            run.checkpoint.messages.push(StoryAgentMessage {
                role: StoryAgentMessageRole::Tool,
                content: saved.content,
                tool_calls: Vec::new(),
                tool_call_id: Some(call.id),
                response_output_json: None,
                usage: None,
            });
            run.checkpoint.pending_calls.remove(0);
            run.checkpoint.in_flight_call_id = None;
            self.persist(run, lease, "tool_recovered", "已恢复持久化工具结果")
                .await?;
            return Ok(());
        }
        run.checkpoint.in_flight_call_id = Some(call.id.clone());
        self.persist(run, lease, "tool_started", &call.name).await?;
        self.require_active(lease).await?;

        let mut next = run.clone();
        let outcome = tools::execute(&call, &mut next);
        let fingerprint = call_fingerprint(&call);
        let repeated = next
            .checkpoint
            .observations
            .get(&fingerprint)
            .is_some_and(|value| value == &outcome.content);
        let mut model_outcome = outcome.clone();
        if repeated {
            model_outcome.made_progress = false;
        }
        next.checkpoint
            .observations
            .insert(fingerprint.clone(), outcome.content.clone());
        next.checkpoint
            .call_fingerprints
            .insert(call.id.clone(), fingerprint);
        next.checkpoint
            .receipts
            .insert(call.id.clone(), outcome.clone());
        next.tool_receipts.insert(
            call.id.clone(),
            StoryAgentReceipt {
                name: call.name.clone(),
                arguments: call.arguments.clone(),
                outcome: outcome.clone(),
            },
        );
        next.checkpoint.in_flight_call_id = None;
        next.checkpoint.pending_calls.remove(0);
        next.checkpoint.messages.push(StoryAgentMessage {
            role: StoryAgentMessageRole::Tool,
            content: model_outcome.content.clone(),
            tool_calls: Vec::new(),
            tool_call_id: Some(call.id),
            response_output_json: None,
            usage: None,
        });
        if model_outcome.made_progress && !model_outcome.is_error {
            next.checkpoint.no_progress_rounds = 0;
        }
        if call.name == "story_finish" && !outcome.is_error {
            next.checkpoint.completion_result = Some(outcome.content.clone());
        }
        self.require_active(lease).await?;
        *run = next;
        self.persist(
            run,
            lease,
            if model_outcome.is_error {
                "tool_rejected"
            } else {
                "tool_completed"
            },
            &format!("{}：{}", call.name, clipped(&model_outcome.content, 400)),
        )
        .await
    }

    async fn stop<T>(
        &self,
        run: &mut StoryPlanningRun,
        lease: &StoryPlanningExecutionLease,
        status: StoryPlanningStatus,
        reason: &str,
        kind: &str,
    ) -> Result<T, String> {
        run.checkpoint.status = status;
        run.checkpoint.stop_reason = Some(reason.into());
        self.persist(run, lease, kind, reason).await?;
        Err(reason.into())
    }

    async fn persist(
        &self,
        run: &mut StoryPlanningRun,
        lease: &StoryPlanningExecutionLease,
        kind: &str,
        detail: &str,
    ) -> Result<(), String> {
        self.require_active(lease).await?;
        run.updated_at_unix_ms = current_unix_milliseconds();
        run.events.push(StoryPlanningEvent {
            id: uuid::Uuid::new_v4().to_string(),
            date_unix_ms: run.updated_at_unix_ms,
            kind: kind.into(),
            detail: clipped(detail, 1_000),
            model_calls: run.checkpoint.model_calls,
        });
        let store = self.manager.store();
        let owner = self.owner_user_id.to_owned();
        let value = run.clone();
        tauri::async_runtime::spawn_blocking(move || store.save_planning_run(&owner, &value))
            .await
            .map_err(|_| "剧情规划保存任务异常退出。".to_owned())??;
        self.require_active(lease).await?;
        self.publish(run, lease)
    }

    fn publish(
        &self,
        run: &StoryPlanningRun,
        lease: &StoryPlanningExecutionLease,
    ) -> Result<(), String> {
        if !self.manager.planning_executions.accepts(lease) {
            return Err("剧情规划执行身份已经变化。".into());
        }
        self.app
            .emit(
                STORY_PLANNING_EVENT,
                StoryPlanningEventEnvelope {
                    presentation_id: self.presentation_id.to_owned(),
                    run: run.snapshot(self.owner_user_id),
                },
            )
            .map_err(|_| "剧情规划状态发布失败。".into())
    }

    async fn require_active(&self, lease: &StoryPlanningExecutionLease) -> Result<(), String> {
        self.require_current().await?;
        if lease.cancellation.is_cancelled() || !self.manager.planning_executions.accepts(lease) {
            return Err("剧情规划已被页面关闭、账号切换或更新的请求取消。".into());
        }
        Ok(())
    }

    async fn require_current(&self) -> Result<(), String> {
        self.authentication
            .require_session_generation(self.owner_user_id, self.authentication_generation)
            .await
    }
}

pub(super) async fn abandon_run(
    authentication: &AuthenticationManager,
    manager: &StoryStudioManager,
    owner_user_id: &str,
    authentication_generation: u64,
    project_id: &str,
    run_id: &str,
) -> Result<StoryPlanningRunSnapshot, String> {
    authentication
        .require_session_generation(owner_user_id, authentication_generation)
        .await?;
    manager.planning_executions.cancel_run(
        owner_user_id,
        authentication_generation,
        project_id,
        run_id,
    );
    let store = manager.store();
    let owner = owner_user_id.to_owned();
    let project_id = project_id.to_owned();
    let run_id = run_id.to_owned();
    let run = tauri::async_runtime::spawn_blocking(move || {
        let mut run = store.load_planning_run(&owner, &project_id, &run_id)?;
        if run.applied || run.abandoned_at_unix_ms.is_some() {
            return Err("剧情规划运行已经结束，不能重复放弃。".into());
        }
        let now = current_unix_milliseconds();
        run.abandoned_at_unix_ms = Some(now);
        run.checkpoint.stop_reason = Some("用户已放弃这份中断草稿；正式项目未被修改。".into());
        run.updated_at_unix_ms = now;
        run.events.push(StoryPlanningEvent {
            id: uuid::Uuid::new_v4().to_string(),
            date_unix_ms: now,
            kind: "abandoned".into(),
            detail: "用户放弃中断草稿，正式项目保持不变".into(),
            model_calls: run.checkpoint.model_calls,
        });
        store.save_planning_run(&owner, &run)?;
        Ok::<_, String>(run)
    })
    .await
    .map_err(|_| "剧情规划放弃任务异常退出。".to_owned())??;
    authentication
        .require_session_generation(owner_user_id, authentication_generation)
        .await?;
    Ok(run.snapshot(owner_user_id))
}
