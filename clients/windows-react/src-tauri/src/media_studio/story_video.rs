use super::*;

impl MediaStudioManager {
    /// Starts one Story video provider job. Story owns the durable attempt while Media Studio
    /// owns credentials, provider wire data and the provider-specific response contract.
    pub(crate) async fn submit_story_video(
        &self,
        authentication: &AuthenticationManager,
        owner_user_id: &str,
        authentication_generation: u64,
        request: StoryVideoProviderRequest,
    ) -> Result<StorySubmittedVideoJob, StoryVideoProviderError> {
        let runtime = self
            .resolve_story_video_runtime(
                authentication,
                owner_user_id,
                authentication_generation,
                &request.model_config_id,
            )
            .await
            .map_err(|message| StoryVideoProviderError {
                message,
                request_may_have_been_submitted: false,
            })?;
        let provider_request = VideoGenerationRequest {
            model_config_id: request.model_config_id,
            prompt: request.prompt,
            size: request.size,
            seconds: request.seconds,
            ratio: request.ratio,
            input_image: request.first_frame.map(story_video_input),
            last_frame_image: request.last_frame.map(story_video_input),
            reference_video: request.reference_video.map(story_video_input),
            reference_audio: None,
            reference_purpose: match request.reference_purpose {
                StoryVideoReferencePurpose::Reference => VideoReferencePurpose::Reference,
                StoryVideoReferencePurpose::Edit => VideoReferencePurpose::Edit,
                StoryVideoReferencePurpose::Extend => VideoReferencePurpose::Extend,
            },
            client_request_id: request.attempt_id,
        };
        let wire = make_video_create_request(&runtime, &provider_request).map_err(|message| {
            StoryVideoProviderError {
                message,
                request_may_have_been_submitted: false,
            }
        })?;
        let response = self
            .provider_client
            .post(wire.url)
            .header(reqwest::header::ACCEPT, "application/json")
            .header(reqwest::header::CONTENT_TYPE, "application/json")
            .bearer_auth(&runtime.api_key)
            .body(wire.body)
            .send()
            .await
            .map_err(|_| StoryVideoProviderError {
                message: "无法连接剧情视频模型服务。".into(),
                request_may_have_been_submitted: true,
            })?;
        let status = response.status();
        let body = read_bounded_response(
            response,
            MAXIMUM_VIDEO_JOB_RESPONSE_BYTES,
            "无法读取剧情视频模型响应。",
            "模型返回的剧情视频任务数据过大。",
        )
        .await
        .map_err(|message| StoryVideoProviderError {
            message,
            request_may_have_been_submitted: status.is_success(),
        })?;
        if !status.is_success() {
            return Err(StoryVideoProviderError {
                message: format!(
                    "创建剧情视频任务失败（HTTP {}）：{}",
                    status.as_u16(),
                    provider_error_detail(&body, &runtime.api_key)
                ),
                request_may_have_been_submitted: false,
            });
        }
        let job = parse_video_job(&body, &runtime.api_key).map_err(|message| {
            StoryVideoProviderError {
                message,
                request_may_have_been_submitted: true,
            }
        })?;
        authentication
            .require_session_generation(owner_user_id, authentication_generation)
            .await
            .map_err(|message| StoryVideoProviderError {
                message,
                request_may_have_been_submitted: true,
            })?;
        if job.is_failed() {
            return Err(StoryVideoProviderError {
                message: format!(
                    "剧情视频生成失败：{}",
                    job.error_message
                        .as_deref()
                        .filter(|value| !value.trim().is_empty())
                        .unwrap_or("模型未提供失败原因")
                ),
                request_may_have_been_submitted: true,
            });
        }
        Ok(StorySubmittedVideoJob {
            job_id: job.id,
            status: job.status,
            percent: job.progress,
        })
    }

