// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use std::time::Duration;

use chatos_config_sdk::{ConfigClient, ConfigSnapshot, ConfigWatchState, ServicePressureSignal};
use tokio::task::JoinHandle;

pub use chatos_config_sdk::PlatformPressureLevel;

use crate::state::AppState;

const PLATFORM_PRESSURE_LEVEL_CONFIG_KEY: &str = "platform.pressure.level";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PluginManagementPressurePolicy {
    pub level: PlatformPressureLevel,
    pub queue_elevated_messages: u64,
    pub queue_critical_messages: u64,
    pub report_interval: Duration,
}

impl PluginManagementPressurePolicy {
    pub fn from_snapshot(snapshot: &ConfigSnapshot) -> Result<Self, String> {
        let level = snapshot.required_pressure_level(PLATFORM_PRESSURE_LEVEL_CONFIG_KEY)?;
        Ok(Self {
            level,
            queue_elevated_messages: 100,
            queue_critical_messages: 1_000,
            report_interval: Duration::from_secs(5),
        })
    }
}

pub type PluginManagementPressureState = ConfigWatchState<PluginManagementPressurePolicy>;

pub fn start_pressure_reporter(
    state: AppState,
    client: ConfigClient,
    service_id: String,
    running_version: Option<String>,
) -> JoinHandle<()> {
    tokio::spawn(async move {
        loop {
            let policy = state.pressure.snapshot();
            let signal = if !state.config.plugin_catalog_sync_enabled {
                pressure_signal_from_backlog(false, 0, &policy)
            } else {
                match state.store.plugin_catalog_sync_backlog().await {
                    Ok(ready_events) => pressure_signal_from_backlog(true, ready_events, &policy),
                    Err(error) => ServicePressureSignal {
                        level: PlatformPressureLevel::Critical,
                        reason: format!(
                            "Plugin Catalog database backlog inspection failed: {error}"
                        ),
                    },
                }
            };
            if let Err(error) = client
                .report_pressure(service_id.as_str(), running_version.as_deref(), &signal)
                .await
            {
                tracing::warn!(
                    error = error.as_str(),
                    "Plugin Management failed to report local pressure signal"
                );
            }

            tokio::time::sleep(policy.report_interval).await;
            let snapshot = match client.refresh().await {
                Ok(Some(snapshot)) => snapshot,
                Ok(None) => continue,
                Err(error) => {
                    tracing::warn!(
                        error = error.as_str(),
                        "Plugin Management pressure config refresh failed; keeping previous valid policy"
                    );
                    continue;
                }
            };
            let next = match PluginManagementPressurePolicy::from_snapshot(&snapshot) {
                Ok(next) => next,
                Err(error) => {
                    tracing::warn!(
                        revision = snapshot.revision,
                        error = error.as_str(),
                        "Plugin Management rejected invalid pressure config refresh"
                    );
                    continue;
                }
            };
            if state.pressure.update(next.clone()) {
                tracing::info!(
                    revision = snapshot.revision,
                    pressure_level = ?next.level,
                    queue_elevated_messages = next.queue_elevated_messages,
                    queue_critical_messages = next.queue_critical_messages,
                    report_interval_ms = next.report_interval.as_millis(),
                    "Plugin Management applied pressure policy from configuration center"
                );
            }
        }
    })
}

fn pressure_signal_from_backlog(
    enabled: bool,
    ready_events: u64,
    policy: &PluginManagementPressurePolicy,
) -> ServicePressureSignal {
    if !enabled {
        return ServicePressureSignal {
            level: PlatformPressureLevel::Normal,
            reason: "Plugin catalog sync is disabled".to_string(),
        };
    }
    let level = if ready_events >= policy.queue_critical_messages {
        PlatformPressureLevel::Critical
    } else if ready_events >= policy.queue_elevated_messages {
        PlatformPressureLevel::Elevated
    } else {
        PlatformPressureLevel::Normal
    };
    ServicePressureSignal {
        level,
        reason: format!("Plugin Catalog database ready_events={ready_events}"),
    }
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeMap;

    use serde_json::json;

    use super::*;

    fn snapshot() -> ConfigSnapshot {
        ConfigSnapshot {
            environment: "test".to_string(),
            service_name: "plugin-management-service".to_string(),
            revision: 1,
            checksum: "checksum".to_string(),
            values: BTreeMap::from([(
                PLATFORM_PRESSURE_LEVEL_CONFIG_KEY.to_string(),
                json!("normal"),
            )]),
            env: BTreeMap::new(),
            generated_at: "now".to_string(),
            stale: false,
            source: Some("configuration_center".to_string()),
        }
    }

    #[test]
    fn catalog_backlog_maps_to_normal_elevated_and_critical() {
        let policy = PluginManagementPressurePolicy::from_snapshot(&snapshot())
            .expect("valid pressure policy");
        assert_eq!(
            pressure_signal_from_backlog(true, 99, &policy).level,
            PlatformPressureLevel::Normal
        );
        assert_eq!(
            pressure_signal_from_backlog(true, 100, &policy).level,
            PlatformPressureLevel::Elevated
        );
        assert_eq!(
            pressure_signal_from_backlog(true, 1_000, &policy).level,
            PlatformPressureLevel::Critical
        );
    }

    #[test]
    fn disabled_sync_is_normal() {
        let policy = PluginManagementPressurePolicy::from_snapshot(&snapshot())
            .expect("valid pressure policy");
        assert_eq!(
            pressure_signal_from_backlog(false, 0, &policy).level,
            PlatformPressureLevel::Normal
        );
    }

    #[test]
    fn obsolete_report_interval_does_not_override_internal_policy() {
        let mut old = snapshot();
        old.values.insert(
            "plugin_management.pressure.report_interval_ms".to_string(),
            json!(0),
        );
        let policy = PluginManagementPressurePolicy::from_snapshot(&old).expect("pressure policy");
        assert_eq!(policy.report_interval, Duration::from_secs(5));
    }

    #[test]
    fn platform_pressure_level_is_required_and_strict() {
        let mut missing = snapshot();
        missing.values.remove(PLATFORM_PRESSURE_LEVEL_CONFIG_KEY);
        assert!(PluginManagementPressurePolicy::from_snapshot(&missing).is_err());

        let mut invalid = snapshot();
        invalid.values.insert(
            PLATFORM_PRESSURE_LEVEL_CONFIG_KEY.to_string(),
            json!("overloaded"),
        );
        assert!(PluginManagementPressurePolicy::from_snapshot(&invalid).is_err());
    }
}
