use super::*;

impl MediaStudioManager {
    /// Reads one already-persisted generated image through Media Studio's owner-scoped history
    /// boundary. Story Studio deliberately receives bytes rather than a path or provider asset so
    /// the history layout and provider identities never become part of its IPC contract.
    pub(crate) fn read_story_history_image(
        &self,
        owner_user_id: &str,
        record_id: &str,
        content_token: &str,
    ) -> Result<Vec<u8>, String> {
        validate_owner(owner_user_id)?;
        self.history
            .read_history_asset(
                &history::owner_hash(owner_user_id),
                record_id,
                content_token,
            )
            .map(|(_, bytes)| bytes)
            .map_err(|_| "所选生成图片不存在或不属于当前账号。".to_owned())
    }

    /// Resolves one presentation-scoped image without exposing its temporary file or bytes to
    /// React. Agent Management normalizes the returned bytes before storing an avatar.
    pub(crate) fn read_agent_avatar_reference(
        &self,
        owner_user_id: &str,
        authentication_generation: u64,
        presentation_id: &str,
        reference_id: &str,
    ) -> Result<Vec<u8>, String> {
        let mut values = self.references.resolve(
            owner_user_id,
            authentication_generation,
            presentation_id,
            &[reference_id.to_owned()],
        )?;
        values
            .pop()
            .map(|value| value.bytes)
            .ok_or_else(|| "所选头像已经失效，请重新选择。".to_owned())
    }

    pub(crate) fn discard_agent_avatar_presentation(
        &self,
        owner_user_id: &str,
        authentication_generation: u64,
        presentation_id: &str,
    ) -> Result<(), String> {
        self.references.close_presentation(
            owner_user_id,
            authentication_generation,
            presentation_id,
        )
    }

    /// Narrow provider port used by Story Studio. Model credentials, wire payloads, provider
    /// URLs and encoded media remain inside the native Media Studio adapter.
    pub(crate) async fn generate_story_image(
        &self,
        authentication: &AuthenticationManager,
        owner_user_id: &str,
        authentication_generation: u64,
        model_config_id: &str,
        prompt: String,
        client_request_id: &str,
        references: Vec<StoryImageReference>,
    ) -> Result<StoryGeneratedImage, String> {
        authentication
            .require_session_generation(owner_user_id, authentication_generation)
            .await?;
        let mut models = authentication
            .resolved_models_for_owner(owner_user_id, vec![model_config_id.to_owned()])
            .await
            .map_err(|error| error.message)?;
        if models.len() != 1 {
            return Err("剧情图片模型已不可用。".into());
        }
        let runtime = resolve_image_model(owner_user_id, model_config_id, models.remove(0))?;
        authentication.save_model_credential(
            owner_user_id,
            &runtime.model_config_id,
            &runtime.api_key,
        )?;
        authentication
            .require_session_generation(owner_user_id, authentication_generation)
            .await?;
        let request = ImageGenerationRequest {
            model_config_id: model_config_id.to_owned(),
            prompt,
            size: None,
            count: 1,
            reference_images: references
                .into_iter()
                .map(|reference| provider::ImageGenerationInput {
                    name: reference.name,
                    mime_type: reference.mime_type,
                    bytes: reference.bytes,
                })
                .collect(),
            client_request_id: client_request_id.to_owned(),
        };
        let wire = make_provider_request(&runtime, &request)?;
        let response = self
            .provider_client
            .post(wire.url)
            .header(reqwest::header::ACCEPT, "application/json")
            .header(reqwest::header::CONTENT_TYPE, wire.content_type)
            .bearer_auth(&runtime.api_key)
            .body(wire.body)
            .send()
            .await
            .map_err(|_| "无法连接剧情图片模型服务。".to_owned())?;
        let status = response.status();
        let body = read_provider_response(response).await?;
        if !status.is_success() {
            return Err(format!(
                "剧情图片生成失败（HTTP {}）：{}",
                status.as_u16(),
                provider_error_detail(&body, &runtime.api_key)
            ));
        }
        let result = parse_provider_response(&request, &runtime, &body)?;
        authentication
            .require_session_generation(owner_user_id, authentication_generation)
            .await?;
        if result.client_request_id != client_request_id {
            return Err("剧情图片结果与当前生成请求不匹配。".into());
        }
        let asset = result
            .images
            .first()
            .ok_or_else(|| "剧情图片模型没有返回图片。".to_owned())?;
        let bytes = self.history.asset_bytes(asset).await?;
        authentication
            .require_session_generation(owner_user_id, authentication_generation)
            .await?;
        Ok(StoryGeneratedImage {
            bytes,
            provider_result_id: result.id,
            provider_asset_id: asset.id.clone(),
        })
    }
}
