// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use std::time::Duration;

use chatos_config_sdk::{ConfigClient, ConfigSnapshot, ConfigWatchState, ServicePressureSignal};
use tokio::task::JoinHandle;

pub use chatos_config_sdk::PlatformPressureLevel;

use crate::models::LocalConnectorRelayStats;
use crate::state::AppState;

const PLATFORM_PRESSURE_LEVEL_CONFIG_KEY: &str = "platform.pressure.level";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LocalConnectorPressurePolicy {
    pub level: PlatformPressureLevel,
    pub pending_relay_elevated: usize,
    pub pending_relay_critical: usize,
    pub report_interval: Duration,
}

impl LocalConnectorPressurePolicy {
    pub fn from_snapshot(snapshot: &ConfigSnapshot) -> Result<Self, String> {
        let level = snapshot.required_pressure_level(PLATFORM_PRESSURE_LEVEL_CONFIG_KEY)?;
        Ok(Self {
            level,
            pending_relay_elevated: 1_000,
            pending_relay_critical: 5_000,
            report_interval: Duration::from_secs(5),
        })
    }
}

pub type LocalConnectorPressureState = ConfigWatchState<LocalConnectorPressurePolicy>;

pub fn start_pressure_reporter(
    state: AppState,
    client: ConfigClient,
    service_id: String,
    running_version: Option<String>,
) -> JoinHandle<()> {
    tokio::spawn(async move {
        loop {
            let policy = state.pressure.snapshot();
            let stats = state.relay.stats().await;
            let signal = pressure_signal_from_relay_stats(&stats, &policy);
            if let Err(error) = client
                .report_pressure(service_id.as_str(), running_version.as_deref(), &signal)
                .await
            {
                tracing::warn!(
                    error = error.as_str(),
                    "Local Connector failed to report local pressure signal"
                );
            }

            tokio::time::sleep(policy.report_interval).await;
            let snapshot = match client.refresh().await {
                Ok(Some(snapshot)) => snapshot,
                Ok(None) => continue,
                Err(error) => {
                    tracing::warn!(
                        error = error.as_str(),
                        "Local Connector pressure config refresh failed; keeping previous valid policy"
                    );
                    continue;
                }
            };
            let next = match LocalConnectorPressurePolicy::from_snapshot(&snapshot) {
                Ok(next) => next,
                Err(error) => {
                    tracing::warn!(
                        revision = snapshot.revision,
                        error = error.as_str(),
                        "Local Connector rejected invalid pressure config refresh"
                    );
                    continue;
                }
            };
            if state.pressure.update(next.clone()) {
                tracing::info!(
                    revision = snapshot.revision,
                    pressure_level = ?next.level,
                    pending_relay_elevated = next.pending_relay_elevated,
                    pending_relay_critical = next.pending_relay_critical,
                    report_interval_ms = next.report_interval.as_millis(),
                    "Local Connector applied pressure policy from configuration center"
                );
            }
        }
    })
}

fn pressure_signal_from_relay_stats(
    stats: &LocalConnectorRelayStats,
    policy: &LocalConnectorPressurePolicy,
) -> ServicePressureSignal {
    let level = if stats.pending_relay_requests >= policy.pending_relay_critical {
        PlatformPressureLevel::Critical
    } else if stats.pending_relay_requests >= policy.pending_relay_elevated {
        PlatformPressureLevel::Elevated
    } else {
        PlatformPressureLevel::Normal
    };
    ServicePressureSignal {
        level,
        reason: format!(
            "Local Connector pending_companion_requests={}",
            stats.pending_relay_requests
        ),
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
            service_name: "local-connector-service".to_string(),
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

    fn stats(pending_relay_requests: usize) -> LocalConnectorRelayStats {
        LocalConnectorRelayStats {
            active_device_sessions: 1,
            pending_relay_requests,
            max_pending_requests_per_device: 256,
            relay_signing_enabled: true,
        }
    }

    #[test]
    fn pending_relay_thresholds_map_to_elevated_and_critical() {
        let policy = LocalConnectorPressurePolicy::from_snapshot(&snapshot())
            .expect("valid pressure policy");
        assert_eq!(
            pressure_signal_from_relay_stats(&stats(999), &policy).level,
            PlatformPressureLevel::Normal
        );
        assert_eq!(
            pressure_signal_from_relay_stats(&stats(1_000), &policy).level,
            PlatformPressureLevel::Elevated
        );
        assert_eq!(
            pressure_signal_from_relay_stats(&stats(5_000), &policy).level,
            PlatformPressureLevel::Critical
        );
    }

    #[test]
    fn obsolete_report_interval_does_not_override_internal_policy() {
        let mut old = snapshot();
        old.values.insert(
            "local_connector.pressure.report_interval_ms".to_string(),
            json!(0),
        );
        let policy = LocalConnectorPressurePolicy::from_snapshot(&old).expect("pressure policy");
        assert_eq!(policy.report_interval, Duration::from_secs(5));
    }

    #[test]
    fn platform_pressure_level_is_required_and_strict() {
        let mut missing = snapshot();
        missing.values.remove(PLATFORM_PRESSURE_LEVEL_CONFIG_KEY);
        assert!(LocalConnectorPressurePolicy::from_snapshot(&missing).is_err());

        let mut invalid = snapshot();
        invalid.values.insert(
            PLATFORM_PRESSURE_LEVEL_CONFIG_KEY.to_string(),
            json!("overloaded"),
        );
        assert!(LocalConnectorPressurePolicy::from_snapshot(&invalid).is_err());
    }
}
