mod client;
mod credentials;
pub(crate) mod device;
pub(crate) mod replication;

use std::sync::Arc;

use chatos_plugin_management_sdk::{PluginInstallSourceList, UpdateUserPluginPreferenceResponse};

pub(crate) use client::{
    runtime_api_base_url, GatewayAgentCapability, GatewayManagedModelConfig,
    GatewayManagedRuntimeConfig, GatewayModelConfig, GatewayModelConfigMutation,
    GatewayModelProvider, GatewayModelProviderMutation, GatewayModelSettings,
    GatewayModelSettingsMutation, GatewayNativeAgentRuntimeSettings,
};
use client::{ApiError, AuthenticationApiClient};
pub(crate) use credentials::model_credential_environment_variable;
use credentials::{CredentialStore, PlatformCredentialStore};
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use tauri::{AppHandle, State};
use tokio::sync::{Mutex, Semaphore};
use tokio::task::JoinSet;

use crate::{
    agent_management::AgentProfileStore, host_lifecycle::HostManager,
    local_terminal::LocalTerminalRegistry, media_studio::MediaStudioManager, pet::hide_pet_overlay,
    plugin_application::PluginApplicationManager, project_run::ProjectRunManager,
    remote_connection::RemoteConnectionManager, story_studio::StoryStudioManager,
    wechat_companion::WeChatCompanionManager,
};

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AuthUser {
    pub id: String,
    pub username: String,
    #[serde(alias = "display_name")]
    pub display_name: Option<String>,
    pub role: String,
}

#[derive(Clone, Debug, Serialize)]
pub struct AuthSession {
    pub user: AuthUser,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RegistrationCodeDelivery {
    pub expires_in_seconds: i64,
    pub resend_after_seconds: i64,
}

struct AuthenticationState {
    generation: u64,
    access_token: Option<String>,
    user_id: Option<String>,
}

pub struct AuthenticationManager {
    client: AuthenticationApiClient,
    credentials: Arc<dyn CredentialStore>,
    state: Mutex<AuthenticationState>,
}

impl AuthenticationManager {
    pub fn from_runtime() -> Result<Self, String> {
        Ok(Self {
            client: AuthenticationApiClient::from_runtime()?,
            credentials: Arc::new(PlatformCredentialStore),
            state: Mutex::new(AuthenticationState {
                generation: 0,
                access_token: None,
                user_id: None,
            }),
        })
    }

    async fn begin_authentication(&self) -> u64 {
        let mut state = self.state.lock().await;
        state.generation = state.generation.wrapping_add(1);
        state.generation
    }

    async fn restore_session(&self) -> Result<Option<AuthSession>, String> {
        let generation = self.begin_authentication().await;
        let Some(token) = self.credentials.load_access_token()? else {
            return Ok(None);
        };
        match self.client.restore(&token).await {
            Ok((session, refreshed_token)) => {
                self.commit_token(
                    generation,
                    refreshed_token.as_deref().unwrap_or(&token),
                    &session.user.id,
                )
                .await?;
                Ok(Some(session))
            }
            Err(error) if error.unauthorized => {
                self.clear_if_current(generation).await?;
                Ok(None)
            }
            Err(error) => Err(error.message),
        }
    }

    async fn login(&self, username: String, password: String) -> Result<AuthSession, String> {
        let username = username.trim().to_owned();
        if username.is_empty() || password.is_empty() {
            return Err("请输入账号和密码。".into());
        }
        let generation = self.begin_authentication().await;
        let (session, token) = self
            .client
            .login(&username, &password)
            .await
            .map_err(api_message)?;
        self.commit_token(generation, &token, &session.user.id)
            .await?;
        Ok(session)
    }

    async fn register(
        &self,
        email: String,
        password: String,
        invite_code: String,
        verification_code: String,
    ) -> Result<AuthSession, String> {
        let generation = self.begin_authentication().await;
        let (session, token) = self
            .client
            .register(
                email.trim(),
                &password,
                invite_code.trim(),
                verification_code.trim(),
            )
            .await
            .map_err(api_message)?;
        self.commit_token(generation, &token, &session.user.id)
            .await?;
        Ok(session)
    }

