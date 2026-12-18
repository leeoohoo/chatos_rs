use reqwest::{Client, StatusCode, Url};
use serde::{de::DeserializeOwned, Deserialize, Serialize};
use std::time::Duration;

use super::{AuthSession, AuthUser, RegistrationCodeDelivery};
use chatos_plugin_management_sdk::{PluginInstallSourceList, UpdateUserPluginPreferenceResponse};

const MAXIMUM_RESPONSE_BYTES: usize = 8 * 1024 * 1024;
const MAXIMUM_PLUGIN_ARTIFACT_BYTES: u64 = 512 * 1024 * 1024;

#[derive(Clone)]
pub struct AuthenticationApiClient {
    client: Client,
    user_service_url: Url,
    #[cfg_attr(not(test), allow(dead_code))]
    gateway_url: Url,
    connector_url: Url,
}

#[derive(Debug)]
pub struct ApiError {
    pub message: String,
    pub unauthorized: bool,
}

struct ApiReply<T> {
    value: T,
    refreshed_token: Option<String>,
}

#[derive(Serialize)]
struct LoginRequest<'a> {
    username: &'a str,
    password: &'a str,
}

#[derive(Serialize)]
struct SendRegistrationCodeRequest<'a> {
    email: &'a str,
    invite_code: &'a str,
}

#[derive(Serialize)]
struct RegisterRequest<'a> {
    email: &'a str,
    password: &'a str,
    invite_code: &'a str,
    verification_code: &'a str,
}

#[derive(Deserialize)]
struct LoginResponse {
    #[serde(alias = "access_token")]
    token: String,
    user: AuthUser,
}

#[derive(Deserialize)]
struct MeResponse {
    user: AuthUser,
}

#[derive(Deserialize)]
struct RegistrationCodeResponse {
    expires_in_seconds: i64,
    resend_after_seconds: i64,
}

mod gateway_models;
pub(crate) use gateway_models::*;

#[derive(Debug, Serialize)]
struct EmptyControlPlaneRequest {}

#[derive(Debug, Serialize)]
struct GatewayPluginPreferenceMutation<'a> {
    device_id: &'a str,
    enabled: bool,
}

#[derive(Default, Deserialize)]
struct ErrorPayload {
    message: Option<String>,
    error: Option<serde_json::Value>,
    detail: Option<String>,
}

impl AuthenticationApiClient {
    pub fn from_runtime() -> Result<Self, String> {
        Self::new_with_connector(&runtime_api_base_url(), &runtime_connector_base_url())
    }

    #[cfg_attr(not(test), allow(dead_code))]
    fn new(base_url: &str) -> Result<Self, String> {
        Self::new_with_connector(base_url, base_url)
    }

    fn new_with_connector(base_url: &str, connector_base_url: &str) -> Result<Self, String> {
        let mut url = Url::parse(base_url).map_err(|_| "ChatOS API 地址无效。".to_owned())?;
        if !matches!(url.scheme(), "http" | "https")
            || url.host_str().is_none()
            || !url.username().is_empty()
            || url.password().is_some()
            || url.query().is_some()
            || url.fragment().is_some()
        {
            return Err("ChatOS API 地址无效。".into());
        }
        let prefix = url.path().trim_matches('/').to_owned();
        let mut gateway_url = url.clone();
        let gateway_path = if prefix.is_empty() {
            "/".to_owned()
        } else {
            // A trailing slash makes all control-plane paths relative to the deployment prefix.
            format!("/{prefix}/")
        };
        gateway_url.set_path(&gateway_path);
        gateway_url.set_query(None);
        gateway_url.set_fragment(None);
        let mut connector_url = Url::parse(connector_base_url)
            .map_err(|_| "ChatOS Connector API 地址无效。".to_owned())?;
        if !matches!(connector_url.scheme(), "http" | "https")
            || connector_url.host_str().is_none()
            || !connector_url.username().is_empty()
            || connector_url.password().is_some()
            || connector_url.query().is_some()
            || connector_url.fragment().is_some()
        {
            return Err("ChatOS Connector API 地址无效。".into());
        }
        let connector_prefix = connector_url.path().trim_matches('/').to_owned();
        let connector_path = if connector_prefix.is_empty() {
            "/".to_owned()
        } else {
            format!("/{connector_prefix}/")
        };
        connector_url.set_path(&connector_path);
        connector_url.set_query(None);
        connector_url.set_fragment(None);
        let path = if prefix.is_empty() {
            "/api/user/".to_owned()
        } else {
            format!("/{prefix}/api/user/")
        };
        url.set_path(&path);
        url.set_query(None);
        url.set_fragment(None);
        Ok(Self {
            client: Client::builder()
                .connect_timeout(Duration::from_secs(10))
                .timeout(Duration::from_secs(30))
                .build()
                .map_err(|_| "无法初始化 ChatOS 网络客户端。".to_owned())?,
            user_service_url: url,
            gateway_url,
            connector_url,
        })
    }

