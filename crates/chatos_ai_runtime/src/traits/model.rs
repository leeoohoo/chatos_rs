// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use serde::{Deserialize, Serialize};
use serde_json::Value;

pub const DEFAULT_MODEL_REQUEST_MAX_RETRIES: usize = 5;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct JsonSchemaOutputFormat {
    pub name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    pub schema: Value,
    #[serde(default = "default_strict_json_schema")]
    pub strict: bool,
}

const fn default_strict_json_schema() -> bool {
    true
}

impl JsonSchemaOutputFormat {
    pub fn strict(name: impl Into<String>, schema: Value) -> Self {
        Self {
            name: name.into(),
            description: None,
            schema,
            strict: true,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RuntimeMessage {
    pub role: String,
    pub content: Value,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct ModelRuntimeConfig {
    /// Enabled by the desktop host, never by a serialized server request.
    /// Catalog sizes guide recall and compaction, not admission to inference.
    #[serde(skip)]
    pub provider_managed_limits: bool,
    pub model_capability_revision: String,
    pub context_window_tokens: usize,
    pub output_reserve_tokens: usize,
    pub protocol_overhead_estimator_id: String,
    pub tokenizer_id: Option<String>,
    pub base_url: String,
    pub api_key: String,
    pub model: String,
    pub provider: String,
    pub supports_responses: bool,
    pub supports_images: Option<bool>,
    pub instructions: Option<String>,
    pub temperature: Option<f64>,
    pub max_output_tokens: Option<i64>,
    pub thinking_level: Option<String>,
    pub prompt_cache_key: Option<String>,
    pub previous_response_id: Option<String>,
    pub request_cwd: Option<String>,
    pub include_prompt_cache_retention: bool,
    pub request_body_limit_bytes: Option<usize>,
    pub max_transient_retries: Option<usize>,
    /// Compaction trigger, independent of which side performs compaction.
    pub responses_compaction_threshold: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub output_format: Option<JsonSchemaOutputFormat>,
}

macro_rules! impl_model_request_builders {
    () => {
        pub fn with_responses_support(mut self, supports_responses: bool) -> Self {
            self.supports_responses = supports_responses;
            self
        }

        pub fn with_instructions(mut self, instructions: Option<String>) -> Self {
            self.instructions = instructions;
            self
        }

        pub fn with_temperature(mut self, temperature: Option<f64>) -> Self {
            self.temperature = temperature;
            self
        }

        pub fn with_max_output_tokens(mut self, max_output_tokens: Option<i64>) -> Self {
            self.max_output_tokens = max_output_tokens;
            self
        }

        pub fn with_thinking_level(mut self, thinking_level: Option<String>) -> Self {
            self.thinking_level = thinking_level;
            self
        }

        pub fn with_request_body_limit_bytes(
            mut self,
            request_body_limit_bytes: Option<usize>,
        ) -> Self {
            self.request_body_limit_bytes = request_body_limit_bytes;
            self
        }

        pub fn with_max_transient_retries(mut self, max_transient_retries: Option<usize>) -> Self {
            self.max_transient_retries = max_transient_retries;
            self
        }
    };
}

impl ModelRuntimeConfig {
    pub fn validate_model_capability(&self) -> Result<(), String> {
        if self.model_capability_revision.trim().is_empty()
            || self.protocol_overhead_estimator_id.trim().is_empty()
            || (!self.provider_managed_limits && self.output_reserve_tokens == 0)
            || (self.output_reserve_tokens > 0
                && self.output_reserve_tokens >= self.context_window_tokens)
        {
            return Err("published model capability snapshot is required".to_string());
        }
        if self.max_output_tokens.is_some_and(|value| {
            value <= 0
                || (!self.provider_managed_limits
                    && value as u128 > self.output_reserve_tokens as u128)
        }) {
            return Err("max_output_tokens must not exceed output_reserve_tokens".to_string());
        }
        Ok(())
    }

    pub fn openai_compatible(
        base_url: impl Into<String>,
        api_key: impl Into<String>,
        model: impl Into<String>,
        provider: impl Into<String>,
    ) -> Self {
        Self {
            base_url: base_url.into(),
            api_key: api_key.into(),
            model: model.into(),
            provider: provider.into(),
            ..Self::default()
        }
    }

    impl_model_request_builders!();

    pub fn to_model_request(&self, input: Value, tools: Vec<Value>) -> ModelRequest {
        let supports_responses = crate::model_config::effective_responses_support(
            self.provider.as_str(),
            self.base_url.as_str(),
            self.supports_responses,
        );
        let published_input_limit = self
            .context_window_tokens
            .checked_sub(self.output_reserve_tokens)
            .filter(|limit| *limit >= 2_048);
        let responses_compaction_threshold = if self.provider_managed_limits {
            // A reported input size is local planning metadata, not permission
            // to opt the user into a provider-specific compaction feature.
            None
        } else if supports_responses {
            published_input_limit.map(|input_limit| {
                self.responses_compaction_threshold
                    .unwrap_or(input_limit)
                    .min(input_limit)
            })
        } else {
            None
        };
        ModelRequest {
            provider_managed_limits: self.provider_managed_limits,
            model_capability_revision: self.model_capability_revision.clone(),
            context_window_tokens: self.context_window_tokens,
            output_reserve_tokens: self.output_reserve_tokens,
            protocol_overhead_estimator_id: self.protocol_overhead_estimator_id.clone(),
            tokenizer_id: self.tokenizer_id.clone(),
            input,
            model: self.model.clone(),
            provider: self.provider.clone(),
            base_url: self.base_url.clone(),
            api_key: self.api_key.clone(),
            supports_responses,
            instructions: self.instructions.clone(),
            tools,
            temperature: self.temperature,
            max_output_tokens: if self.provider_managed_limits {
                self.max_output_tokens
            } else {
                self.max_output_tokens.or_else(|| {
                    i64::try_from(self.output_reserve_tokens)
                        .ok()
                        .filter(|output| *output > 0)
                })
            },
            thinking_level: self.thinking_level.clone(),
            prompt_cache_key: self.prompt_cache_key.clone(),
            previous_response_id: self.previous_response_id.clone(),
            request_cwd: self.request_cwd.clone(),
            include_prompt_cache_retention: self.include_prompt_cache_retention,
            request_body_limit_bytes: self.request_body_limit_bytes,
            max_transient_retries: self.max_transient_retries,
            responses_compaction_threshold,
            output_format: self.output_format.clone(),
        }
    }
}

#[derive(Debug, Clone)]
pub struct ModelRequest {
    pub provider_managed_limits: bool,
    pub model_capability_revision: String,
    pub context_window_tokens: usize,
    pub output_reserve_tokens: usize,
    pub protocol_overhead_estimator_id: String,
    pub tokenizer_id: Option<String>,
    pub input: Value,
    pub model: String,
    pub provider: String,
    pub base_url: String,
    pub api_key: String,
    pub supports_responses: bool,
    pub instructions: Option<String>,
    pub tools: Vec<Value>,
    pub temperature: Option<f64>,
    pub max_output_tokens: Option<i64>,
    pub thinking_level: Option<String>,
    pub prompt_cache_key: Option<String>,
    pub previous_response_id: Option<String>,
    pub request_cwd: Option<String>,
    pub include_prompt_cache_retention: bool,
    pub request_body_limit_bytes: Option<usize>,
    pub max_transient_retries: Option<usize>,
    pub responses_compaction_threshold: Option<usize>,
    pub output_format: Option<JsonSchemaOutputFormat>,
}

impl ModelRequest {
    impl_model_request_builders!();

    pub fn openai_compatible(
        base_url: impl Into<String>,
        api_key: impl Into<String>,
        model: impl Into<String>,
        provider: impl Into<String>,
        input: Value,
    ) -> Self {
        Self {
            provider_managed_limits: false,
            model_capability_revision: String::new(),
            context_window_tokens: 0,
            output_reserve_tokens: 0,
            protocol_overhead_estimator_id: String::new(),
            tokenizer_id: None,
            input,
            model: model.into(),
            provider: provider.into(),
            base_url: base_url.into(),
            api_key: api_key.into(),
            supports_responses: false,
            instructions: None,
            tools: Vec::new(),
            temperature: None,
            max_output_tokens: None,
            thinking_level: None,
            prompt_cache_key: None,
            previous_response_id: None,
            request_cwd: None,
            include_prompt_cache_retention: false,
            request_body_limit_bytes: None,
            max_transient_retries: None,
            responses_compaction_threshold: None,
            output_format: None,
        }
    }

    pub fn with_tools(mut self, tools: Vec<Value>) -> Self {
        self.tools = tools;
        self
    }
}

#[derive(Clone, Default)]
pub struct RuntimeCallbacks {
    /// Body chunk sizes only. Tool arguments may be streaming without any text deltas.
    pub on_model_stream_activity: Option<std::sync::Arc<dyn Fn(usize) + Send + Sync>>,
    /// Transient semantic deltas, never a validated call or an execution event.
    pub on_model_tool_delta: Option<std::sync::Arc<dyn Fn(Value) + Send + Sync>>,
    pub on_chunk: Option<std::sync::Arc<dyn Fn(String) + Send + Sync>>,
    pub on_thinking: Option<std::sync::Arc<dyn Fn(String) + Send + Sync>>,
    pub on_tools_start: Option<std::sync::Arc<dyn Fn(Value) + Send + Sync>>,
    pub on_tools_stream: Option<std::sync::Arc<dyn Fn(Value) + Send + Sync>>,
    pub on_tools_end: Option<std::sync::Arc<dyn Fn(Value) + Send + Sync>>,
    pub on_turn_phase: Option<std::sync::Arc<dyn Fn(Value) + Send + Sync>>,
    pub on_runtime_guidance_applied: Option<std::sync::Arc<dyn Fn(Value) + Send + Sync>>,
    pub on_context_summarized_start: Option<std::sync::Arc<dyn Fn(Value) + Send + Sync>>,
    pub on_context_summarized_stream: Option<std::sync::Arc<dyn Fn(Value) + Send + Sync>>,
    pub on_context_summarized_end: Option<std::sync::Arc<dyn Fn(Value) + Send + Sync>>,
    /// Called with the logical model input before a provider payload is built.
    pub on_before_model_input: Option<std::sync::Arc<dyn Fn(Value) + Send + Sync>>,
    /// Called with the exact provider payload immediately before it is sent.
    pub on_before_send_model_request: Option<std::sync::Arc<dyn Fn(Value) + Send + Sync>>,
    /// Transport milestones for the live request, including unsuccessful requests.
    pub on_model_transport_phase: Option<std::sync::Arc<dyn Fn(Value) + Send + Sync>>,
    /// Receives a bounded operational summary after the provider request has
    /// either parsed or failed. It must never contain raw model input/output.
    pub on_model_response: Option<std::sync::Arc<dyn Fn(Value) + Send + Sync>>,
}