    async fn commit_token(
        &self,
        generation: u64,
        token: &str,
        user_id: &str,
    ) -> Result<(), String> {
        let mut state = self.state.lock().await;
        if state.generation != generation {
            return Err("认证操作已被更新的请求替代。".into());
        }
        self.credentials.save_access_token(token)?;
        state.access_token = Some(token.to_owned());
        state.user_id = Some(user_id.to_owned());
        Ok(())
    }

    async fn clear_if_current(&self, generation: u64) -> Result<(), String> {
        let mut state = self.state.lock().await;
        if state.generation != generation {
            return Ok(());
        }
        self.credentials.delete_access_token()?;
        state.access_token = None;
        state.user_id = None;
        Ok(())
    }

    async fn logout(&self) -> Result<(), String> {
        let mut state = self.state.lock().await;
        state.generation = state.generation.wrapping_add(1);
        self.credentials.delete_access_token()?;
        state.access_token = None;
        state.user_id = None;
        Ok(())
    }

    pub(crate) async fn access_token_for_owner(
        &self,
        owner_user_id: &str,
    ) -> Result<String, String> {
        let state = self.state.lock().await;
        if state.user_id.as_deref() != Some(owner_user_id) {
            return Err("登录账号与本地服务账号不一致。".into());
        }
        state
            .access_token
            .clone()
            .ok_or_else(|| "登录状态尚未准备好。".into())
    }

    pub(crate) async fn session_generation_for_owner(
        &self,
        owner_user_id: &str,
    ) -> Result<u64, String> {
        let state = self.state.lock().await;
        if state.user_id.as_deref() != Some(owner_user_id) || state.access_token.is_none() {
            return Err("登录账号与本地服务账号不一致。".into());
        }
        Ok(state.generation)
    }

    pub(crate) async fn require_session_generation(
        &self,
        owner_user_id: &str,
        generation: u64,
    ) -> Result<(), String> {
        let state = self.state.lock().await;
        if state.generation != generation
            || state.user_id.as_deref() != Some(owner_user_id)
            || state.access_token.is_none()
        {
            return Err("账号会话已变化，请重试。".into());
        }
        Ok(())
    }

    pub(crate) async fn memory_review_context(
        &self,
        owner: &str,
        generation: u64,
        agent: &str,
        project: Option<&str>,
        operation: &str,
    ) -> Result<memory_engine_sdk::MemoryReviewContext, String> {
        self.require_session_generation(owner, generation).await?;
        if device::enabled() {
            return Err("本机模式不连接云端记忆服务。暂不支持事实管理。".into());
        }
        let token = self.access_token_for_owner(owner).await?;
        let context = self
            .client
            .issue_memory_review_context(&token, owner, agent, project, operation)
            .await
            .map_err(api_message)?;
        self.require_session_generation(owner, generation).await?;
        Ok(context)
    }

    pub(crate) async fn read_memory_review(
        &self,
        owner: &str,
        generation: u64,
        request: &memory_engine_sdk::MemoryReviewRequest,
    ) -> Result<Vec<memory_engine_sdk::MemoryReviewFact>, String> {
        self.require_session_generation(owner, generation).await?;
        if device::enabled() {
            return Err("本机模式不连接云端记忆服务。暂不支持事实管理。".into());
        }
        let token = self.access_token_for_owner(owner).await?;
        let observations = self
            .client
            .post_memory_review(&token, request, false)
            .await
            .map_err(api_message)?;
        self.require_session_generation(owner, generation).await?;
        Ok(observations)
    }

    pub(crate) async fn change_memory_review(
        &self,
        owner: &str,
        generation: u64,
        request: &memory_engine_sdk::MemoryReviewWriteRequest,
    ) -> Result<(), String> {
        self.require_session_generation(owner, generation).await?;
        if device::enabled() {
            return Err("本机模式不连接云端记忆服务。暂不支持事实管理。".into());
        }
        let token = self.access_token_for_owner(owner).await?;
        let receipt: memory_engine_sdk::MemoryReviewReceipt = self
            .client
            .post_memory_review(&token, request, true)
            .await
            .map_err(api_message)?;
        self.require_session_generation(owner, generation).await?;
        if receipt.operation_id != request.operation_id
            || receipt.revision <= request.expected_revision
        {
            return Err("记忆操作回执不匹配。".into());
        }
        Ok(())
    }