    pub async fn restore(&self, token: &str) -> Result<(AuthSession, Option<String>), ApiError> {
        let reply: ApiReply<MeResponse> = self
            .request("auth/me", "GET", None::<&()>, Some(token))
            .await?;
        Ok((
            AuthSession {
                user: reply.value.user,
            },
            reply.refreshed_token,
        ))
    }

    pub async fn login(
        &self,
        username: &str,
        password: &str,
    ) -> Result<(AuthSession, String), ApiError> {
        let reply: ApiReply<LoginResponse> = self
            .request(
                "auth/login",
                "POST",
                Some(&LoginRequest { username, password }),
                None,
            )
            .await?;
        Ok((
            AuthSession {
                user: reply.value.user,
            },
            reply.value.token,
        ))
    }

    pub async fn send_registration_code(
        &self,
        email: &str,
        invite_code: &str,
    ) -> Result<RegistrationCodeDelivery, ApiError> {
        let reply: ApiReply<RegistrationCodeResponse> = self
            .request(
                "auth/register/send-code",
                "POST",
                Some(&SendRegistrationCodeRequest { email, invite_code }),
                None,
            )
            .await?;
        Ok(RegistrationCodeDelivery {
            expires_in_seconds: reply.value.expires_in_seconds,
            resend_after_seconds: reply.value.resend_after_seconds,
        })
    }

    pub async fn register(
        &self,
        email: &str,
        password: &str,
        invite_code: &str,
        verification_code: &str,
    ) -> Result<(AuthSession, String), ApiError> {
        let reply: ApiReply<LoginResponse> = self
            .request(
                "auth/register",
                "POST",
                Some(&RegisterRequest {
                    email,
                    password,
                    invite_code,
                    verification_code,
                }),
                None,
            )
            .await?;
        Ok((
            AuthSession {
                user: reply.value.user,
            },
            reply.value.token,
        ))
    }

    pub(crate) async fn model_configs(
        &self,
        access_token: &str,
    ) -> Result<Vec<GatewayModelConfig>, ApiError> {
        self.control_plane_request("api/model-configs", None, access_token)
            .await
    }

    pub(crate) async fn managed_model_configs(
        &self,
        access_token: &str,
    ) -> Result<Vec<GatewayManagedModelConfig>, ApiError> {
        self.control_plane_request("api/model-configs", None, access_token)
            .await
    }

    pub(crate) async fn model_config(
        &self,
        access_token: &str,
        model_config_ref: &str,
    ) -> Result<GatewayModelConfig, ApiError> {
        self.control_plane_request(
            "api/model-configs",
            Some((model_config_ref, "include_secret=true")),
            access_token,
        )
        .await
    }

    pub(crate) async fn model_settings(
        &self,
        access_token: &str,
    ) -> Result<GatewayModelSettings, ApiError> {
        self.control_plane_request("api/model-configs/settings", None, access_token)
            .await
    }

    pub(crate) async fn model_providers(
        &self,
        access_token: &str,
    ) -> Result<Vec<GatewayModelProvider>, ApiError> {
        self.control_plane_request("api/model-providers", None, access_token)
            .await
    }

