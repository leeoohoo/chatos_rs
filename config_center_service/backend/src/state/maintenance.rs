// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

impl AppState {
    pub(super) async fn audit(
        &self,
        environment: Option<&str>,
        action: &str,
        user: &CurrentUser,
        release_id: Option<&str>,
        changed_keys: Vec<String>,
        detail: Option<Value>,
    ) -> Result<(), String> {
        self.store
            .insert_audit(&AuditEventRecord {
                id: Uuid::new_v4().to_string(),
                environment: environment.map(ToOwned::to_owned),
                action: action.to_string(),
                actor_user_id: user.user_id.clone(),
                actor_display_name: user.display_name.clone(),
                release_id: release_id.map(ToOwned::to_owned),
                changed_keys,
                detail,
                created_at: Utc::now().to_rfc3339(),
            })
            .await
    }

    pub async fn heartbeat(
        &self,
        instance: ServiceInstanceRecord,
    ) -> Result<ServiceInstanceRecord, String> {
        self.store.upsert_instance(&instance).await?;
        Ok(instance)
    }

    pub(super) async fn republish_active_releases_to_consul(
        &self,
        definitions: &[ConfigDefinitionRecord],
        maintenance_action: &str,
    ) -> Result<(), String> {
        for active in self.store.list_active_releases().await? {
            let Some(release) = self.store.get_release(active.release_id.as_str()).await? else {
                continue;
            };
            if let Err(err) = self
                .publish_consul(
                    active.environment.as_str(),
                    active.revision,
                    definitions,
                    &release.values,
                )
                .await
            {
                if self.config.consul_required {
                    return Err(err);
                }
                tracing::warn!(
                    environment = active.environment.as_str(),
                    maintenance_action,
                    error = err.as_str(),
                    "failed to republish Consul after configuration maintenance"
                );
            }
        }
        Ok(())
    }
}

fn managed_key(key: &str) -> bool {
    !is_retired_config_key(key) && !USER_PREFERENCE_CONFIG_KEYS.contains(&key)
}

impl AppState {
    /// Rebuild all revisions from the same catalog used by new publications. An old
    /// rollback and a fresh installation must project the same policy keys.
    pub(super) async fn reconcile_catalog(&self) -> Result<(), String> {
        let definitions = self.store.list_definitions().await?;
        let mut releases = BTreeMap::new();
        for mut release in self.store.list_all_releases().await? {
            let before = (release.values.len(), release.changed_keys.len());
            release.values.retain(|key, _| managed_key(key));
            release.changed_keys.retain(|key| managed_key(key));
            let mut changed = before != (release.values.len(), release.changed_keys.len());
            for definition in &definitions {
                if !POLICIES.contains_key(definition.key.as_str()) {
                    continue;
                }
                if let std::collections::btree_map::Entry::Vacant(entry) =
                    release.values.entry(definition.key.clone())
                {
                    entry.insert(definition.default_value.clone());
                    changed = true;
                }
            }
            if changed {
                self.store.save_release(&release).await?;
            }
            releases.insert((release.environment, release.revision), release.values);
        }
        for snapshot in self.store.list_all_snapshots().await? {
            let values = releases
                .get(&(snapshot.environment.clone(), snapshot.revision))
                .ok_or_else(|| {
                    format!(
                        "Missing release for {}/{} revision {}",
                        snapshot.environment, snapshot.service_name, snapshot.revision
                    )
                })?;
            let mut rebuilt = build_snapshot(
                &snapshot.environment,
                &snapshot.service_name,
                snapshot.revision,
                &definitions,
                values,
            )?;
            if rebuilt.values != snapshot.values
                || rebuilt.env != snapshot.env
                || rebuilt.checksum != snapshot.checksum
            {
                rebuilt.generated_at = snapshot.generated_at;
                self.store.save_snapshot(&rebuilt).await?;
            }
        }
        for mut draft in self.store.list_drafts().await? {
            let previous_len = draft.changes.len();
            draft.changes.retain(|key, _| managed_key(key));
            if draft.changes.len() == previous_len {
                continue;
            }
            if draft.changes.is_empty() {
                self.store.delete_draft(&draft.environment).await?;
            } else {
                draft.validation_status = "pending".to_string();
                draft.validation_errors.clear();
                draft.updated_at = Utc::now().to_rfc3339();
                self.store.save_draft(&draft).await?;
            }
        }
        for mut event in self.store.list_all_audit().await? {
            let previous_len = event.changed_keys.len();
            event.changed_keys.retain(|key| managed_key(key));
            if event.changed_keys.len() != previous_len {
                self.store.save_audit(&event).await?;
            }
        }
        self.republish_active_releases_to_consul(&definitions, "reconcile managed policies")
            .await?;
        for active in self.store.list_active_releases().await? {
            for service_name in RETIRED_CONFIG_SERVICES {
                if let Err(err) = self
                    .delete_consul_service_config(&active.environment, service_name)
                    .await
                {
                    if self.config.consul_required {
                        return Err(err);
                    }
                    tracing::warn!(
                        service_name,
                        error = err.as_str(),
                        "failed to remove retired service configuration from Consul"
                    );
                }
            }
        }
        Ok(())
    }
}
