// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

//! Stable connection presets. The provider key travels with the immutable
//! model snapshot. Never infer optional features from a model name or URL.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WireProtocol {
    Responses,
    ChatCompletions,
    AnthropicMessages,
    GeminiGenerateContent,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Compaction {
    Runtime,
    Upstream,
}

#[derive(Clone, Copy, Debug)]
pub struct ModelTransport {
    pub protocol: WireProtocol,
    pub compaction: Compaction,
    pub vendor: &'static str,
    pub default_url: Option<&'static str>,
    pub legacy: bool,
}

impl ModelTransport {
    /// Responses support and provider-side compaction are independent capabilities.
    pub fn preset(key: &str) -> Option<Self> {
        use Compaction::*;
        use WireProtocol::*;
        let (protocol, compaction, vendor, default_url) = match key {
            "auto_responses" => (Responses, Upstream, "openai_compatible", None),
            "responses_compatible" | "openai_compatible" => {
                (Responses, Runtime, "openai_compatible", None)
            }
            "openai_responses" => (
                Responses,
                Upstream,
                "gpt",
                Some("https://api.openai.com/v1"),
            ),
            // The runtime opts in per model and per request, never on discovery.
            "anthropic_messages" | "anthropic_compact" => (
                AnthropicMessages,
                if key == "anthropic_compact" {
                    Upstream
                } else {
                    Runtime
                },
                "anthropic",
                Some("https://api.anthropic.com/v1"),
            ),
            "gemini_generate_content" => (
                GeminiGenerateContent,
                Runtime,
                "gemini",
                Some("https://generativelanguage.googleapis.com/v1beta"),
            ),
            "chat_compatible" => (ChatCompletions, Runtime, "openai_compatible", None),
            "deepseek_responses" => (
                Responses,
                Runtime,
                "deepseek",
                Some("https://api.deepseek.com"),
            ),
            "deepseek_chat" => (
                ChatCompletions,
                Runtime,
                "deepseek",
                Some("https://api.deepseek.com"),
            ),
            "kimi_responses" => (
                Responses,
                Runtime,
                "kimi",
                Some("https://api.moonshot.cn/v1"),
            ),
            "glm_responses" => (
                Responses,
                Runtime,
                "glm",
                Some("https://open.bigmodel.cn/api/v1"),
            ),
            "kimi_chat" => (
                ChatCompletions,
                Runtime,
                "kimi",
                Some("https://api.moonshot.cn/v1"),
            ),
            "glm_chat" => (
                ChatCompletions,
                Runtime,
                "glm",
                Some("https://open.bigmodel.cn/api/paas/v4"),
            ),
            _ => return None,
        };
        Some(Self {
            protocol,
            compaction,
            vendor,
            default_url,
            legacy: false,
        })
    }

    pub fn resolve(key: &str) -> Self {
        let key = key.trim().to_ascii_lowercase().replace('-', "_");
        if let Some(profile) = Self::preset(&key) {
            return profile;
        }
        // Previous clients persisted "gpt" for managed New API gateways.
        // A vendor label by itself never opts into upstream compaction.
        let legacy = matches!(key.as_str(), "gpt" | "openai");
        Self {
            protocol: WireProtocol::Responses,
            compaction: if legacy {
                Compaction::Upstream
            } else {
                Compaction::Runtime
            },
            vendor: match key.as_str() {
                "deepseek" => "deepseek",
                "kimi" | "moonshot" | "kimik2" => "kimi",
                "glm" | "zhipu" | "zhipuai" | "zai" | "chatglm" => "glm",
                _ => "openai_compatible",
            },
            default_url: None,
            legacy,
        }
    }

    /// Messages requires max_tokens. A planning reserve is never a request
    /// parameter for protocols that allow the provider to choose its limit.
    pub fn output_limit(self, explicit: Option<i64>, reserve: usize) -> Option<i64> {
        explicit.or_else(|| {
            (self.protocol == WireProtocol::AnthropicMessages)
                .then(|| i64::try_from(reserve).ok().filter(|v| *v > 0))
                .flatten()
        })
    }

    /// Only callers with their own argument validation may omit wire strictness.
    pub fn supports_strict_tools(self) -> bool {
        matches!(
            (self.protocol, self.vendor),
            (WireProtocol::Responses, "gpt")
                | (WireProtocol::AnthropicMessages, _)
                | (
                    WireProtocol::ChatCompletions | WireProtocol::Responses,
                    "kimi"
                )
        )
    }

    pub fn memory_json_object(self) -> bool {
        self.protocol == WireProtocol::ChatCompletions && matches!(self.vendor, "deepseek" | "glm")
    }

    /// Shared by model discovery and inference. Never put credentials in URLs.
    pub fn authenticate(
        self,
        request: reqwest::RequestBuilder,
        key: &str,
    ) -> reqwest::RequestBuilder {
        match self.protocol {
            WireProtocol::AnthropicMessages => {
                let request = request
                    .header("x-api-key", key)
                    .header("anthropic-version", "2023-06-01");
                if self.compaction == Compaction::Upstream {
                    request.header("anthropic-beta", "compact-2026-01-12")
                } else {
                    request
                }
            }
            WireProtocol::GeminiGenerateContent => request.header("x-goog-api-key", key),
            _ => request.bearer_auth(key),
        }
    }

    pub fn endpoint(self) -> &'static str {
        match self.protocol {
            WireProtocol::Responses => "responses",
            WireProtocol::ChatCompletions => "chat/completions",
            WireProtocol::AnthropicMessages => "messages",
            WireProtocol::GeminiGenerateContent => "generateContent",
        }
    }
}