    pub(crate) async fn create_model_provider(
        &self,
        access_token: &str,
        input: &GatewayModelProviderMutation<'_>,
    ) -> Result<GatewayModelProvider, ApiError> {
        self.control_plane_mutation("api/model-providers", None, "POST", input, access_token)
            .await
    }

    pub(crate) async fn update_model_provider(
        &self,
        access_token: &str,
        provider_id: &str,
        input: &GatewayModelProviderMutation<'_>,
    ) -> Result<GatewayModelProvider, ApiError> {
        self.control_plane_mutation(
            "api/model-providers",
            Some((provider_id, "")),
            "PATCH",
            input,
            access_token,
        )
        .await
    }

    pub(crate) async fn refresh_model_provider(
        &self,
        access_token: &str,
        provider_id: &str,
    ) -> Result<GatewayModelProvider, ApiError> {
        self.control_plane_mutation(
            "api/model-providers",
            Some((provider_id, "refresh")),
            "POST",
            &EmptyControlPlaneRequest {},
            access_token,
        )
        .await
    }

    pub(crate) async fn delete_model_provider(
        &self,
        access_token: &str,
        provider_id: &str,
    ) -> Result<(), ApiError> {
        let _: serde_json::Value = self
            .control_plane_mutation(
                "api/model-providers",
                Some((provider_id, "")),
                "DELETE",
                &EmptyControlPlaneRequest {},
                access_token,
            )
            .await?;
        Ok(())
    }

    pub(crate) async fn update_model_config(
        &self,
        access_token: &str,
        model_id: &str,
        input: &GatewayModelConfigMutation<'_>,
    ) -> Result<GatewayManagedModelConfig, ApiError> {
        self.control_plane_mutation(
            "api/model-configs",
            Some((model_id, "")),
            "PATCH",
            input,
            access_token,
        )
        .await
    }

    pub(crate) async fn update_model_settings(
        &self,
        access_token: &str,
        input: &GatewayModelSettingsMutation<'_>,
    ) -> Result<GatewayModelSettings, ApiError> {
        self.control_plane_mutation(
            "api/model-configs/settings",
            None,
            "PUT",
            input,
            access_token,
        )
        .await
    }

    pub(crate) async fn local_agent_capability(
        &self,
        access_token: &str,
    ) -> Result<GatewayAgentCapability, ApiError> {
        self.control_plane_request(
            "api/plugin-management/agent-capabilities",
            Some(("local_agent_execution_agent", "")),
            access_token,
        )
        .await
    }

    pub(crate) async fn managed_runtime_config(
        &self,
        access_token: &str,
    ) -> Result<GatewayManagedRuntimeConfig, ApiError> {
        self.control_plane_request("api/local-connectors/config/runtime", None, access_token)
            .await
    }

    #[allow(dead_code)]
    pub(crate) async fn plugin_install_sources(
        &self,
        access_token: &str,
    ) -> Result<PluginInstallSourceList, ApiError> {
        self.control_plane_request(
            "api/plugin-management/plugins/install-sources",
            None,
            access_token,
        )
        .await
    }

    pub(crate) async fn download_plugin_artifact(
        &self,
        access_token: &str,
        plugin_id: &str,
        release_id: &str,
    ) -> Result<reqwest::Response, ApiError> {
        let mut url = self.connector_url.clone();
        {
            let mut segments = url.path_segments_mut().map_err(|_| ApiError {
                message: "ChatOS API 地址无效。".into(),
                unauthorized: false,
            })?;
            segments.pop_if_empty();
            for segment in [
                "api",
                "plugin-management",
                "plugins",
                plugin_id,
                "releases",
                release_id,
                "artifact",
            ] {
                segments.push(segment);
            }
        }
        let response = self
            .client
            .get(url)
            .bearer_auth(access_token)
            .header("Accept", "application/gzip, application/octet-stream")
            .header("X-Chatos-Client-Surface", "local-connector-desktop")
            .timeout(Duration::from_secs(5 * 60))
            .send()
            .await
            .map_err(|_| ApiError {
                message: "Plugin 安装包下载失败，请检查网络后重试。".into(),
                unauthorized: false,
            })?;
        let status = response.status();
        if !status.is_success() {
            let bytes = response.bytes().await.unwrap_or_default();
            return Err(ApiError {
                message: error_message(status, &bytes[..bytes.len().min(MAXIMUM_RESPONSE_BYTES)]),
                unauthorized: status == StatusCode::UNAUTHORIZED,
            });
        }
        if response
            .content_length()
            .is_some_and(|length| length == 0 || length > MAXIMUM_PLUGIN_ARTIFACT_BYTES)
        {
            return Err(ApiError {
                message: "Plugin 安装包大小超过限制。".into(),
                unauthorized: false,
            });
        }
        Ok(response)
    }