    pub(crate) async fn authenticated_user_service<R: DeserializeOwned>(
        &self,
        owner_user_id: &str,
        endpoint: &str,
        method: &str,
    ) -> Result<R, String> {
        let token = self.access_token_for_owner(owner_user_id).await?;
        self.client
            .authenticated_user_service(endpoint, method, &token)
            .await
            .map_err(api_message)
    }

    pub(crate) async fn model_catalog_for_owner(
        &self,
        owner_user_id: &str,
    ) -> Result<Vec<GatewayModelConfig>, ApiError> {
        let token = self
            .access_token_for_owner(owner_user_id)
            .await
            .map_err(|message| ApiError {
                message,
                unauthorized: true,
            })?;
        if device::enabled() {
            return device::access(self.credentials.as_ref(), owner_user_id, |catalog| {
                catalog.models(None)
            });
        }
        self.client.model_configs(&token).await
    }

    pub(crate) async fn managed_model_catalog_for_owner(
        &self,
        owner_user_id: &str,
    ) -> Result<Vec<GatewayManagedModelConfig>, ApiError> {
        let token = self
            .access_token_for_owner(owner_user_id)
            .await
            .map_err(authentication_api_error)?;
        if device::enabled() {
            return device::access(self.credentials.as_ref(), owner_user_id, |catalog| {
                Ok(catalog.managed())
            });
        }
        self.client.managed_model_configs(&token).await
    }

    pub(crate) async fn model_settings_for_owner(
        &self,
        owner_user_id: &str,
    ) -> Result<GatewayModelSettings, ApiError> {
        let token = self
            .access_token_for_owner(owner_user_id)
            .await
            .map_err(authentication_api_error)?;
        if device::enabled() {
            return device::access(self.credentials.as_ref(), owner_user_id, |catalog| {
                Ok(catalog.settings())
            });
        }
        self.client.model_settings(&token).await
    }

    pub(crate) async fn model_providers_for_owner(
        &self,
        owner_user_id: &str,
    ) -> Result<Vec<GatewayModelProvider>, ApiError> {
        let token = self
            .access_token_for_owner(owner_user_id)
            .await
            .map_err(authentication_api_error)?;
        if device::enabled() {
            return device::access(self.credentials.as_ref(), owner_user_id, |catalog| {
                Ok(catalog.providers())
            });
        }
        self.client.model_providers(&token).await
    }

    pub(crate) async fn create_model_provider_for_owner(
        &self,
        owner_user_id: &str,
        input: &GatewayModelProviderMutation<'_>,
    ) -> Result<GatewayModelProvider, ApiError> {
        let token = self
            .access_token_for_owner(owner_user_id)
            .await
            .map_err(authentication_api_error)?;
        if device::enabled() != device::next() {
            return Err(device::error("模型存储模式已改变，请重启后再配置。".into()));
        }
        if device::enabled() {
            return device::discover(self, owner_user_id, None, input).await;
        }
        self.client.create_model_provider(&token, input).await
    }

    pub(crate) async fn update_model_provider_for_owner(
        &self,
        owner_user_id: &str,
        provider_id: &str,
        input: &GatewayModelProviderMutation<'_>,
    ) -> Result<GatewayModelProvider, ApiError> {
        let token = self
            .access_token_for_owner(owner_user_id)
            .await
            .map_err(authentication_api_error)?;
        if device::enabled() != device::next() {
            return Err(device::error("模型存储模式已改变，请重启后再配置。".into()));
        }
        if device::enabled() {
            return device::discover(self, owner_user_id, Some(provider_id), input).await;
        }
        self.client
            .update_model_provider(&token, provider_id, input)
            .await
    }

