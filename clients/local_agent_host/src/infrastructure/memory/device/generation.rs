// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use crate::infrastructure::control_plane::{decode_model_config, without_synthetic_limits};
use crate::{LocalModelConfigSnapshot, LocalModelCredentialResolver};
use chatos_ai_runtime::{
    build_responses_text_input, run_compatible_prompt_with, AiRequestHandler, SimplePromptOptions,
};
use chatos_memory_core::{Generation, LocalMemory};
use std::{sync::Arc, time::Duration};
use tokio::sync::watch;

/// Construct only from a locally chosen model and a trusted credential resolver. Changing
/// accounts, model settings or endpoint requires replacing the worker and its snapshot.
pub struct DeviceSummaryWorker {
    db: LocalMemory,
    snapshot: LocalModelConfigSnapshot,
    credentials: Arc<dyn LocalModelCredentialResolver>,
    handler: AiRequestHandler,
    policy: &'static chatos_device_policy::SummaryPolicy,
    limits: Option<(usize, usize)>,
}

impl DeviceSummaryWorker {
    pub fn new(
        db: LocalMemory,
        snapshot: LocalModelConfigSnapshot,
        credentials: Arc<dyn LocalModelCredentialResolver>,
    ) -> Result<Self, String> {
        snapshot.validate()?;
        let snapshot = without_synthetic_limits(snapshot);
        if snapshot.owner_user_id != db.owner() {
            return Err("summary model owner mismatch".into());
        }
        let url =
            reqwest::Url::parse(&snapshot.base_url).map_err(|_| "invalid local model endpoint")?;
        let loopback = matches!(url.host_str(), Some("localhost" | "127.0.0.1" | "[::1]"));
        if !(url.scheme() == "https" || (url.scheme() == "http" && loopback))
            || url.password().is_some()
            || !url.username().is_empty()
            || url.query().is_some()
            || url.fragment().is_some()
        {
            return Err("summary model requires a trusted HTTPS or loopback endpoint".into());
        }
        let policy = &chatos_device_policy::bundled()?.summary;
        let input_capacity =
            usize::try_from(snapshot.context_window_tokens - snapshot.output_reserve_tokens)
                .map_err(|_| "unsupported model budget")?;
        let limits = (input_capacity > 0).then(|| {
            let budget = input_capacity.saturating_sub(memory_engine_sdk::estimate_text_tokens(
                &policy.system_prompt,
            ));
            (input_capacity, budget)
        });
        let http = reqwest::Client::builder()
            .timeout(Duration::from_millis(policy.request_timeout_ms))
            .redirect(reqwest::redirect::Policy::none())
            .build()
            .map_err(|_| "local model client unavailable")?;
        Ok(Self {
            db,
            snapshot,
            credentials,
            handler: AiRequestHandler::from_client(http),
            policy,
            limits,
        })
    }
    async fn generate(&self, job: &mut Generation) -> Result<String, String> {
        let key = self
            .credentials
            .resolve_model_api_key(self.db.owner(), &self.snapshot.credential_ref)
            .await
            .map_err(|_| "local model credential unavailable")?;
        if key.trim().is_empty() {
            return Err("local model credential unavailable".into());
        }
        let mut config = decode_model_config(self.snapshot.clone(), key)?;
        config.validate_model_capability()?;
        // A standalone summary must not continue a foreground Responses conversation.
        config.responses_compaction_threshold = None;
        let response = loop {
            let prompt = serde_json::to_string(&job.input).map_err(|_| "invalid memory input")?;
            if self.limits.is_some_and(|(_, budget)| {
                memory_engine_sdk::estimate_text_tokens(&prompt) > budget
            }) || !self.db.current(job).await.map_err(|e| e.to_string())?
            {
                return Err("local summary inputs changed or exceeded budget".into());
            }
            match run_compatible_prompt_with(
                &self.handler,
                &config,
                &prompt,
                SimplePromptOptions {
                    system_prompt: Some(self.policy.system_prompt.clone()),
                    max_transient_retries: Some(0),
                    ..Default::default()
                },
                build_responses_text_input,
            )
            .await
            {
                Ok(response) => break response,
                Err(error)
                    if ["status 400 ", "status 413 ", "status 422 "]
                        .iter()
                        .any(|s| error.starts_with(s))
                        && chatos_ai_runtime::is_context_length_exceeded_error(&error)
                        && job.reduce_after_context_rejection() =>
                {
                    continue
                }
                Err(_) => return Err("local memory generation failed".into()),
            }
        };
        if response.content.trim().is_empty()
            || response.content.contains(&config.api_key)
            || matches!(
                response.response_status.as_deref(),
                Some("incomplete" | "failed" | "cancelled")
            )
            || matches!(
                response.finish_reason.as_deref(),
                Some("length" | "max_tokens" | "tool_calls" | "content_filter")
            )
        {
            return Err("local memory generation returned no usable text".into());
        }
        Ok(response.content.trim().to_owned())
    }

    pub async fn run_once(&self) -> Result<bool, String> {
        // A small summary model must not prevent the foreground Host from
        // starting. Keep the job pending for a later model selection.
        let Some(mut job) = (match self.limits {
            Some((_, 0)) => return Ok(false),
            Some((capacity, budget)) => self.db.claim_for_model(capacity, budget).await,
            None => self.db.claim_without_window().await,
        })
        .map_err(|e| e.to_string())?
        else {
            return Ok(false);
        };
        let result = self.generate(&mut job).await;
        self.db
            .finish(job, result.as_ref().ok().cloned())
            .await
            .map_err(|e| e.to_string())?;
        result.map(|_| true)
    }

    /// One consumer per device. Dropping the sender stops the loop, including in-flight HTTP.
    /// An interrupted generation becomes eligible again after its durable lease expires.
    pub async fn run_until_shutdown(&self, mut stop: watch::Receiver<bool>) {
        if self.db.schedule_direct_backlog().await.is_err() {
            eprintln!("Device memory backlog scheduling deferred");
        }
        let mut ticker = tokio::time::interval(Duration::from_millis(self.policy.poll_ms));
        ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        while !*stop.borrow() {
            tokio::select! {
                biased;
                changed=stop.changed()=>if changed.is_err(){return},
                _=async{
                    ticker.tick().await;
                    if self.run_once().await.is_err(){
                        eprintln!("Device memory summary deferred");
                    }
                }=>{}
            }
        }
    }
}