    pub(crate) async fn update_plugin_preference(
        &self,
        access_token: &str,
        plugin_id: &str,
        device_id: &str,
        enabled: bool,
    ) -> Result<UpdateUserPluginPreferenceResponse, ApiError> {
        self.control_plane_mutation(
            "api/plugin-management/plugins",
            Some((plugin_id, "preference")),
            "PUT",
            &GatewayPluginPreferenceMutation { device_id, enabled },
            access_token,
        )
        .await
    }

    pub(crate) async fn issue_memory_review_context(
        &self,
        access_token: &str,
        owner: &str,
        agent: &str,
        project: Option<&str>,
        operation: &str,
    ) -> Result<memory_engine_sdk::MemoryReviewContext, ApiError> {
        #[derive(Deserialize)]
        struct Assertion {
            runtime_context_assertion: String,
            source_id: String,
            canonical_agent_subject_id: String,
            thread_id: String,
            project_partition_key: String,
        }
        let source = "chatos";
        let subject = format!("agent:{agent}");
        let thread = format!("client-agent:{subject}");
        let expected_partition = project.map(|id| format!("project:{id}"));
        let assertion: Assertion = self.control_plane_mutation(
            "api/local-connectors/runtime-context-assertions", None, "POST",
            &serde_json::json!({
                "runtime_kind":"local_agent","project_id":project,"runtime_id":thread,
                "operation":operation,"source_id":source,"canonical_agent_subject_id":subject,"thread_id":thread,
            }),
            access_token,
        ).await?;
        if assertion.source_id != source
            || assertion.canonical_agent_subject_id != subject
            || assertion.thread_id != thread
            || assertion.runtime_context_assertion.is_empty()
            || assertion.project_partition_key
                != expected_partition.as_deref().unwrap_or("__none__")
        {
            return Err(ApiError {
                message: "记忆授权范围不匹配。".into(),
                unauthorized: false,
            });
        }
        Ok(memory_engine_sdk::MemoryReviewContext {
            tenant_id: owner.to_owned(),
            source_id: source.to_owned(),
            thread_id: thread,
            context_project_subject_id: expected_partition,
            runtime_context_assertion: assertion.runtime_context_assertion,
        })
    }

    pub(super) async fn history_page(
        &self,
        token: &str,
        owner: &str,
        cursor: serde_json::Value,
    ) -> Result<serde_json::Value, String> {
        let fail = "无法读取旧历史。请确认旧版服务仍可用，然后重试。";
        let url = self
            .gateway_url
            .join("api/memory/device-history")
            .map_err(|_| fail)?;
        let body = serde_json::json!({"owner":owner,"cursor":cursor});
        let reply = self
            .send(url, "POST", Some(&body), Some(token))
            .await
            .map_err(|_| fail)?;
        Ok(reply.value)
    }

    pub(super) async fn exchange_device_packet(
        &self,
        token: &str,
        packet: &str,
    ) -> Result<serde_json::Value, String> {
        let fail = "无法连接加密同步服务，请检查设备授权和恢复码。";
        let url = self
            .gateway_url
            .join("api/memory/device-sync")
            .map_err(|_| fail)?;
        let signed: memory_engine_sdk::replication::Signed =
            serde_json::from_str(packet).map_err(|_| fail)?;
        let reply = self
            .send(url, "POST", Some(&signed), Some(token))
            .await
            .map_err(|_| fail)?;
        Ok(reply.value)
    }