    pub(crate) async fn refresh_model_provider_for_owner(
        &self,
        owner_user_id: &str,
        provider_id: &str,
    ) -> Result<GatewayModelProvider, ApiError> {
        let token = self
            .access_token_for_owner(owner_user_id)
            .await
            .map_err(authentication_api_error)?;
        if device::enabled() {
            let item = device::access(self.credentials.as_ref(), owner_user_id, |catalog| {
                catalog.provider(provider_id)
            })?;
            return device::discover(
                self,
                owner_user_id,
                Some(provider_id),
                &GatewayModelProviderMutation {
                    name: &item.name,
                    provider: &item.provider,
                    prompt_vendor: item.prompt_vendor.as_deref().unwrap_or("gpt"),
                    api_key: None,
                    clear_api_key: false,
                    base_url: item.base_url.as_deref().unwrap_or_default(),
                    enabled: item.enabled.unwrap_or(true),
                    supports_images: item.supports_images.unwrap_or(false),
                    supports_reasoning: item.supports_reasoning.unwrap_or(false),
                    supports_responses: item.supports_responses.unwrap_or(false),
                },
            )
            .await;
        }
        self.client
            .refresh_model_provider(&token, provider_id)
            .await
    }

    pub(crate) async fn delete_model_provider_for_owner(
        &self,
        owner_user_id: &str,
        provider_id: &str,
    ) -> Result<(), ApiError> {
        let token = self
            .access_token_for_owner(owner_user_id)
            .await
            .map_err(authentication_api_error)?;
        if device::enabled() {
            return device::access(self.credentials.as_ref(), owner_user_id, |catalog| {
                catalog.delete(provider_id)
            });
        }
        self.client.delete_model_provider(&token, provider_id).await
    }

    pub(crate) async fn update_model_config_for_owner(
        &self,
        owner_user_id: &str,
        model_id: &str,
        input: &GatewayModelConfigMutation<'_>,
    ) -> Result<GatewayManagedModelConfig, ApiError> {
        let token = self
            .access_token_for_owner(owner_user_id)
            .await
            .map_err(authentication_api_error)?;
        if device::enabled() {
            return device::access(self.credentials.as_ref(), owner_user_id, |catalog| {
                catalog.update(model_id, input)
            });
        }
        self.client
            .update_model_config(&token, model_id, input)
            .await
    }

    pub(crate) async fn update_model_settings_for_owner(
        &self,
        owner_user_id: &str,
        input: &GatewayModelSettingsMutation<'_>,
    ) -> Result<GatewayModelSettings, ApiError> {
        let token = self
            .access_token_for_owner(owner_user_id)
            .await
            .map_err(authentication_api_error)?;
        if device::enabled() {
            return device::access(self.credentials.as_ref(), owner_user_id, |catalog| {
                catalog.configure(input)
            });
        }
        self.client.update_model_settings(&token, input).await
    }

    pub(crate) async fn resolved_models_for_owner(
        &self,
        owner_user_id: &str,
        model_config_refs: Vec<String>,
    ) -> Result<Vec<GatewayModelConfig>, ApiError> {
        let token = self
            .access_token_for_owner(owner_user_id)
            .await
            .map_err(|message| ApiError {
                message,
                unauthorized: true,
            })?;
        if device::enabled() {
            return device::access(self.credentials.as_ref(), owner_user_id, |catalog| {
                catalog.models(Some(&model_config_refs))
            });
        }
        let concurrency = Arc::new(Semaphore::new(4));
        let mut tasks = JoinSet::new();
        for (index, model_config_ref) in model_config_refs.into_iter().enumerate() {
            let client = self.client.clone();
            let token = token.clone();
            let concurrency = Arc::clone(&concurrency);
            tasks.spawn(async move {
                let _permit = concurrency.acquire_owned().await.map_err(|_| ApiError {
                    message: "模型配置刷新已取消。".into(),
                    unauthorized: false,
                })?;
                client
                    .model_config(&token, &model_config_ref)
                    .await
                    .map(|model| (index, model))
            });
        }
        let mut resolved = Vec::new();
        while let Some(result) = tasks.join_next().await {
            match result {
                Ok(Ok(model)) => resolved.push(model),
                Ok(Err(error)) => {
                    tasks.abort_all();
                    return Err(error);
                }
                Err(_) => {
                    tasks.abort_all();
                    return Err(ApiError {
                        message: "模型配置刷新已取消。".into(),
                        unauthorized: false,
                    });
                }
            }
        }
        resolved.sort_by_key(|(index, _)| *index);
        Ok(resolved.into_iter().map(|(_, model)| model).collect())
    }

