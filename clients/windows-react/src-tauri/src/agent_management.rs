mod projection;
pub(crate) use projection::*;
mod avatar;
pub(crate) use avatar::*;
mod validation;
use validation::*;
#[cfg(test)]
mod tests;

use rusqlite::{params, Connection, OpenFlags, OptionalExtension, TransactionBehavior};
use serde::{Deserialize, Serialize};
use std::{
    io::Cursor,
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
};
use tauri::{http, State};

use crate::{
    agent_professions::PROFESSION_KEYS,
    authentication::{AuthenticationManager, GatewayModelConfig},
    connector_storage,
    host_lifecycle::validate_owner,
    media_studio::MediaStudioManager,
};

const DATABASE_FILENAME: &str = "AgentGroupChat.sqlite3";
const MAXIMUM_AVATAR_BYTES: i64 = 512 * 1_024;
const STAFF_HIRE: &str = "agent.staff.hire";
const STAFF_TERMINATE: &str = "agent.staff.terminate";
const LOCAL_PROJECT_LIST: &str = "local.project.list";
const LEGACY_PROJECT_STEWARD: &str = "builtin.project-steward";
const SKILL_CATALOG: &str =
    include_str!("../../../macos/Sources/ChatOSCore/AgentSkills/Catalog/ChatOSSkillCatalog.json");
const MODEL_REASONING_CAPABILITIES: &str = include_str!(
    "../../../macos/Sources/ChatOSModelCapabilities/Resources/ModelReasoningCapabilities.json"
);
const DEFAULT_AGENT_ROLE_PROMPT: &str =
    include_str!("../../../macos/Sources/ChatOSCore/Resources/AgentPrompt.Agent.DefaultRole.md");

const SCHEMA: &str = r#"
PRAGMA journal_mode = WAL;
PRAGMA foreign_keys = ON;
CREATE TABLE IF NOT EXISTS local_agent_profiles (
    owner_user_id TEXT NOT NULL,
    id TEXT NOT NULL,
    name TEXT NOT NULL,
    description TEXT NOT NULL,
    role_prompt TEXT NOT NULL,
    model_config_id TEXT NOT NULL,
    thinking_level TEXT,
    profession_key TEXT NOT NULL DEFAULT 'general_member',
    default_plugin_ids_json TEXT NOT NULL,
    default_skill_ids_json TEXT NOT NULL,
    heartbeat_enabled INTEGER NOT NULL DEFAULT 0 CHECK(heartbeat_enabled IN (0, 1)),
    heartbeat_interval_seconds INTEGER NOT NULL DEFAULT 900
        CHECK(heartbeat_interval_seconds BETWEEN 60 AND 86400),
    heartbeat_prompt TEXT NOT NULL DEFAULT '',
    last_heartbeat_at_unix_ms INTEGER,
    next_heartbeat_at_unix_ms INTEGER,
    avatar_data BLOB,
    status TEXT NOT NULL CHECK(status IN ('active', 'archived')),
    created_at_unix_ms INTEGER NOT NULL,
    updated_at_unix_ms INTEGER NOT NULL,
    PRIMARY KEY(owner_user_id, id)
);
"#;

const PROFILE_COLUMNS: &str = r#"
id, name, description, role_prompt, model_config_id, thinking_level,
profession_key, default_plugin_ids_json, default_skill_ids_json,
heartbeat_enabled, heartbeat_interval_seconds, heartbeat_prompt,
last_heartbeat_at_unix_ms, next_heartbeat_at_unix_ms,
length(avatar_data), created_at_unix_ms, updated_at_unix_ms
"#;

#[derive(Clone)]
pub(crate) struct AgentProfileStore {
    database: PathBuf,
    preview_session: Arc<Mutex<Option<AgentAvatarPreviewSession>>>,
}

#[derive(Clone)]
struct AgentAvatarPreviewSession {
    owner_user_id: String,
    authentication_generation: u64,
    token: String,
}

