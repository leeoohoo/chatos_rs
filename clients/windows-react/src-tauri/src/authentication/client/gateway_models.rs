use serde::{Deserialize, Serialize};

#[derive(Clone, Debug, Deserialize)]
pub(crate) struct GatewayModelConfig {
    pub id: String,
    pub owner_user_id: String,
    pub name: String,
    pub provider: String,
    pub model: String,
    pub api_key: Option<String>,
    pub base_url: Option<String>,
    pub task_thinking_level: Option<String>,
    pub temperature: Option<f64>,
    pub max_output_tokens: Option<i64>,
    pub model_capability_revision: Option<String>,
    pub context_window_tokens: Option<i64>,
    pub output_reserve_tokens: Option<i64>,
    pub protocol_overhead_estimator_id: Option<String>,
    pub tokenizer_id: Option<String>,
    pub responses_compaction_threshold: Option<i64>,
    pub enabled: bool,
    #[serde(default)]
    pub task_enabled: Option<bool>,
    #[serde(default)]
    pub has_api_key: bool,
    #[serde(default)]
    pub supports_images: bool,
    #[serde(default)]
    pub supports_reasoning: bool,
    #[serde(default)]
    pub supports_responses: bool,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
pub(crate) struct GatewayManagedModelConfig {
    pub id: String,
    pub owner_user_id: String,
    pub source_provider_id: Option<String>,
    pub name: String,
    pub provider: String,
    pub prompt_vendor: Option<String>,
    pub model: String,
    pub base_url: Option<String>,
    pub task_thinking_level: Option<String>,
    pub temperature: Option<f64>,
    pub max_output_tokens: Option<i64>,
    pub enabled: bool,
    #[serde(default)]
    pub has_api_key: bool,
    #[serde(default)]
    pub supports_images: bool,
    #[serde(default)]
    pub supports_reasoning: bool,
    #[serde(default)]
    pub supports_responses: bool,
}

#[derive(Clone, Default, Debug, Deserialize, Serialize)]
pub(crate) struct GatewayModelSettings {
    pub model_request_max_retries: Option<i64>,
    pub memory_summary_model_config_id: Option<String>,
    pub memory_summary_thinking_level: Option<String>,
}

#[derive(Clone, Debug, Deserialize)]
pub(crate) struct GatewayModelProvider {
    pub id: String,
    pub owner_user_id: String,
    pub name: String,
    pub provider: String,
    pub prompt_vendor: Option<String>,
    pub base_url: Option<String>,
    #[serde(default)]
    pub has_api_key: bool,
    pub enabled: Option<bool>,
    pub supports_images: Option<bool>,
    pub supports_reasoning: Option<bool>,
    pub supports_responses: Option<bool>,
    pub last_sync_status: Option<String>,
    pub last_sync_error: Option<String>,
    pub imported_model_count: Option<i64>,
}

#[derive(Debug, Serialize)]
pub(crate) struct GatewayModelProviderMutation<'a> {
    pub name: &'a str,
    pub provider: &'a str,
    pub prompt_vendor: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub api_key: Option<&'a str>,
    pub clear_api_key: bool,
    pub base_url: &'a str,
    pub enabled: bool,
    pub supports_images: bool,
    pub supports_reasoning: bool,
    pub supports_responses: bool,
}

#[derive(Debug, Serialize)]
pub(crate) struct GatewayModelConfigMutation<'a> {
    pub task_thinking_level: Option<&'a str>,
    pub temperature: Option<f64>,
    pub clear_temperature: bool,
    pub max_output_tokens: Option<i64>,
    pub clear_max_output_tokens: bool,
}

#[derive(Debug, Serialize)]
pub(crate) struct GatewayModelSettingsMutation<'a> {
    pub model_request_max_retries: i64,
    pub memory_summary_model_config_id: Option<&'a str>,
    pub memory_summary_thinking_level: Option<&'a str>,
}

#[derive(Clone, Debug, Deserialize)]
pub(crate) struct GatewayAgentCapability {
    pub agent_key: String,
    pub owner_user_id: String,
    pub policy_revision: String,
    #[serde(default = "default_true")]
    pub agent_enabled: bool,
    #[serde(default)]
    pub mcps: Vec<GatewayResolvedCapability>,
    #[serde(default)]
    pub plugins: Vec<GatewayResolvedCapability>,
}

#[derive(Clone, Debug, Deserialize)]
pub(crate) struct GatewayManagedRuntimeConfig {
    #[serde(default)]
    pub native_agent_runtime_settings: Option<GatewayNativeAgentRuntimeSettings>,
    #[serde(default)]
    pub local_task_execution_settings: Option<GatewayLocalTaskExecutionSettings>,
}

#[derive(Clone, Debug, Deserialize)]
pub(crate) struct GatewayLocalTaskExecutionSettings {
    pub max_iterations: usize,
}

#[derive(Clone, Debug, Deserialize)]
pub(crate) struct GatewayNativeAgentRuntimeSettings {
    pub maximum_model_calls: usize,
    pub maximum_request_retries: usize,
    pub request_timeout_seconds: usize,
    pub run_timeout_seconds: usize,
    pub maximum_no_progress_rounds: usize,
    // The managed runtime endpoint is shared with macOS and no longer carries
    // model-specific context limits. Keep the fields for the story policy
    // compatibility path, but default them to the product policy values when
    // older Windows callers receive the current gateway shape.
    #[serde(default = "default_story_context_window_tokens")]
    pub context_window_tokens: usize,
    #[serde(default = "default_story_output_reserve_tokens")]
    pub output_reserve_tokens: usize,
}

fn default_story_context_window_tokens() -> usize {
    2_000_000
}

fn default_story_output_reserve_tokens() -> usize {
    30_000
}

#[derive(Clone, Debug, Deserialize)]
pub(crate) struct GatewayResolvedCapability {
    pub binding: GatewayCapabilityBinding,
    #[serde(default)]
    pub available: bool,
    #[serde(default)]
    pub status: String,
}

#[derive(Clone, Debug, Deserialize)]
pub(crate) struct GatewayCapabilityBinding {
    #[serde(default)]
    pub enabled: bool,
    #[serde(default)]
    pub required: bool,
}

fn default_true() -> bool {
    true
}
