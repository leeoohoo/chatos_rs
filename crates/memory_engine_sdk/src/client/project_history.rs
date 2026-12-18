// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use reqwest::Method;

use crate::models::{ProjectHistoryPage, ProjectHistoryRequest};

use super::{require_direct_source_id, AuthMode, MemoryEngineClient};

impl MemoryEngineClient {
    pub async fn search_project_history(
        &self,
        request: &ProjectHistoryRequest,
    ) -> Result<ProjectHistoryPage, String> {
        let AuthMode::Direct { source_id } = &self.auth else {
            return Err("project history requires a user-scoped Memory client".into());
        };
        if require_direct_source_id(source_id, "search_project_history")? != request.source_id {
            return Err(
                "project history source does not match the configured Memory source".into(),
            );
        }
        self.send_json(Method::POST, "/project-history/search", Some(request))
            .await
    }
}
