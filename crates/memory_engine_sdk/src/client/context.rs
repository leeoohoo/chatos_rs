// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use reqwest::{Method, StatusCode};

use crate::models::{
    ComposeContextError, ComposeContextRequest, ComposeContextResponse, MemoryRecallEpoch,
    MemoryReviewContext, MemoryReviewFact, MemoryReviewReceipt, MemoryReviewRequest,
    MemoryReviewWriteRequest, SdkComposeContextRequest, MEMORY_RECALL_CHANGED_CODE,
};

use super::transport::RequestError;
use super::{require_direct_source_id, AuthMode, MemoryEngineClient};

impl MemoryEngineClient {
    pub async fn memory_review(
        &self,
        req: &MemoryReviewRequest,
    ) -> Result<Vec<MemoryReviewFact>, String> {
        self.require_review_source(&req.context)?;
        self.send_json(Method::POST, "/context/review", Some(req))
            .await
    }

    pub async fn change_memory(
        &self,
        req: &MemoryReviewWriteRequest,
    ) -> Result<MemoryReviewReceipt, String> {
        self.require_review_source(&req.context)?;
        self.send_json(Method::POST, "/context/review/actions", Some(req))
            .await
    }

    pub async fn memory_recall_epoch(
        &self,
        req: &MemoryReviewContext,
    ) -> Result<MemoryRecallEpoch, String> {
        let path = match &self.auth {
            AuthMode::Direct { .. } => {
                self.require_review_source(req)?;
                "/context/recall-epoch"
            }
            AuthMode::SystemKey { .. } => "/sdk/context/recall-epoch",
        };
        self.send_json(Method::POST, path, Some(req)).await
    }

    fn require_review_source(&self, req: &MemoryReviewContext) -> Result<(), String> {
        let AuthMode::Direct { source_id } = &self.auth else {
            return Err("memory review requires a user-scoped Memory client".to_owned());
        };
        if require_direct_source_id(source_id, "memory_review")? != req.source_id {
            return Err(
                "memory review source does not match the configured Memory source".to_owned(),
            );
        }
        Ok(())
    }

    pub async fn compose_context(
        &self,
        req: &SdkComposeContextRequest,
    ) -> Result<ComposeContextResponse, String> {
        self.compose_context_checked(req)
            .await
            .map_err(|error| error.to_string())
    }

    pub async fn compose_context_checked(
        &self,
        req: &SdkComposeContextRequest,
    ) -> Result<ComposeContextResponse, ComposeContextError> {
        let result = match &self.auth {
            AuthMode::Direct { source_id } => {
                let source_id = require_direct_source_id(source_id, "compose_context")?;
                let direct = ComposeContextRequest {
                    tenant_id: req.tenant_id.clone(),
                    source_id: source_id.to_string(),
                    subject_id: req.subject_id.clone(),
                    context_project_subject_id: req.context_project_subject_id.clone(),
                    thread_id: req.thread_id.clone(),
                    query_text: req.query_text.clone(),
                    current_turn_id: req.current_turn_id.clone(),
                    model_capability_revision: req.model_capability_revision.clone(),
                    runtime_context_assertion: req.runtime_context_assertion.clone(),
                    policy: req.policy.clone(),
                };
                self.send_json_checked(Method::POST, "/context/compose", Some(&direct))
                    .await
            }
            AuthMode::SystemKey { .. } => {
                self.send_json_checked(Method::POST, "/sdk/context/compose", Some(req))
                    .await
            }
        };
        result.map_err(|error| match error {
            RequestError::Http {
                status, ref detail, ..
            } if (status == StatusCode::SERVICE_UNAVAILABLE
                && detail.trim() == MEMORY_RECALL_CHANGED_CODE)
                || (status == StatusCode::INTERNAL_SERVER_ERROR
                    && detail.trim() == "memory recall changed during compose; retry required") =>
            {
                ComposeContextError::RecallChanged
            }
            error => error.to_string().into(),
        })
    }
}
