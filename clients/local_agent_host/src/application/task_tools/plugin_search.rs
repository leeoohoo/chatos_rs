// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{envelope, LocalAgentRunRecord, LocalTaskToolExecutor};
use chatos_local_agent_protocol::{GetCapabilityPolicySnapshotCommand, HostCommand, HostResult};
use serde::Deserialize;
use serde_json::{json, Value};
use std::collections::HashSet;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Search {
    query: String,
    #[serde(default)]
    offset: usize,
}

impl LocalTaskToolExecutor {
    pub(super) async fn search_task_plugins(
        &self,
        parent: &LocalAgentRunRecord,
        arguments: &Value,
    ) -> Result<Value, String> {
        let search: Search = serde_json::from_value(arguments.clone())
            .map_err(|error| format!("invalid search_task_plugins input: {error}"))?;
        let query = search.query.trim().to_lowercase();
        if query.is_empty() || query.chars().count() > 200 {
            return Err("use 1..=200 characters of plugin keywords".into());
        }
        let result = self
            .runtime
            .try_handle_ephemeral(envelope(
                format!("plugin-search-{}", parent.run_id),
                HostCommand::GetCapabilityPolicySnapshot(GetCapabilityPolicySnapshotCommand {
                    owner_user_id: parent.owner_user_id.clone(),
                    profile_key: parent.profile_key.clone(),
                    capability_policy_revision: parent.capability_policy_revision.clone(),
                }),
            ))
            .await
            .map_err(|error| error.to_string())?;
        let HostResult::CapabilityPolicySnapshot { snapshot } = result else {
            return Err("missing Main Chat plugin choices".into());
        };
        let policy = self.required_task_policy(parent).await?;
        let mut available: HashSet<_> = policy
            .plugin_release_snapshots
            .iter()
            .flatten()
            .map(|plugin| (plugin.plugin_key.as_str(), plugin.component_key.as_str()))
            .collect();
        let mut ranked = Vec::new();
        for choice in snapshot
            .tools
            .iter()
            .filter_map(chatos_agent_profiles::task_plugin_choices)
            .flatten()
        {
            let fields = &choice["properties"];
            let key = fields["plugin_key"]["const"].as_str().unwrap_or_default();
            let component = fields["component_key"]["const"]
                .as_str()
                .unwrap_or_default();
            // A choice must be both selectable and frozen. Single and batch tools normally
            // contain the same catalog. A pair should appear only once in the result.
            if !available.remove(&(key, component)) {
                continue;
            }
            let title = choice["title"].as_str().unwrap_or_default();
            let names = format!("{key} {component}").to_lowercase();
            let description = title.to_lowercase();
            let mut score = 0;
            for term in query.split_whitespace() {
                if names.contains(term) {
                    score += 3;
                } else if component == "browser-cdp-mcp"
                    && [
                        "联网",
                        "网页",
                        "浏览器",
                        "上网",
                        "网站",
                        "搜索",
                        "新闻",
                        "web",
                        "search",
                    ]
                    .iter()
                    .any(|keyword| term.contains(keyword))
                {
                    score += 4;
                } else if description.contains(term) {
                    score += 1;
                }
            }
            if score > 0 {
                ranked.push((score, key, component, title));
            }
        }
        ranked.sort_by_key(|item| std::cmp::Reverse(item.0));
        let matches: Vec<_> = ranked
            .iter()
            .skip(search.offset)
            .take(4)
            .map(|(_, key, component, title)| {
                json!({
                    "plugin_key": key, "component_key": component,
                    "summary": title.chars().take(160).collect::<String>()
                })
            })
            .collect();
        let next = search.offset + matches.len();
        Ok(json!({"matches": matches, "next_offset": (next < ranked.len()).then_some(next)}))
    }
}