    #[allow(clippy::too_many_arguments)]
    pub(crate) async fn poll_story_video(
        &self,
        authentication: &AuthenticationManager,
        owner_user_id: &str,
        authentication_generation: u64,
        model_config_id: &str,
        provider_job_id: &str,
    ) -> Result<StoryVideoPollOutcome, String> {
        let runtime = self
            .resolve_story_video_runtime(
                authentication,
                owner_user_id,
                authentication_generation,
                model_config_id,
            )
            .await?;
        let url = video_job_endpoint(&runtime, provider_job_id)?;
        let response = self
            .provider_client
            .get(url)
            .header(reqwest::header::ACCEPT, "application/json")
            .bearer_auth(&runtime.api_key)
            .send()
            .await
            .map_err(|_| "无法查询剧情视频生成任务。".to_owned())?;
        let status = response.status();
        let body = read_bounded_response(
            response,
            MAXIMUM_VIDEO_JOB_RESPONSE_BYTES,
            "无法读取剧情视频任务响应。",
            "模型返回的剧情视频任务数据过大。",
        )
        .await?;
        if !status.is_success() {
            return Err(format!(
                "查询剧情视频任务失败（HTTP {}）：{}",
                status.as_u16(),
                provider_error_detail(&body, &runtime.api_key)
            ));
        }
        authentication
            .require_session_generation(owner_user_id, authentication_generation)
            .await?;
        let job = parse_video_job(&body, &runtime.api_key)?;
        if job.id != provider_job_id {
            return Err("剧情视频服务商任务身份不匹配。".into());
        }
        if job.is_failed() {
            return Ok(StoryVideoPollOutcome::Failed {
                message: format!(
                    "剧情视频生成失败：{}",
                    job.error_message
                        .as_deref()
                        .filter(|value| !value.trim().is_empty())
                        .unwrap_or("模型未提供失败原因")
                ),
            });
        }
        if job.should_poll() {
            return Ok(StoryVideoPollOutcome::Waiting {
                job_id: job.id,
                status: job.status,
                percent: job.progress,
            });
        }
        let (response, forwards_credential) = if let Some(url) = job.content_url.clone() {
            (
                self.provider_client
                    .get(url)
                    .header(reqwest::header::ACCEPT, "video/mp4")
                    .send()
                    .await,
                false,
            )
        } else {
            let url = video_content_endpoint(&runtime, &job.id)?;
            (
                self.provider_client
                    .get(url)
                    .header(reqwest::header::ACCEPT, "video/mp4")
                    .bearer_auth(&runtime.api_key)
                    .send()
                    .await,
                true,
            )
        };
        let response = response.map_err(|_| "无法下载生成的剧情视频。".to_owned())?;
        if !forwards_credential && response.url().scheme() != "https" {
            return Err("模型返回的剧情视频下载地址无效。".into());
        }
        let status = response.status();
        let mime_type = response
            .headers()
            .get(reqwest::header::CONTENT_TYPE)
            .and_then(|value| value.to_str().ok())
            .unwrap_or("video/mp4")
            .to_owned();
        let body = read_bounded_response(
            response,
            MAXIMUM_VIDEO_BYTES,
            "无法读取生成的剧情视频。",
            "模型返回的剧情视频文件过大。",
        )
        .await?;
        if !status.is_success() {
            return Err(format!(
                "下载剧情视频失败（HTTP {}）：{}",
                status.as_u16(),
                provider_error_detail(
                    &body,
                    if forwards_credential {
                        &runtime.api_key
                    } else {
                        ""
                    }
                )
            ));
        }
        authentication
            .require_session_generation(owner_user_id, authentication_generation)
            .await?;
        let result = make_video_result(&runtime, &job, &mime_type, body)?;
        Ok(StoryVideoPollOutcome::Completed {
            job_id: result.id,
            model_name: result.model_name,
            bytes: result.video_data,
        })
    }

    pub(super) async fn resolve_story_video_runtime(
        &self,
        authentication: &AuthenticationManager,
        owner_user_id: &str,
        authentication_generation: u64,
        model_config_id: &str,
    ) -> Result<video_provider::ResolvedVideoModel, String> {
        authentication
            .require_session_generation(owner_user_id, authentication_generation)
            .await?;
        let mut models = authentication
            .resolved_models_for_owner(owner_user_id, vec![model_config_id.to_owned()])
            .await
            .map_err(|error| error.message)?;
        if models.len() != 1 {
            return Err("剧情视频模型已不可用。".into());
        }
        let runtime = resolve_video_model(owner_user_id, model_config_id, models.remove(0))?;
        authentication.save_model_credential(
            owner_user_id,
            &runtime.model_config_id,
            &runtime.api_key,
        )?;
        authentication
            .require_session_generation(owner_user_id, authentication_generation)
            .await?;
        Ok(runtime)
    }
}
