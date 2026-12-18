// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::array;
use chatos_local_agent_protocol::{LocalAgentEventRecord, LocalRunCapabilityDisclosure};
use serde_json::{json, Value};
use std::collections::{BTreeMap, HashMap, HashSet};

struct Plugin<'a> {
    id: &'a str,
    key: &'a str,
    component: Option<&'a str>,
    name: String,
}

type Group = (Option<String>, String, String);

#[derive(Default)]
struct Call {
    name: String,
    route: String,
    count: usize,
    at: i64,
}

pub(super) struct Usage<'a> {
    plugins: Vec<Plugin<'a>>,
    disclosures: &'a [LocalRunCapabilityDisclosure],
    completions: HashMap<String, (String, String)>,
    groups: BTreeMap<Group, Call>,
}

impl<'a> Usage<'a> {
    pub fn new(input: &'a Value, disclosures: &'a [LocalRunCapabilityDisclosure]) -> Self {
        let options = &input["tool_options"];
        let mut releases = HashMap::new();
        for snapshot in array(
            options
                .get("release_snapshots")
                .unwrap_or(&input["release_snapshots"]),
        ) {
            if let Some(key) = snapshot["plugin_key"].as_str() {
                releases.insert(key, snapshot);
            }
        }
        let mut seen = HashSet::new();
        let plugins = array(&options["plugin_hints"])
            .iter()
            .filter_map(|hint| {
                let key = hint["plugin_key"].as_str()?;
                if !seen.insert(key) {
                    return None;
                }
                let release = releases.get(key);
                Some(Plugin {
                    key,
                    id: release.and_then(|r| r["plugin_id"].as_str()).unwrap_or(key),
                    component: hint["component_key"]
                        .as_str()
                        .or_else(|| release.and_then(|r| r["component_key"].as_str())),
                    name: humanize(key),
                })
            })
            .collect();
        Self {
            plugins,
            disclosures,
            completions: HashMap::new(),
            groups: BTreeMap::new(),
        }
    }

    pub fn complete(&mut self, invocation: &Value) {
        if let Some(id) = invocation["call_id"].as_str() {
            self.completions.insert(
                id.to_owned(),
                (
                    invocation["status"].as_str().unwrap_or("completed").into(),
                    invocation["execution_route"]
                        .as_str()
                        .unwrap_or("platform")
                        .into(),
                ),
            );
        }
    }

    pub fn request(&mut self, event: &LocalAgentEventRecord) {
        let payload = &event.payload;
        for call in array(payload.get("tool_calls").unwrap_or(&payload["calls"])) {
            let (Some(id), Some(name)) = (call["call_id"].as_str(), call["tool_name"].as_str())
            else {
                continue;
            };
            let args = &call["arguments"];
            let disclosure = if name == "capability_invoke" {
                self.disclosures.iter().find(|d| {
                    args["plugin_option"].as_str() == Some(d.plugin_option.as_str())
                        && args["tool_option"].as_str() == Some(d.tool_option.as_str())
                })
            } else {
                None
            };
            let plugin = disclosure.map(|d| {
                d.provider_id
                    .strip_prefix("plugin:")
                    .unwrap_or(&d.provider_id)
                    .to_owned()
            });
            let display = humanize(disclosure.map(|d| d.tool_name.as_str()).unwrap_or(name));
            let (status, route) = self
                .completions
                .get(id)
                .map(|(s, r)| (s.as_str(), r.as_str()))
                .unwrap_or(("running", "platform"));
            let group = self
                .groups
                .entry((plugin, display, status.into()))
                .or_default();
            if group.count == 0 || event.created_at_unix_ms > group.at {
                group.at = event.created_at_unix_ms;
                group.name = name.into();
                group.route = route.into();
            }
            group.count += 1;
        }
    }

    pub fn finish(self) -> Option<Value> {
        if self.plugins.is_empty() && self.groups.is_empty() {
            return None;
        }
        let mut counts = HashMap::new();
        let mut tools = Vec::new();
        for ((plugin, display, status), call) in self.groups {
            let plugin_name = plugin.as_deref().map(|id| {
                *counts.entry(id.to_owned()).or_insert(0) += call.count;
                self.plugins
                    .iter()
                    .rev()
                    .find(|p| p.id == id)
                    .or_else(|| self.plugins.iter().rev().find(|p| p.key == id))
                    .map(|p| p.name.as_str())
                    .unwrap_or(id)
            });
            tools.push(json!({
                "name":call.name, "display_name":display, "route":call.route,
                "plugin_id":plugin, "plugin_name":plugin_name, "status":status,
                "call_count":call.count, "latest_at_unix_ms":call.at
            }));
        }
        tools.sort_by_key(|t| std::cmp::Reverse(t["latest_at_unix_ms"].as_i64()));
        let plugins: Vec<_> = self
            .plugins
            .into_iter()
            .map(|p| {
                let count = counts.get(p.id).copied().unwrap_or(0);
                json!({"id":p.id,"key":p.key,"component_key":p.component,"display_name":p.name,
                "call_count":count,"status":if count > 0 {"used"} else {"available"}})
            })
            .collect();
        Some(json!({"version":1, "plugins":plugins, "tools":tools}))
    }
}

fn humanize(value: &str) -> String {
    value
        .split([' ', '_', '-'])
        .filter_map(|part| {
            let mut chars = part.chars();
            Some(format!(
                "{}{}",
                chars.next()?.to_uppercase(),
                chars.as_str()
            ))
        })
        .collect::<Vec<_>>()
        .join(" ")
}
