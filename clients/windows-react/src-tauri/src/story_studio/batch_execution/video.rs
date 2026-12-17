use super::*;

impl StoryMediaBatchRuntime<'_> {
    pub(super) async fn execute_video_step(
        &self,
        batch: &mut StoryMediaBatchRecord,
        index: usize,
        step: &StoryMediaBatchStoredStep,
    ) -> Result<(), String> {
        let generation = self.authentication_generation;
        let mut project = self.load_project(&batch.project_id).await?;
        let completed_video = project
            .segments
            .iter()
            .find(|segment| segment.id == step.target_id)
            .and_then(|segment| {
                segment.video.as_ref().map(|video| {
                    let known_job = batch.steps[index].provider_job_id.as_deref().or_else(|| {
                        segment
                            .attempt
                            .as_ref()
                            .and_then(|attempt| attempt.job_id.as_deref())
                    });
                    (
                        segment.title.clone(),
                        video.job_id.clone(),
                        known_job == Some(&video.job_id),
                    )
                })
            });
        if let Some((title, video_job_id, true)) = completed_video {
            let manager = self.story_manager.clone();
            let owner = self.owner_user_id.to_owned();
            let segment_id = step.target_id.clone();
            tauri::async_runtime::spawn_blocking(move || {
                manager.recover_actual_video_last_frame(&owner, project, &segment_id)
            })
            .await
            .map_err(|_| "剧情视频尾帧恢复任务异常退出。".to_owned())?;
            self.require_current().await?;
            batch.steps[index].provider_job_id = Some(video_job_id);
            batch.steps[index].completed = true;
            batch.steps[index].progress_status = Some("completed".into());
            push_event(batch, &format!("视频已保存：{title}"));
            self.adopt_known_project(batch).await?;
            return Ok(());
        }

        if batch.steps[index].generation_intent_id.is_none() {
            let base_fingerprint = project_fingerprint(&project)?;
            let manager = self.story_manager.clone();
            let owner = self.owner_user_id.to_owned();
            let presentation = self.presentation_id.to_owned();
            let request = StoryVideoGenerationStartInput {
                project_id: batch.project_id.clone(),
                base_fingerprint,
                segment_id: step.target_id.clone(),
                size: "768P".into(),
                user_ideas: batch.user_ideas.clone().unwrap_or_default(),
            };
            let intent = tauri::async_runtime::spawn_blocking(move || {
                manager.begin_video_generation(&owner, generation, &presentation, request)
            })
            .await
            .map_err(|_| "剧情视频生成准备任务异常退出。".to_owned())??;
            self.require_current().await?;
            batch.steps[index].generation_intent_id = Some(intent.attempt_id.clone());
            batch.steps[index].progress_status = Some("submitting".into());
            push_event(batch, &format!("提交视频：{}", step.target_id));
            self.adopt_known_project(batch).await?;

            let submitted = self
                .media_manager
                .submit_story_video(
                    self.authentication,
                    self.owner_user_id,
                    generation,
                    intent.provider_request,
                )
                .await;
            self.require_current().await?;
            match submitted {
                Ok(job) => {
                    let manager = self.story_manager.clone();
                    let owner = self.owner_user_id.to_owned();
                    let presentation = self.presentation_id.to_owned();
                    let project_id = intent.project_id;
                    let segment_id = intent.segment_id;
                    let attempt_id = intent.attempt_id;
                    let job_id = job.job_id;
                    let saved_job_id = job_id.clone();
                    let status = job.status;
                    let saved_status = status.clone();
                    tauri::async_runtime::spawn_blocking(move || {
                        manager.record_video_submission(
                            &owner,
                            generation,
                            &presentation,
                            StoryVideoGenerationPollInput {
                                project_id,
                                segment_id,
                            },
                            &attempt_id,
                            &saved_job_id,
                            &saved_status,
                        )
                    })
                    .await
                    .map_err(|_| "剧情视频任务身份保存异常退出。".to_owned())??;
                    batch.steps[index].provider_job_id = Some(job_id);
                    batch.steps[index].progress_status = Some(status.clone());
                    push_event(batch, &format!("{}：{}", step.target_id, status));
                    self.adopt_known_project(batch).await?;
                }
                Err(error) => {
                    let manager = self.story_manager.clone();
                    let owner = self.owner_user_id.to_owned();
                    let presentation = self.presentation_id.to_owned();
                    let project_id = intent.project_id;
                    let segment_id = intent.segment_id;
                    let attempt_id = intent.attempt_id;
                    let message = error.message;
                    let saved_message = message.clone();
                    let before_submission = !error.request_may_have_been_submitted;
                    tauri::async_runtime::spawn_blocking(move || {
                        manager.record_video_failure(
                            &owner,
                            generation,
                            &presentation,
                            &project_id,
                            &segment_id,
                            &attempt_id,
                            &saved_message,
                            before_submission,
                        )
                    })
                    .await
                    .map_err(|_| "剧情视频失败状态保存异常退出。".to_owned())??;
                    batch.steps[index].progress_status = Some(
                        if before_submission {
                            "failed"
                        } else {
                            "submission_unknown"
                        }
                        .into(),
                    );
                    self.adopt_known_project(batch).await?;
                    return Err(message);
                }
            }
            project = self.load_project(&batch.project_id).await?;
        }

        let segment = project
            .segments
            .iter()
            .find(|segment| segment.id == step.target_id)
            .ok_or_else(|| "剧情分段已不存在。".to_owned())?;
        if batch.steps[index].provider_job_id.is_none() {
            let matching_attempt = segment.attempt.as_ref().filter(|attempt| {
                batch.steps[index].generation_intent_id.as_deref() == Some(attempt.id.as_str())
            });
            if let Some(job_id) = matching_attempt.and_then(|attempt| attempt.job_id.clone()) {
                batch.steps[index].provider_job_id = Some(job_id);
                self.adopt_known_project(batch).await?;
            } else {
                return Err("视频提交没有可靠的服务商任务 ID，请先核对账单。".into());
            }
        }

        loop {
            self.require_current().await?;
            let manager = self.story_manager.clone();
            let owner = self.owner_user_id.to_owned();
            let presentation = self.presentation_id.to_owned();
            let request = StoryVideoGenerationPollInput {
                project_id: batch.project_id.clone(),
                segment_id: step.target_id.clone(),
            };
            let intent = tauri::async_runtime::spawn_blocking(move || {
                manager.prepare_video_poll(&owner, generation, &presentation, request)
            })
            .await
            .map_err(|_| "剧情视频任务读取异常退出。".to_owned())??;
            let polled = self
                .media_manager
                .poll_story_video(
                    self.authentication,
                    self.owner_user_id,
                    generation,
                    &intent.attempt.model_config_id,
                    &intent.provider_job_id,
                )
                .await;
            self.require_current().await?;
            let manager = self.story_manager.clone();
            let owner = self.owner_user_id.to_owned();
            let presentation = self.presentation_id.to_owned();
            let project_id = intent.project_id;
            let segment_id = intent.segment_id;
            let attempt_id = intent.attempt.id;
            match polled {
                Ok(StoryVideoPollOutcome::Waiting {
                    job_id,
                    status,
                    percent: _,
                }) => {
                    let saved_job_id = job_id.clone();
                    let saved_status = status.clone();
                    tauri::async_runtime::spawn_blocking(move || {
                        manager.record_video_waiting(
                            &owner,
                            generation,
                            &presentation,
                            &project_id,
                            &segment_id,
                            &attempt_id,
                            &saved_job_id,
                            &saved_status,
                        )
                    })
                    .await
                    .map_err(|_| "剧情视频进度保存异常退出。".to_owned())??;
                    batch.steps[index].provider_job_id = Some(job_id);
                    if batch.steps[index].progress_status.as_deref() != Some(status.as_str()) {
                        batch.steps[index].progress_status = Some(status.clone());
                        push_event(batch, &format!("{}：{}", step.target_id, status));
                    }
                    self.adopt_known_project(batch).await?;
                    tokio::time::sleep(VIDEO_POLL_INTERVAL).await;
                }
                Ok(StoryVideoPollOutcome::Completed {
                    job_id,
                    model_name,
                    bytes,
                }) => {
                    let saved_job_id = job_id.clone();
                    tauri::async_runtime::spawn_blocking(move || {
                        manager.complete_video_generation(
                            &owner,
                            generation,
                            &presentation,
                            &project_id,
                            &segment_id,
                            &attempt_id,
                            saved_job_id,
                            model_name,
                            &bytes,
                        )
                    })
                    .await
                    .map_err(|_| "剧情视频保存任务异常退出。".to_owned())??;
                    batch.steps[index].provider_job_id = Some(job_id);
                    batch.steps[index].completed = true;
                    batch.steps[index].progress_status = Some("completed".into());
                    push_event(batch, &format!("视频已保存：{}", step.target_id));
                    self.adopt_known_project(batch).await?;
                    return Ok(());
                }
                Ok(StoryVideoPollOutcome::Failed { message }) | Err(message) => {
                    let saved_message = message.clone();
                    tauri::async_runtime::spawn_blocking(move || {
                        manager.record_video_failure(
                            &owner,
                            generation,
                            &presentation,
                            &project_id,
                            &segment_id,
                            &attempt_id,
                            &saved_message,
                            false,
                        )
                    })
                    .await
                    .map_err(|_| "剧情视频失败状态保存异常退出。".to_owned())??;
                    batch.steps[index].progress_status = Some("failed".into());
                    self.adopt_known_project(batch).await?;
                    return Err(message);
                }
            }
        }
    }
}
