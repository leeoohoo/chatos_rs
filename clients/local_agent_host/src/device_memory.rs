// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use chatos_local_agent_host::{
    infrastructure::{DeviceSummaryWorker, PostgresClientStorage},
    ChildEnvironmentModelCredentialResolver, LocalMemoryRuntimeServices,
    LocalModelConfigSnapshotStore,
};
use std::sync::Arc;

pub(super) async fn assemble(
    storage: Arc<PostgresClientStorage>,
    owner: &str,
    source: &str,
    summary_model: Option<&str>,
) -> Result<(LocalMemoryRuntimeServices, Option<DeviceSummaryWorker>), String> {
    let snapshot = if let Some(id) = summary_model {
        let mut snapshot = match crate::non_empty_env("CHATOS_DEVICE_SUMMARY_REVISION") {
            Some(revision) => {
                storage
                    .get_model_config_snapshot(owner, id, &revision)
                    .await
            }
            None => storage.get_latest_model_config_snapshot(owner, id).await,
        }
        .map_err(|e| e.to_string())?
        .ok_or("local summary model has no provisioned snapshot")?;
        if !snapshot
            .credential_ref
            .starts_with("env:CHATOS_LOCAL_AGENT_MODEL_")
        {
            return Err("local summary model needs a native model credential".into());
        }
        if let Some(thinking) = crate::non_empty_env("CHATOS_DEVICE_SUMMARY_THINKING") {
            snapshot.thinking_level = Some(thinking);
        }
        Some(snapshot)
    } else {
        None
    };
    let db = storage
        .device_memory(owner, source)
        .await
        .map_err(|e| e.to_string())?
        .with_summary_enabled(snapshot.is_some());
    let worker = snapshot
        .map(|s| {
            DeviceSummaryWorker::new(
                db.clone(),
                s,
                Arc::new(ChildEnvironmentModelCredentialResolver),
            )
        })
        .transpose()?;
    let services = LocalMemoryRuntimeServices::on_device(storage, db)?;
    Ok((services, worker))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::parse_options;
    fn parse(extra: &[&str]) -> Result<crate::Options, String> {
        let base = [
            "--database",
            "test.db",
            "--owner-user-id",
            "u",
            "--stdio",
            "--memory-source-id",
            "chatos",
        ];
        parse_options(
            base.into_iter()
                .chain(extra.iter().copied())
                .map(str::to_string)
                .collect(),
        )
    }

    #[test]
    fn only_one_mode_no_secret_on_cli() {
        assert!(parse(&["--memory-local"])
            .unwrap()
            .memory
            .unwrap()
            .summary_model
            .is_none());
        assert!(parse(&["--memory-local", "--memory-base-url", "http://localhost"]).is_err());
        assert!(parse(&["--memory-local", "--api-key", "credential"]).is_err());
        assert!(parse(&[
            "--memory-base-url",
            "http://localhost",
            "--memory-summary-model",
            "x"
        ])
        .is_err());
        assert!(parse(&["--memory-local", "--memory-summary-model", "x"]).is_ok());
    }

    #[tokio::test]
    async fn local_mode_needs_neither_model_nor_login_and_is_durable() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("host.pgstore");
        let storage = Arc::new(PostgresClientStorage::connect_local(&path).await.unwrap());
        assert!(!storage.uses_device_memory("u").await.unwrap());
        assert!(assemble(storage.clone(), "u", "chatos", Some("absent"))
            .await
            .is_err());
        assert!(!storage.uses_device_memory("u").await.unwrap());
        let (services, worker) = assemble(storage.clone(), "u", "chatos", None)
            .await
            .unwrap();
        assert!(worker.is_none());
        assert_eq!(services.source_id, "chatos");
        drop(services);
        drop(storage);
        let reopened = PostgresClientStorage::connect_local(&path).await.unwrap();
        assert!(reopened.uses_device_memory("u").await.unwrap());
        assert!(reopened.device_memory("u", "other").await.is_err());
        assert!(!reopened.uses_device_memory("other").await.unwrap());
    }
}