    pub(crate) async fn local_agent_capability_for_owner(
        &self,
        owner_user_id: &str,
    ) -> Result<GatewayAgentCapability, ApiError> {
        let token = self
            .access_token_for_owner(owner_user_id)
            .await
            .map_err(|message| ApiError {
                message,
                unauthorized: true,
            })?;
        self.client.local_agent_capability(&token).await
    }

    pub(crate) async fn managed_runtime_config_for_owner(
        &self,
        owner_user_id: &str,
    ) -> Result<GatewayManagedRuntimeConfig, ApiError> {
        let token = self
            .access_token_for_owner(owner_user_id)
            .await
            .map_err(|message| ApiError {
                message,
                unauthorized: true,
            })?;
        self.client.managed_runtime_config(&token).await
    }

    pub(crate) async fn plugin_install_sources_for_owner(
        &self,
        owner_user_id: &str,
    ) -> Result<PluginInstallSourceList, ApiError> {
        let token = self
            .access_token_for_owner(owner_user_id)
            .await
            .map_err(authentication_api_error)?;
        self.client.plugin_install_sources(&token).await
    }

    pub(crate) async fn download_plugin_artifact_for_owner(
        &self,
        owner_user_id: &str,
        plugin_id: &str,
        release_id: &str,
    ) -> Result<reqwest::Response, ApiError> {
        let token = self
            .access_token_for_owner(owner_user_id)
            .await
            .map_err(authentication_api_error)?;
        self.client
            .download_plugin_artifact(&token, plugin_id, release_id)
            .await
    }

    pub(crate) async fn update_plugin_preference_for_owner(
        &self,
        owner_user_id: &str,
        plugin_id: &str,
        device_id: &str,
        enabled: bool,
    ) -> Result<UpdateUserPluginPreferenceResponse, ApiError> {
        let token = self
            .access_token_for_owner(owner_user_id)
            .await
            .map_err(authentication_api_error)?;
        self.client
            .update_plugin_preference(&token, plugin_id, device_id, enabled)
            .await
    }

    pub(crate) fn load_model_credential(
        &self,
        owner_user_id: &str,
        model_config_ref: &str,
    ) -> Result<Option<String>, String> {
        self.credentials
            .load_model_credential(owner_user_id, model_config_ref)
    }