#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct AgentProfileSummary {
    id: String,
    name: String,
    description: String,
    model_config_id: String,
    thinking_level: Option<String>,
    profession_key: String,
    heartbeat_enabled: bool,
    heartbeat_interval_seconds: i64,
    last_heartbeat_at_unix_ms: Option<i64>,
    next_heartbeat_at_unix_ms: Option<i64>,
    can_manage_staff: bool,
    can_access_local_projects: bool,
    has_avatar: bool,
    avatar_preview_url: Option<String>,
    created_at_unix_ms: i64,
    updated_at_unix_ms: i64,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct AgentProfileEditorCatalog {
    models: Vec<AgentModelOption>,
    professions: Vec<AgentProfessionOption>,
    default_role_prompt: String,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct AgentProfileEditorData {
    profile: AgentProfileSummary,
    role_prompt: String,
    heartbeat_prompt: String,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct AgentModelOption {
    id: String,
    display_name: String,
    model_name: String,
    provider: String,
    default_thinking_level: Option<String>,
    supports_reasoning: bool,
    thinking_levels: Vec<String>,
}

#[derive(Deserialize)]
struct ModelReasoningCapability {
    model: String,
    levels: Vec<String>,
}

#[derive(Deserialize)]
struct ModelReasoningCatalog {
    models: Vec<ModelReasoningCapability>,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct AgentProfessionOption {
    key: String,
    label: String,
    description: String,
    #[serde(rename(deserialize = "category_key", serialize = "categoryKey"))]
    category_key: String,
    #[serde(rename(deserialize = "category_label", serialize = "categoryLabel"))]
    category_label: String,
}

#[derive(Deserialize)]
struct SkillCatalogPayload {
    professions: Vec<AgentProfessionOption>,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase", deny_unknown_fields)]
enum AgentAvatarMutationInput {
    Preserve,
    Remove,
    Staged {
        presentation_id: String,
        reference_id: String,
    },
    History {
        record_id: String,
        content_token: String,
    },
}

enum ResolvedAgentAvatar {
    Preserve,
    Remove,
    Replace(Vec<u8>),
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct AgentProfileMutationInput {
    agent_id: Option<String>,
    expected_updated_at_unix_ms: Option<i64>,
    name: String,
    description: String,
    role_prompt: String,
    model_config_id: String,
    thinking_level: Option<String>,
    profession_key: String,
    can_manage_staff: bool,
    can_access_local_projects: bool,
    heartbeat_enabled: bool,
    heartbeat_interval_seconds: i64,
    heartbeat_prompt: String,
    avatar: AgentAvatarMutationInput,
}

impl AgentProfileStore {
    pub(crate) fn new(app_data_directory: PathBuf) -> Result<Self, String> {
        let connector = confined_connector_directory(&app_data_directory)?;
        let database = connector.join(DATABASE_FILENAME);
        reject_link_or_non_file(&database)?;
        let mut connection = open_database(&database, false)?;
        connection
            .execute_batch(SCHEMA)
            .map_err(|_| store_error())?;
        connector_storage::agent_migrations::profiles(&mut connection)
            .map_err(|_| store_error())?;
        Ok(Self {
            database,
            preview_session: Arc::new(Mutex::new(None)),
        })
    }

    pub(crate) fn from_runtime() -> Result<Self, String> {
        let app_data_directory = dirs::data_local_dir()
            .ok_or_else(store_error)?
            .join("com.chatos.windows");
        Self::new(app_data_directory)
    }

    fn activate_preview_session(
        &self,
        owner_user_id: &str,
        authentication_generation: u64,
    ) -> Result<String, String> {
        let mut session = self.preview_session.lock().map_err(|_| store_error())?;
        if let Some(active) = session.as_ref() {
            if active.owner_user_id == owner_user_id
                && active.authentication_generation == authentication_generation
            {
                return Ok(active.token.clone());
            }
        }
        let token = uuid::Uuid::new_v4().to_string().to_lowercase();
        *session = Some(AgentAvatarPreviewSession {
            owner_user_id: owner_user_id.to_owned(),
            authentication_generation,
            token: token.clone(),
        });
        Ok(token)
    }

    fn present_profile(
        &self,
        mut profile: AgentProfileSummary,
        session_token: &str,
    ) -> AgentProfileSummary {
        if profile.has_avatar {
            profile.avatar_preview_url = Some(agent_avatar_preview_url(
                session_token,
                &profile.id,
                profile.updated_at_unix_ms,
            ));
        }
        profile
    }

    pub(crate) fn reset(&self) {
        if let Ok(mut session) = self.preview_session.lock() {
            *session = None;
        }
    }

    fn protocol_response(&self, request: http::Request<Vec<u8>>) -> http::Response<Vec<u8>> {
        match self.protocol_body(request.uri().path()) {
            Ok(body) => http::Response::builder()
                .status(http::StatusCode::OK)
                .header(http::header::CONTENT_TYPE, "image/png")
                .header("X-Content-Type-Options", "nosniff")
                .header("Cache-Control", "no-store")
                .body(body)
                .expect("valid Agent avatar response"),
            Err(status) => http::Response::builder()
                .status(status)
                .header(http::header::CONTENT_TYPE, "text/plain; charset=utf-8")
                .header("Cache-Control", "no-store")
                .body(b"Agent avatar unavailable".to_vec())
                .expect("valid Agent avatar error response"),
        }
    }

    fn protocol_body(&self, path: &str) -> Result<Vec<u8>, http::StatusCode> {
        let parts = path.trim_start_matches('/').split('/').collect::<Vec<_>>();
        if parts.len() != 3 || uuid::Uuid::parse_str(parts[0]).is_err() {
            return Err(http::StatusCode::BAD_REQUEST);
        }
        validate_agent_identifier(parts[1]).map_err(|_| http::StatusCode::BAD_REQUEST)?;
        let expected_revision = parts[2]
            .parse::<i64>()
            .ok()
            .filter(|value| *value >= 0)
            .ok_or(http::StatusCode::BAD_REQUEST)?;
        let owner_user_id = {
            let session = self
                .preview_session
                .lock()
                .map_err(|_| http::StatusCode::SERVICE_UNAVAILABLE)?;
            let active = session.as_ref().ok_or(http::StatusCode::UNAUTHORIZED)?;
            if active.token != parts[0] {
                return Err(http::StatusCode::UNAUTHORIZED);
            }
            active.owner_user_id.clone()
        };
        reject_link_or_non_file(&self.database)
            .map_err(|_| http::StatusCode::SERVICE_UNAVAILABLE)?;
        let connection = open_database(&self.database, true)
            .map_err(|_| http::StatusCode::SERVICE_UNAVAILABLE)?;
        let bytes: Vec<u8> = connection
            .query_row(
                "SELECT avatar_data FROM local_agent_profiles WHERE owner_user_id = ?1 AND id = ?2 AND status = 'active' AND updated_at_unix_ms = ?3 AND avatar_data IS NOT NULL",
                params![owner_user_id, parts[1], expected_revision],
                |row| row.get(0),
            )
            .map_err(|_| http::StatusCode::NOT_FOUND)?;
        validate_avatar_png(&bytes).map_err(|_| http::StatusCode::NOT_FOUND)?;
        Ok(bytes)
    }

    fn list_active(&self, owner_user_id: &str) -> Result<Vec<AgentProfileSummary>, String> {
        reject_link_or_non_file(&self.database)?;
        let connection = open_database(&self.database, true)?;
        let mut statement = connection
            .prepare(
                r#"
                SELECT id, name, description, role_prompt, model_config_id, thinking_level,
                       profession_key, default_plugin_ids_json, default_skill_ids_json,
                       heartbeat_enabled, heartbeat_interval_seconds, heartbeat_prompt,
                       last_heartbeat_at_unix_ms, next_heartbeat_at_unix_ms,
                       length(avatar_data), created_at_unix_ms, updated_at_unix_ms
                FROM local_agent_profiles
                WHERE owner_user_id = ?1 AND status = 'active'
                ORDER BY name, id
                "#,
            )
            .map_err(|_| store_error())?;
        let rows = statement
            .query_map(params![owner_user_id], map_profile)
            .map_err(|_| store_error())?;
        let mut profiles = Vec::new();
        for row in rows {
            profiles.push(row.map_err(|_| store_error())?);
        }
        Ok(profiles)
    }

    fn save(
        &self,
        owner_user_id: &str,
        input: AgentProfileMutationInput,
        avatar: ResolvedAgentAvatar,
    ) -> Result<AgentProfileSummary, String> {
        validate_mutation_input(&input)?;
        reject_link_or_non_file(&self.database)?;
        let mut connection = open_database(&self.database, false)?;
        let transaction = connection
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .map_err(|_| store_error())?;
        let wall_clock_now = chrono::Utc::now().timestamp_millis().max(0);
        let profile_id;
        if let Some(agent_id) = input.agent_id.as_deref() {
            validate_agent_identifier(agent_id).map_err(|_| invalid_input())?;
            let expected = input
                .expected_updated_at_unix_ms
                .filter(|value| *value >= 0)
                .ok_or_else(invalid_input)?;
            let now = wall_clock_now.max(expected.saturating_add(1));
            let existing: Option<(String, bool, i64, Option<i64>)> = transaction
                .query_row(
                    "SELECT default_skill_ids_json, heartbeat_enabled, heartbeat_interval_seconds, next_heartbeat_at_unix_ms FROM local_agent_profiles WHERE owner_user_id = ?1 AND id = ?2 AND status = 'active' AND updated_at_unix_ms = ?3",
                    params![owner_user_id, agent_id, expected],
                    |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?)),
                )
                .optional()
                .map_err(|_| store_error())?;
            let Some((skill_json, previous_enabled, previous_interval, previous_next)) = existing
            else {
                return Err("Agent 状态已经变化，请刷新后重试。".into());
            };
            let skills = normalized_permissions(
                parse_identifiers(skill_json).map_err(|_| store_error())?,
                input.can_manage_staff,
                input.can_access_local_projects,
            );
            let next_heartbeat = next_heartbeat_at(
                input.heartbeat_enabled,
                input.heartbeat_interval_seconds,
                previous_enabled,
                previous_interval,
                previous_next,
                now,
            );
            let (avatar_changed, avatar_data) = resolved_avatar_parameters(avatar);
            let changed = transaction
                .execute(
                    r#"
                UPDATE local_agent_profiles
                SET name = ?1, description = ?2, role_prompt = ?3, model_config_id = ?4,
                    thinking_level = ?5, profession_key = ?6,
                    default_skill_ids_json = ?7, heartbeat_enabled = ?8,
                    heartbeat_interval_seconds = ?9, heartbeat_prompt = ?10,
                    next_heartbeat_at_unix_ms = ?11,
                    avatar_data = CASE WHEN ?12 = 0 THEN avatar_data ELSE ?13 END,
                    updated_at_unix_ms = ?14
                WHERE owner_user_id = ?15 AND id = ?16 AND status = 'active'
                  AND updated_at_unix_ms = ?17
                "#,
                    params![
                        input.name.trim(),
                        input.description.trim(),
                        input.role_prompt.trim(),
                        input.model_config_id.trim(),
                        normalized_optional(input.thinking_level.as_deref()),
                        input.profession_key,
                        serde_json::to_string(&skills).map_err(|_| store_error())?,
                        input.heartbeat_enabled,
                        input.heartbeat_interval_seconds,
                        input.heartbeat_prompt.trim(),
                        next_heartbeat,
                        avatar_changed,
                        avatar_data,
                        now,
                        owner_user_id,
                        agent_id,
                        expected,
                    ],
                )
                .map_err(|_| store_error())?;
            if changed != 1 {
                return Err("Agent 状态已经变化，请刷新后重试。".into());
            }
            profile_id = agent_id.to_owned();
        } else {
            if input.expected_updated_at_unix_ms.is_some() {
                return Err(invalid_input());
            }
            profile_id = uuid::Uuid::new_v4().to_string().to_lowercase();
            let now = wall_clock_now;
            let skills = normalized_permissions(
                Vec::new(),
                input.can_manage_staff,
                input.can_access_local_projects,
            );
            let next_heartbeat = next_heartbeat_at(
                input.heartbeat_enabled,
                input.heartbeat_interval_seconds,
                false,
                input.heartbeat_interval_seconds,
                None,
                now,
            );
            let (_, avatar_data) = resolved_avatar_parameters(avatar);
            transaction
                .execute(
                    r#"
                INSERT INTO local_agent_profiles (
                    owner_user_id, id, name, description, role_prompt, model_config_id,
                    thinking_level, profession_key, default_plugin_ids_json, default_skill_ids_json,
                    heartbeat_enabled, heartbeat_interval_seconds, heartbeat_prompt,
                    last_heartbeat_at_unix_ms, next_heartbeat_at_unix_ms, avatar_data,
                    status, created_at_unix_ms, updated_at_unix_ms
                ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, '[]', ?9, ?10, ?11, ?12,
                          NULL, ?13, ?14, 'active', ?15, ?15)
                "#,
                    params![
                        owner_user_id,
                        profile_id,
                        input.name.trim(),
                        input.description.trim(),
                        input.role_prompt.trim(),
                        input.model_config_id.trim(),
                        normalized_optional(input.thinking_level.as_deref()),
                        input.profession_key,
                        serde_json::to_string(&skills).map_err(|_| store_error())?,
                        input.heartbeat_enabled,
                        input.heartbeat_interval_seconds,
                        input.heartbeat_prompt.trim(),
                        next_heartbeat,
                        avatar_data,
                        now,
                    ],
                )
                .map_err(|_| store_error())?;
        }
        transaction.commit().map_err(|_| store_error())?;
        self.load_active(owner_user_id, &profile_id)
    }

    fn load_active(
        &self,
        owner_user_id: &str,
        agent_id: &str,
    ) -> Result<AgentProfileSummary, String> {
        let connection = open_database(&self.database, true)?;
        connection.query_row(
            &format!("SELECT {PROFILE_COLUMNS} FROM local_agent_profiles WHERE owner_user_id = ?1 AND id = ?2 AND status = 'active'"),
            params![owner_user_id, agent_id],
            map_profile,
        ).map_err(|_| store_error())
    }

    fn load_editor(
        &self,
        owner_user_id: &str,
        agent_id: &str,
    ) -> Result<AgentProfileEditorData, String> {
        validate_agent_identifier(agent_id).map_err(|_| invalid_input())?;
        reject_link_or_non_file(&self.database)?;
        let connection = open_database(&self.database, true)?;
        connection
            .query_row(
                &format!("SELECT {PROFILE_COLUMNS} FROM local_agent_profiles WHERE owner_user_id = ?1 AND id = ?2 AND status = 'active'"),
                params![owner_user_id, agent_id],
                |row| {
                    let role_prompt: String = row.get(3)?;
                    let heartbeat_prompt: String = row.get(11)?;
                    validate_text(&role_prompt, 32_000, false)?;
                    validate_text(&heartbeat_prompt, 8_000, true)?;
                    Ok(AgentProfileEditorData {
                        profile: map_profile(row)?,
                        role_prompt,
                        heartbeat_prompt,
                    })
                },
            )
            .map_err(|_| store_error())
    }

    #[cfg(test)]
    fn database(&self) -> &Path {
        &self.database
    }
}

#[tauri::command]
pub(crate) async fn list_agent_profiles(
    owner_user_id: String,
    authentication: State<'_, AuthenticationManager>,
    store: State<'_, AgentProfileStore>,
) -> Result<Vec<AgentProfileSummary>, String> {
    validate_owner(&owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&owner_user_id)
        .await?;
    let store = store.inner().clone();
    let query_store = store.clone();
    let owner = owner_user_id.clone();
    let profiles = tauri::async_runtime::spawn_blocking(move || query_store.list_active(&owner))
        .await
        .map_err(|_| "Agent 管理读取任务异常退出。".to_owned())??;
    authentication
        .require_session_generation(&owner_user_id, generation)
        .await?;
    let preview_session = store.activate_preview_session(&owner_user_id, generation)?;
    Ok(profiles
        .into_iter()
        .map(|profile| store.present_profile(profile, &preview_session))
        .collect())
}

#[tauri::command]
pub(crate) async fn load_agent_profile_editor_catalog(
    owner_user_id: String,
    authentication: State<'_, AuthenticationManager>,
) -> Result<AgentProfileEditorCatalog, String> {
    validate_owner(&owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&owner_user_id)
        .await?;
    let mut models: Vec<_> = authentication
        .model_catalog_for_owner(&owner_user_id)
        .await
        .map_err(|error| error.message)?
        .into_iter()
        .filter(|model| model.enabled && model.has_api_key)
        .map(|model| {
            let mut option = model_option_from_gateway(&model);
            if option.supports_reasoning
                && !option.thinking_levels.iter().any(|level| level == "auto")
            {
                option.thinking_levels.insert(0, "auto".into());
            }
            option
        })
        .collect();
    models.sort_by(|left, right| {
        left.display_name
            .to_lowercase()
            .cmp(&right.display_name.to_lowercase())
            .then_with(|| left.id.cmp(&right.id))
    });
    authentication
        .require_session_generation(&owner_user_id, generation)
        .await?;
    let payload: SkillCatalogPayload =
        serde_json::from_str(SKILL_CATALOG).map_err(|_| "Agent 职业目录不可用。".to_owned())?;
    if payload.professions.len() != PROFESSION_KEYS.len() {
        return Err("Agent 职业目录不可用。".into());
    }
    Ok(AgentProfileEditorCatalog {
        models,
        professions: payload.professions,
        default_role_prompt: DEFAULT_AGENT_ROLE_PROMPT.trim().to_owned(),
    })
}