    pub(crate) async fn post_memory_review<B: Serialize, R: DeserializeOwned>(
        &self,
        access_token: &str,
        body: &B,
        write: bool,
    ) -> Result<R, ApiError> {
        let endpoint = if write {
            "api/memory/context/review/actions"
        } else {
            "api/memory/context/review"
        };
        let url = self.gateway_url.join(endpoint).map_err(|_| ApiError {
            message: "ChatOS 记忆服务地址无效。".into(),
            unauthorized: false,
        })?;
        self.send(url, "POST", Some(body), Some(access_token))
            .await
            .map(|reply| reply.value)
    }

    pub(crate) async fn authenticated_user_service<R: DeserializeOwned>(
        &self,
        endpoint: &str,
        method: &str,
        access_token: &str,
    ) -> Result<R, ApiError> {
        self.request::<(), R>(endpoint, method, None, Some(access_token))
            .await
            .map(|reply| reply.value)
    }

    async fn control_plane_request<R: DeserializeOwned>(
        &self,
        base_path: &str,
        tail_and_query: Option<(&str, &str)>,
        access_token: &str,
    ) -> Result<R, ApiError> {
        let url = self.control_plane_url(base_path, tail_and_query)?;
        let reply = self
            .send::<(), R>(url, "GET", None, Some(access_token))
            .await?;
        Ok(reply.value)
    }

    async fn control_plane_mutation<B: Serialize + ?Sized, R: DeserializeOwned>(
        &self,
        base_path: &str,
        tail: Option<(&str, &str)>,
        method: &str,
        body: &B,
        access_token: &str,
    ) -> Result<R, ApiError> {
        let url = self.control_plane_url(base_path, tail)?;
        let reply = self
            .send(url, method, Some(body), Some(access_token))
            .await?;
        Ok(reply.value)
    }

    fn control_plane_url(
        &self,
        base_path: &str,
        tail_and_query: Option<(&str, &str)>,
    ) -> Result<Url, ApiError> {
        let mut url = self.connector_url.clone();
        {
            let mut segments = url.path_segments_mut().map_err(|_| ApiError {
                message: "ChatOS API 地址无效。".into(),
                unauthorized: false,
            })?;
            segments.pop_if_empty();
            for segment in base_path.split('/') {
                segments.push(segment);
            }
            if let Some((tail, suffix)) = tail_and_query {
                segments.push(tail);
                if !suffix.is_empty() && !suffix.contains('=') {
                    segments.push(suffix);
                }
            }
        }
        if let Some((_, query)) = tail_and_query {
            if query.contains('=') {
                url.set_query(Some(query));
            }
        }
        Ok(url)
    }

    async fn request<B: Serialize + ?Sized, R: DeserializeOwned>(
        &self,
        endpoint: &str,
        method: &str,
        body: Option<&B>,
        access_token: Option<&str>,
    ) -> Result<ApiReply<R>, ApiError> {
        let url = self.user_service_url.join(endpoint).map_err(|_| ApiError {
            message: "ChatOS API 地址无效。".into(),
            unauthorized: false,
        })?;
        self.send(url, method, body, access_token).await
    }

