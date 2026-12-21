// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use std::fmt;
use std::str::FromStr;

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use thiserror::Error;

pub const DEFAULT_AGENT_PROMPT_PROFILE: &str = "default";

pub fn normalize_agent_prompt_profile(value: Option<&str>) -> String {
    value
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .unwrap_or(DEFAULT_AGENT_PROMPT_PROFILE)
        .to_string()
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AgentPromptVendor {
    Glm,
    Deepseek,
    Gpt,
    Kimi,
    Claude,
    Gemini,
}

impl AgentPromptVendor {
    pub const ALL: [Self; 6] = [
        Self::Glm,
        Self::Deepseek,
        Self::Gpt,
        Self::Kimi,
        Self::Claude,
        Self::Gemini,
    ];

    // Older SDKs decode a closed enum. Only include new values on opt-in.
    pub fn bundle_vendors(include_native: bool) -> &'static [Self] {
        if include_native {
            &Self::ALL
        } else {
            &[Self::Glm, Self::Deepseek, Self::Gpt, Self::Kimi]
        }
    }

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Glm => "glm",
            Self::Deepseek => "deepseek",
            Self::Gpt => "gpt",
            Self::Kimi => "kimi",
            Self::Claude => "claude",
            Self::Gemini => "gemini",
        }
    }
}

impl fmt::Display for AgentPromptVendor {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(self.as_str())
    }
}

impl FromStr for AgentPromptVendor {
    type Err = AgentPromptResolutionError;

    fn from_str(value: &str) -> Result<Self, Self::Err> {
        match value.trim().to_ascii_lowercase().replace('-', "_").as_str() {
            "glm" | "glm_chat" | "glm_responses" | "zhipu" | "zhipuai" | "zai" | "chatglm" => {
                Ok(Self::Glm)
            }
            "deepseek" | "deepseek_chat" | "deepseek_responses" => Ok(Self::Deepseek),
            "gpt"
            | "openai"
            | "auto_responses"
            | "openai_responses"
            | "chat_compatible"
            | "openai_compatible"
            | "responses_compatible" => Ok(Self::Gpt),
            "kimi" | "kimi_chat" | "kimi_responses" | "kimik2" | "moonshot" => Ok(Self::Kimi),
            "claude" | "anthropic" | "anthropic_messages" => Ok(Self::Claude),
            "gemini" | "gemini_generate_content" => Ok(Self::Gemini),
            other => Err(AgentPromptResolutionError::UnsupportedModelVendor(
                other.to_string(),
            )),
        }
    }
}

pub fn normalize_agent_prompt_vendor(
    explicit_prompt_vendor: Option<&str>,
    model_provider: &str,
) -> Option<AgentPromptVendor> {
    explicit_prompt_vendor
        .map(str::trim)
        .filter(|value| !value.is_empty() && !value.eq_ignore_ascii_case("auto"))
        .unwrap_or(model_provider)
        .parse()
        .ok()
}

pub fn required_agent_prompt_vendor(
    explicit_prompt_vendor: Option<&str>,
    model_provider: &str,
) -> Result<AgentPromptVendor, AgentPromptResolutionError> {
    normalize_agent_prompt_vendor(explicit_prompt_vendor, model_provider).ok_or_else(|| {
        AgentPromptResolutionError::UnsupportedModelVendor(model_provider.trim().to_string())
    })
}

pub fn agent_prompt_checksum(content: &str) -> String {
    let mut hasher = Sha256::new();
    hasher.update(content.as_bytes());
    format!("sha256:{}", hex::encode(hasher.finalize()))
}

pub fn validate_agent_prompt_checksum(content: &str, checksum: &str) -> bool {
    agent_prompt_checksum(content) == checksum.trim()
}

#[derive(Debug, Error, Clone, PartialEq, Eq)]
pub enum AgentPromptResolutionError {
    #[error("unsupported_model_vendor: {0}")]
    UnsupportedModelVendor(String),
    #[error("agent_prompt_not_configured")]
    NotConfigured,
    #[error("agent_prompt_disabled")]
    Disabled,
    #[error("agent_prompt_empty")]
    Empty,
    #[error("agent_prompt_checksum_invalid")]
    ChecksumInvalid,
    #[error("agent_prompt_bundle_not_initialized")]
    BundleNotInitialized,
    #[error("agent_prompt_gateway_unavailable")]
    GatewayUnavailable,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn explicit_vendor_wins_over_provider_alias() {
        assert_eq!(
            required_agent_prompt_vendor(Some("glm"), "openai").expect("vendor"),
            AgentPromptVendor::Glm
        );
    }

    #[test]
    fn provider_aliases_map_to_fixed_prompt_vendors() {
        for (provider, expected) in [
            ("zhipu", AgentPromptVendor::Glm),
            ("deepseek", AgentPromptVendor::Deepseek),
            ("openai", AgentPromptVendor::Gpt),
            ("moonshot", AgentPromptVendor::Kimi),
            ("anthropic_messages", AgentPromptVendor::Claude),
            ("anthropic", AgentPromptVendor::Claude),
            ("gemini_generate_content", AgentPromptVendor::Gemini),
        ] {
            assert_eq!(
                required_agent_prompt_vendor(None, provider).expect("vendor"),
                expected
            );
        }
    }

    #[test]
    fn native_templates_round_trip_without_changing_legacy_bundles() {
        for vendor in AgentPromptVendor::ALL {
            let json = serde_json::to_string(&vendor).unwrap();
            assert_eq!(
                serde_json::from_str::<AgentPromptVendor>(&json).unwrap(),
                vendor
            );
            assert_eq!(vendor.as_str().parse(), Ok(vendor));
        }
        assert_eq!(AgentPromptVendor::bundle_vendors(false).len(), 4);
        assert!(!AgentPromptVendor::bundle_vendors(false).contains(&AgentPromptVendor::Claude));
        assert_eq!(
            AgentPromptVendor::bundle_vendors(true),
            AgentPromptVendor::ALL
        );
        assert_eq!(
            normalize_agent_prompt_vendor(Some("auto"), "gemini_generate_content"),
            Some(AgentPromptVendor::Gemini)
        );
        assert_eq!(
            normalize_agent_prompt_vendor(Some("Claude"), "chat_compatible"),
            Some(AgentPromptVendor::Claude)
        );
        assert_eq!(
            normalize_agent_prompt_vendor(Some("gpt"), "anthropic_messages"),
            Some(AgentPromptVendor::Gpt)
        );
        assert_eq!(normalize_agent_prompt_vendor(Some("unknown"), "gpt"), None);
    }

    #[test]
    fn checksum_round_trip_is_stable() {
        let checksum = agent_prompt_checksum("system prompt");
        assert!(validate_agent_prompt_checksum(
            "system prompt",
            checksum.as_str()
        ));
        assert!(!validate_agent_prompt_checksum(
            "changed",
            checksum.as_str()
        ));
    }

    #[test]
    fn missing_prompt_profile_resolves_to_default() {
        assert_eq!(normalize_agent_prompt_profile(None), "default");
        assert_eq!(normalize_agent_prompt_profile(Some("  ")), "default");
        assert_eq!(
            normalize_agent_prompt_profile(Some("chatos_plan")),
            "chatos_plan"
        );
    }
}