    pub(crate) fn save_model_credential(
        &self,
        owner_user_id: &str,
        model_config_ref: &str,
        credential: &str,
    ) -> Result<(), String> {
        self.credentials
            .save_model_credential(owner_user_id, model_config_ref, credential)
    }
}

fn api_message(error: ApiError) -> String {
    error.message
}

fn authentication_api_error(message: String) -> ApiError {
    ApiError {
        message,
        unauthorized: true,
    }
}

#[tauri::command]
pub async fn restore_authentication_session(
    app: AppHandle,
    manager: State<'_, AuthenticationManager>,
    project_runs: State<'_, ProjectRunManager>,
    remote_connections: State<'_, RemoteConnectionManager>,
    local_terminals: State<'_, LocalTerminalRegistry>,
    plugin_applications: State<'_, PluginApplicationManager>,
    media_studio: State<'_, MediaStudioManager>,
    story_studio: State<'_, StoryStudioManager>,
    agent_profiles: State<'_, AgentProfileStore>,
    wechat_companion: State<'_, WeChatCompanionManager>,
) -> Result<Option<AuthSession>, String> {
    wechat_companion.reset();
    agent_profiles.reset();
    story_studio.reset();
    media_studio.reset();
    plugin_applications.reset().await;
    local_terminals.reset().await;
    remote_connections.reset().await;
    let session = manager.restore_session().await?;
    if let Some(session) = &session {
        project_runs.retain_owner(&session.user.id).await;
    } else {
        project_runs.reset().await;
        hide_pet_overlay(&app);
    }
    Ok(session)
}

#[tauri::command]
pub async fn login(
    app: AppHandle,
    username: String,
    password: String,
    manager: State<'_, AuthenticationManager>,
    project_runs: State<'_, ProjectRunManager>,
    remote_connections: State<'_, RemoteConnectionManager>,
    local_terminals: State<'_, LocalTerminalRegistry>,
    plugin_applications: State<'_, PluginApplicationManager>,
    media_studio: State<'_, MediaStudioManager>,
    story_studio: State<'_, StoryStudioManager>,
    agent_profiles: State<'_, AgentProfileStore>,
) -> Result<AuthSession, String> {
    hide_pet_overlay(&app);
    agent_profiles.reset();
    story_studio.reset();
    media_studio.reset();
    plugin_applications.reset().await;
    local_terminals.reset().await;
    remote_connections.reset().await;
    let session = manager.login(username, password).await?;
    project_runs.retain_owner(&session.user.id).await;
    Ok(session)
}

#[tauri::command]
pub async fn send_registration_code(
    email: String,
    invite_code: String,
    manager: State<'_, AuthenticationManager>,
) -> Result<RegistrationCodeDelivery, String> {
    manager
        .client
        .send_registration_code(email.trim(), invite_code.trim())
        .await
        .map_err(api_message)
}

#[tauri::command]
pub async fn register(
    email: String,
    password: String,
    invite_code: String,
    verification_code: String,
    manager: State<'_, AuthenticationManager>,
    project_runs: State<'_, ProjectRunManager>,
    remote_connections: State<'_, RemoteConnectionManager>,
    local_terminals: State<'_, LocalTerminalRegistry>,
    plugin_applications: State<'_, PluginApplicationManager>,
    media_studio: State<'_, MediaStudioManager>,
    story_studio: State<'_, StoryStudioManager>,
    agent_profiles: State<'_, AgentProfileStore>,
) -> Result<AuthSession, String> {
    agent_profiles.reset();
    story_studio.reset();
    media_studio.reset();
    plugin_applications.reset().await;
    local_terminals.reset().await;
    remote_connections.reset().await;
    let session = manager
        .register(email, password, invite_code, verification_code)
        .await?;
    project_runs.retain_owner(&session.user.id).await;
    Ok(session)
}

#[tauri::command]
pub async fn logout(
    app: AppHandle,
    manager: State<'_, AuthenticationManager>,
    host_manager: State<'_, HostManager>,
    project_runs: State<'_, ProjectRunManager>,
    remote_connections: State<'_, RemoteConnectionManager>,
    local_terminals: State<'_, LocalTerminalRegistry>,
    plugin_applications: State<'_, PluginApplicationManager>,
    media_studio: State<'_, MediaStudioManager>,
    story_studio: State<'_, StoryStudioManager>,
    agent_profiles: State<'_, AgentProfileStore>,
    wechat_companion: State<'_, WeChatCompanionManager>,
) -> Result<(), String> {
    hide_pet_overlay(&app);
    wechat_companion.reset();
    agent_profiles.reset();
    story_studio.reset();
    media_studio.reset();
    plugin_applications.reset().await;
    local_terminals.reset().await;
    remote_connections.reset().await;
    project_runs.reset().await;
    let result = manager.logout().await;
    host_manager.reset_approval_sessions();
    result
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn session_generation_rejects_stale_work_after_same_owner_reauthenticates() {
        let manager = AuthenticationManager::from_runtime().unwrap();
        {
            let mut state = manager.state.lock().await;
            state.generation = 41;
            state.access_token = Some("first-token".into());
            state.user_id = Some("alice".into());
        }
        let stale_generation = manager.session_generation_for_owner("alice").await.unwrap();

        {
            let mut state = manager.state.lock().await;
            state.generation = 42;
            state.access_token = Some("second-token".into());
            state.user_id = Some("alice".into());
        }

        assert!(manager
            .require_session_generation("alice", stale_generation)
            .await
            .is_err());
        assert!(manager
            .require_session_generation("alice", 42)
            .await
            .is_ok());
        assert!(manager.session_generation_for_owner("bob").await.is_err());
    }
}
