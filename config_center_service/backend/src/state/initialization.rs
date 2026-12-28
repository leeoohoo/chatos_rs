// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

impl AppState {
    pub async fn new(config: AppConfig) -> Result<Self, String> {
        let postgres_config = chatos_postgres::PostgresConfig::from_env(
            config.database_url.clone(),
            "configuration-center",
            "CONFIG_CENTER",
        )
        .map_err(|err| err.to_string())?;
        let pool = chatos_postgres::connect(&postgres_config)
            .await
            .map_err(|err| format!("connect configuration center PostgreSQL failed: {err}"))?;
        let store = AppStore::new(pool);
        store.initialize().await?;
        verify_migration(&store).await?;
        store
            .delete_definitions(&MOVED_KEYS.iter().copied().collect::<Vec<_>>())
            .await?;
        store
            .delete_definitions(USER_PREFERENCE_CONFIG_KEYS)
            .await?;
        store.delete_definitions(RETIRED_CONFIG_KEYS).await?;
        store
            .delete_definitions_by_prefixes(RETIRED_CONFIG_KEY_PREFIXES)
            .await?;
        store
            .delete_snapshots_for_services(RETIRED_CONFIG_SERVICES)
            .await?;
        store
            .delete_instances_for_services(RETIRED_CONFIG_SERVICES)
            .await?;
        for definition in builtin_definitions() {
            store.upsert_definition(&definition).await?;
        }
        let http = build_http_client(HttpClientTimeouts::new(config.user_service_request_timeout))
            .map_err(|err| format!("build configuration center HTTP client failed: {err}"))?;
        let state = Self {
            http,
            config,
            store,
        };
        state
            .ensure_initial_release(state.config.default_environment.as_str())
            .await?;
        state.reconcile_catalog().await?;
        Ok(state)
    }

    pub(crate) fn http_client(&self) -> &reqwest::Client {
        &self.http
    }

    pub async fn ensure_initial_release(&self, environment: &str) -> Result<(), String> {
        if self.store.get_active(environment).await?.is_some() {
            return Ok(());
        }
        let values = self.default_values().await?;
        self.publish_values(
            environment,
            values,
            &system_user(),
            "Initialize configuration catalog defaults",
            Vec::new(),
        )
        .await
        .map(|_| ())
    }

    pub async fn create_custom_definition(
        &self,
        input: CustomDefinitionRequest,
        user: &CurrentUser,
    ) -> Result<ConfigDefinitionRecord, String> {
        let key = input.key.trim().to_ascii_lowercase();
        if key.is_empty()
            || key.len() > 160
            || !key.bytes().all(|byte| {
                byte.is_ascii_lowercase()
                    || byte.is_ascii_digit()
                    || matches!(byte, b'.' | b'_' | b'-')
            })
        {
            return Err(
                "Custom key must use lowercase letters, digits, dots, underscores or dashes"
                    .to_string(),
            );
        }
        if !key.starts_with("developer.") || key == "developer." {
            return Err("Custom settings must use the developer. namespace".into());
        }
        if !input.env_aliases.is_empty() {
            return Err("Custom configuration cannot set service environment variables".into());
        }
        if is_retired_config_key(&key)
            || input
                .service_name
                .as_deref()
                .is_some_and(|name| RETIRED_CONFIG_SERVICES.contains(&name.trim()))
        {
            return Err("This configuration key or target service has been retired".to_string());
        }
        if USER_PREFERENCE_CONFIG_KEYS.contains(&key.as_str()) {
            return Err("This key is reserved for Chat OS user preferences".to_string());
        }
        if !matches!(
            input.value_type.as_str(),
            "string" | "integer" | "boolean" | "duration_ms" | "bytes" | "enum" | "json"
        ) {
            return Err("Unsupported custom value type".to_string());
        }
        if !matches!(
            input.reload_mode.as_str(),
            "hot_reload" | "next_request" | "next_run" | "restart_required"
        ) {
            return Err("Unsupported reload mode".to_string());
        }
        if input.scope != "shared"
            && input
                .service_name
                .as_deref()
                .map(str::trim)
                .filter(|value| !value.is_empty())
                .is_none()
        {
            return Err("Service-scoped custom configuration requires service_name".to_string());
        }
        let now = Utc::now().to_rfc3339();
        let definition = ConfigDefinitionRecord {
            id: key.clone(),
            key: key.clone(),
            display_name: input.display_name.trim().to_string(),
            description: input.description.unwrap_or_default().trim().to_string(),
            category: input
                .category
                .unwrap_or_else(|| "Developer".to_string())
                .trim()
                .to_string(),
            scope: input.scope,
            service_name: input
                .service_name
                .map(|value| value.trim().to_string())
                .filter(|value| !value.is_empty()),
            value_type: input.value_type,
            default_value: input.default_value.clone(),
            nullable: false,
            min: input.min,
            max: input.max,
            enum_options: input.enum_options,
            sensitivity: "public".to_string(),
            reload_mode: input.reload_mode,
            criticality: "normal".to_string(),
            env_aliases: Vec::new(),
            owner_team: "platform".to_string(),
            ui_order: 10_000,
            deprecated: false,
            created_at: now.clone(),
            updated_at: now,
        };
        let mut errors = Vec::new();
        validate_definition(&definition, &definition.default_value, &mut errors);
        if !errors.is_empty() {
            return Err(errors.join("; "));
        }
        self.store.upsert_definition(&definition).await?;
        let mut changes = self
            .store
            .get_draft(input.environment.as_str())
            .await?
            .map(|draft| draft.changes)
            .unwrap_or_default();
        changes.insert(key.clone(), input.default_value);
        self.save_draft(input.environment.as_str(), changes, user)
            .await?;
        self.audit(
            Some(input.environment.as_str()),
            "catalog.custom_created",
            user,
            None,
            vec![key],
            None,
        )
        .await?;
        Ok(definition)
    }
}

// A removed deployment value may be the only copy of a live credential. Verify the
// handoff before mutating definitions, drafts, snapshots or the active release.
async fn verify_migration(store: &AppStore) -> Result<(), String> {
    for draft in store.list_drafts().await? {
        if draft
            .changes
            .keys()
            .any(|key| MOVED_KEYS.contains(key.as_str()))
        {
            return Err(format!(
                "Resolve the pending deployment settings in the {} draft before upgrading",
                draft.environment
            ));
        }
    }
    let migrated = std::env::var("CONFIG_CENTER_MIGRATED_RELEASE_IDS").unwrap_or_default();
    for active in store.list_active_releases().await? {
        if migrated.split(',').any(|id| id.trim() == active.release_id) {
            continue;
        }
        let release = store
            .get_release(&active.release_id)
            .await?
            .ok_or_else(|| "Missing active configuration release".to_string())?;
        if release
            .values
            .iter()
            .any(|(key, value)| !value.is_null() && MOVED_KEYS.contains(key.as_str()))
        {
            return Err(format!(
                "Deployment settings for {} revision {} require export via scripts/migrate-config-sources.py before upgrading",
                active.environment, active.revision
            ));
        }
    }
    Ok(())
}