    async fn send<B: Serialize + ?Sized, R: DeserializeOwned>(
        &self,
        url: Url,
        method: &str,
        body: Option<&B>,
        access_token: Option<&str>,
    ) -> Result<ApiReply<R>, ApiError> {
        let endpoint = url.path().to_owned();
        let method = reqwest::Method::from_bytes(method.as_bytes()).map_err(|_| ApiError {
            message: "请求方法无效。".into(),
            unauthorized: false,
        })?;
        let mut request = self
            .client
            .request(method, url)
            .header("Accept", "application/json")
            .header("Content-Type", "application/json")
            .header("X-Chatos-Client-Surface", "local-connector-desktop");
        if let Some(token) = access_token {
            request = request.bearer_auth(token);
        }
        if let Some(body) = body {
            request = request.json(body);
        }
        let response = request.send().await.map_err(|_| ApiError {
            message: "无法连接 ChatOS 服务，请检查网络后重试。".into(),
            unauthorized: false,
        })?;
        let status = response.status();
        let refreshed_token = response
            .headers()
            .get("x-access-token")
            .and_then(|value| value.to_str().ok())
            .and_then(non_empty_owned);
        let limit = if endpoint.ends_with("/api/memory/device-sync") {
            memory_engine_sdk::replication::PACKET_LIMIT
        } else {
            MAXIMUM_RESPONSE_BYTES
        };
        if response
            .content_length()
            .is_some_and(|size| size > limit as u64)
        {
            return Err(ApiError {
                message: "服务器响应过大。".into(),
                unauthorized: false,
            });
        }
        let bytes = response.bytes().await.map_err(|_| ApiError {
            message: "无法读取服务器响应。".into(),
            unauthorized: false,
        })?;
        if bytes.len() > limit {
            return Err(ApiError {
                message: "服务器响应过大。".into(),
                unauthorized: false,
            });
        }
        if !status.is_success() {
            return Err(ApiError {
                message: error_message(status, &bytes),
                unauthorized: status == StatusCode::UNAUTHORIZED,
            });
        }
        let source = if bytes.is_empty() {
            b"null".as_slice()
        } else {
            bytes.as_ref()
        };
        let value = serde_json::from_slice(source).map_err(|error| ApiError {
            message: response_decode_error(&endpoint, &error),
            unauthorized: false,
        })?;
        Ok(ApiReply {
            value,
            refreshed_token,
        })
    }
}

pub(crate) fn runtime_api_base_url() -> String {
    if let Ok(value) = std::env::var("CHATOS_API_BASE_URL") {
        if !value.trim().is_empty() {
            return value;
        }
    }
    if std::env::var("CHATOS_DEPLOYMENT_PROFILE").as_deref() == Ok("production")
        || !cfg!(debug_assertions)
    {
        "https://gateway.jgoool.com".into()
    } else {
        "http://127.0.0.1:9080".into()
    }
}

pub(crate) fn runtime_connector_base_url() -> String {
    if let Ok(value) = std::env::var("CHATOS_CONNECTOR_BASE_URL") {
        if !value.trim().is_empty() {
            return value;
        }
    }
    if std::env::var("CHATOS_DEPLOYMENT_PROFILE").as_deref() == Ok("production")
        || !cfg!(debug_assertions)
    {
        "https://connector.jgoool.com".into()
    } else {
        "http://127.0.0.1:9080".into()
    }
}

fn error_message(status: StatusCode, bytes: &[u8]) -> String {
    if let Ok(payload) = serde_json::from_slice::<ErrorPayload>(bytes) {
        if let Some(message) = payload.message.as_deref().and_then(non_empty_owned) {
            return message;
        }
        if let Some(error) = payload.error {
            if let Some(message) = error.as_str().and_then(non_empty_owned) {
                if matches!(
                    message.as_str(),
                    "register via user_service failed"
                        | "send register verification code via user_service failed"
                ) {
                    if let Some(detail) = payload.detail.as_deref().and_then(non_empty_owned) {
                        return detail;
                    }
                }
                return message;
            }
            if let Some(message) = error
                .get("message")
                .and_then(|value| value.as_str())
                .and_then(non_empty_owned)
            {
                return message;
            }
        }
        if let Some(detail) = payload.detail.as_deref().and_then(non_empty_owned) {
            return detail;
        }
    }
    match status.as_u16() {
        401 => "登录状态已失效，请重新登录。",
        502 => "服务网关暂时无法连接后端，请稍后重试。",
        503 => "服务正在启动或暂时不可用，请稍后重试。",
        504 => "服务响应超时，请稍后重试。",
        _ => "服务器请求失败，请稍后重试。",
    }
    .into()
}

fn non_empty_owned(value: &str) -> Option<String> {
    let value = value.trim();
    (!value.is_empty()).then(|| value.to_owned())
}

fn response_decode_error(endpoint: &str, error: &serde_json::Error) -> String {
    if error.is_syntax() || error.is_eof() {
        format!("服务器返回了无法识别的数据（接口：{endpoint}）。")
    } else {
        format!("服务器返回的数据格式与当前客户端不兼容（接口：{endpoint}）。")
    }
}

#[cfg(test)]
mod tests;
