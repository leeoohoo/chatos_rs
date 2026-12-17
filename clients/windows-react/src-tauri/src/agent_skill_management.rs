mod resources;
use resources::*;
#[cfg(test)]
mod tests;

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    fs,
    io::Read,
    path::{Path, PathBuf},
    sync::{Arc, Mutex, OnceLock},
};
use tauri::State;
use unicode_segmentation::UnicodeSegmentation;

use crate::{
    app_data_transaction::{ensure_owned_directory, replace_owned_file},
    authentication::AuthenticationManager,
    host_lifecycle::validate_owner,
};

const SKILL_CATALOG: &str =
    include_str!("../../../macos/Sources/ChatOSCore/AgentSkills/Catalog/ChatOSSkillCatalog.json");
const SKILL_EXAMPLES: &str = include_str!("../resources/agent-skill-examples.json");
const MAXIMUM_PAYLOAD_BYTES: u64 = 256 * 1_024 * 1_024;

#[derive(Clone)]
pub(crate) struct AgentSkillStore {
    file: PathBuf,
    payload: Arc<Mutex<OverridePayload>>,
}

#[derive(Clone, Debug, Default, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct OverridePayload {
    #[serde(default = "schema_version")]
    schema_version: u8,
    #[serde(default)]
    accounts: HashMap<String, AccountOverrides>,
}

#[derive(Clone, Debug, Default, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct AccountOverrides {
    #[serde(default)]
    professions: HashMap<String, ProfessionOverride>,
    #[serde(default)]
    project_types: HashMap<String, ProjectTypeOverride>,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct ProfessionOverride {
    label: String,
    description: String,
    skill_markdown: String,
    #[serde(rename = "labelEN", default)]
    label_en: Option<String>,
    #[serde(rename = "descriptionEN", default)]
    description_en: Option<String>,
    #[serde(rename = "skillMarkdownEN", default)]
    skill_markdown_en: Option<String>,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct ProjectTypeOverride {
    label: String,
    description: String,
    rule_markdown: String,
    #[serde(rename = "labelEN", default)]
    label_en: Option<String>,
    #[serde(rename = "descriptionEN", default)]
    description_en: Option<String>,
    #[serde(rename = "ruleMarkdownEN", default)]
    rule_markdown_en: Option<String>,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CatalogPayload {
    professions: Vec<CatalogProfession>,
    project_types: Vec<CatalogProjectType>,
}

#[derive(Clone, Debug, Deserialize)]
struct CatalogProfession {
    key: String,
    label: String,
    label_en: String,
    description: String,
    description_en: String,
    category_key: String,
    category_label: String,
    category_label_en: String,
    skill_markdown: String,
    skill_markdown_en: String,
}

#[derive(Clone, Debug, Deserialize)]
struct CatalogProjectType {
    key: String,
    label: String,
    label_en: String,
    description: String,
    description_en: String,
    category_key: String,
    category_label: String,
    category_label_en: String,
    rule_markdown: String,
    rule_markdown_en: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct ExampleCatalog {
    professions: HashMap<String, ExampleProfile>,
    project_types: HashMap<String, ExampleProfile>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct ExampleProfile {
    situation_zh: String,
    good_example_zh: String,
    evidence_zh: String,
    counterexample_zh: String,
    correction_zh: String,
    situation_en: String,
    good_example_en: String,
    evidence_en: String,
    counterexample_en: String,
    correction_en: String,
}

#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) enum AgentSkillKind {
    Profession,
    ProjectType,
}

#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct AgentSkillDefinition {
    kind: AgentSkillKind,
    key: String,
    label: String,
    label_en: String,
    description: String,
    description_en: String,
    category_key: String,
    category_label: String,
    category_label_en: String,
    markdown: String,
    markdown_en: String,
    customized: bool,
    skill_ref: String,
    skill_ref_en: String,
    instructions_sha256: String,
    instructions_sha256_en: String,
    resources: Vec<AgentSkillResource>,
    resources_en: Vec<AgentSkillResource>,
}

#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
pub(crate) struct AgentProfessionRuntimeSnapshot {
    pub(crate) key: String,
    pub(crate) label: String,
    pub(crate) skill_ref: String,
    pub(crate) instructions_sha256: String,
    pub(crate) markdown: String,
}

#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
struct AgentSkillResource {
    relative_path: String,
    title: String,
    summary: String,
    markdown: String,
    size_bytes: usize,
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct AgentSkillMutationInput {
    kind: AgentSkillKind,
    key: String,
    label: String,
    label_en: String,
    description: String,
    description_en: String,
    markdown: String,
    markdown_en: String,
}

fn schema_version() -> u8 {
    2
}

impl AgentSkillStore {
    pub(crate) fn new(file: PathBuf) -> Result<Self, String> {
        let payload = load_payload(&file)?;
        Ok(Self {
            file,
            payload: Arc::new(Mutex::new(payload)),
        })
    }

    pub(crate) fn from_runtime() -> Result<Self, String> {
        let file = dirs::data_local_dir()
            .ok_or_else(storage_error)?
            .join("com.chatos.windows")
            .join("connector")
            .join("AgentSkillOverrides.json");
        Self::new(file)
    }

    pub(crate) fn temporary_cleanup_root(&self) -> PathBuf {
        self.file
            .parent()
            .map(Path::to_path_buf)
            .unwrap_or_default()
    }

    fn catalog(&self, owner_user_id: &str) -> Result<Vec<AgentSkillDefinition>, String> {
        let catalog = catalog_payload()?;
        let payload = self.payload.lock().map_err(|_| storage_error())?;
        let account = payload.accounts.get(owner_user_id);
        Ok(merged_catalog(&catalog, account))
    }

    pub(crate) fn profession_runtime_snapshot(
        &self,
        owner_user_id: &str,
        profession_key: &str,
        context_language: &str,
    ) -> Result<AgentProfessionRuntimeSnapshot, String> {
        let definition = self
            .catalog(owner_user_id)?
            .into_iter()
            .find(|definition| {
                definition.kind == AgentSkillKind::Profession && definition.key == profession_key
            })
            .ok_or_else(|| "Agent 职业 Skill 不可用，请刷新后重试。".to_owned())?;
        match context_language {
            "zh-CN" => Ok(AgentProfessionRuntimeSnapshot {
                key: definition.key,
                label: definition.label,
                skill_ref: definition.skill_ref,
                instructions_sha256: definition.instructions_sha256,
                // The Host execution-context contract rejects leading/trailing
                // whitespace, while the shared macOS catalog intentionally
                // stores Markdown with a final newline.  The hash is already
                // computed from the trimmed content, so keep the runtime
                // payload consistent with that canonical representation.
                markdown: definition.markdown.trim().to_owned(),
            }),
            "en-US" => Ok(AgentProfessionRuntimeSnapshot {
                key: definition.key,
                label: definition.label_en,
                skill_ref: definition.skill_ref_en,
                instructions_sha256: definition.instructions_sha256_en,
                markdown: definition.markdown_en.trim().to_owned(),
            }),
            _ => Err("内部上下文语言无效。".into()),
        }
    }

    fn save(
        &self,
        owner_user_id: &str,
        input: AgentSkillMutationInput,
    ) -> Result<AgentSkillDefinition, String> {
        let catalog = catalog_payload()?;
        let base = catalog_item(&catalog, input.kind, input.key.trim())
            .ok_or_else(|| "Skill 标识无效，请刷新后重试。".to_owned())?;
        let label = validate_field(&input.label, "名称", 120)?;
        let label_en = validate_field(&input.label_en, "英文名称", 120)?;
        let description = validate_field(&input.description, "说明", 4_000)?;
        let description_en = validate_field(&input.description_en, "英文说明", 4_000)?;
        let markdown = validate_field(&input.markdown, "正文", 500_000)?;
        let markdown_en = validate_field(&input.markdown_en, "英文正文", 500_000)?;
        let mut payload = self.payload.lock().map_err(|_| storage_error())?;
        let mut next = payload.clone();
        next.schema_version = 2;
        let account = next.accounts.entry(owner_user_id.to_owned()).or_default();
        let saved = match input.kind {
            AgentSkillKind::Profession => {
                let value = ProfessionOverride {
                    label,
                    description,
                    skill_markdown: markdown,
                    label_en: Some(label_en),
                    description_en: Some(description_en),
                    skill_markdown_en: Some(markdown_en),
                };
                account.professions.insert(base.key.clone(), value.clone());
                apply_profession_override(base, Some(&value))
            }
            AgentSkillKind::ProjectType => {
                let value = ProjectTypeOverride {
                    label,
                    description,
                    rule_markdown: markdown,
                    label_en: Some(label_en),
                    description_en: Some(description_en),
                    rule_markdown_en: Some(markdown_en),
                };
                account
                    .project_types
                    .insert(base.key.clone(), value.clone());
                apply_project_type_override(base, Some(&value))
            }
        };
        persist_payload(&self.file, &next)?;
        *payload = next;
        Ok(saved)
    }

    fn reset(
        &self,
        owner_user_id: &str,
        kind: AgentSkillKind,
        key: &str,
    ) -> Result<AgentSkillDefinition, String> {
        let catalog = catalog_payload()?;
        let base = catalog_item(&catalog, kind, key.trim())
            .ok_or_else(|| "Skill 标识无效，请刷新后重试。".to_owned())?;
        let mut payload = self.payload.lock().map_err(|_| storage_error())?;
        let mut next = payload.clone();
        if let Some(account) = next.accounts.get_mut(owner_user_id) {
            match kind {
                AgentSkillKind::Profession => {
                    account.professions.remove(base.key.as_str());
                }
                AgentSkillKind::ProjectType => {
                    account.project_types.remove(base.key.as_str());
                }
            }
            if account.professions.is_empty() && account.project_types.is_empty() {
                next.accounts.remove(owner_user_id);
            }
        }
        persist_payload(&self.file, &next)?;
        *payload = next;
        Ok(base)
    }
}

#[tauri::command]
pub(crate) async fn load_agent_skill_catalog(
    owner_user_id: String,
    authentication: State<'_, AuthenticationManager>,
    store: State<'_, AgentSkillStore>,
) -> Result<Vec<AgentSkillDefinition>, String> {
    validate_owner(&owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&owner_user_id)
        .await?;
    let query_store = store.inner().clone();
    let owner = owner_user_id.clone();
    let catalog = tauri::async_runtime::spawn_blocking(move || query_store.catalog(&owner))
        .await
        .map_err(|_| "Skill 目录读取任务异常退出。".to_owned())??;
    authentication
        .require_session_generation(&owner_user_id, generation)
        .await?;
    Ok(catalog)
}

#[tauri::command]
pub(crate) async fn save_agent_skill_override(
    owner_user_id: String,
    input: AgentSkillMutationInput,
    authentication: State<'_, AuthenticationManager>,
    store: State<'_, AgentSkillStore>,
) -> Result<AgentSkillDefinition, String> {
    validate_owner(&owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&owner_user_id)
        .await?;
    authentication
        .require_session_generation(&owner_user_id, generation)
        .await?;
    let mutation_store = store.inner().clone();
    let owner = owner_user_id.clone();
    tauri::async_runtime::spawn_blocking(move || mutation_store.save(&owner, input))
        .await
        .map_err(|_| "Skill 保存任务异常退出。".to_owned())?
}

#[tauri::command]
pub(crate) async fn reset_agent_skill_override(
    owner_user_id: String,
    kind: AgentSkillKind,
    key: String,
    authentication: State<'_, AuthenticationManager>,
    store: State<'_, AgentSkillStore>,
) -> Result<AgentSkillDefinition, String> {
    validate_owner(&owner_user_id)?;
    let generation = authentication
        .session_generation_for_owner(&owner_user_id)
        .await?;
    authentication
        .require_session_generation(&owner_user_id, generation)
        .await?;
    let mutation_store = store.inner().clone();
    let owner = owner_user_id.clone();
    tauri::async_runtime::spawn_blocking(move || mutation_store.reset(&owner, kind, &key))
        .await
        .map_err(|_| "Skill 恢复任务异常退出。".to_owned())?
}

fn catalog_payload() -> Result<CatalogPayload, String> {
    serde_json::from_str(SKILL_CATALOG).map_err(|_| "Skill 内置目录不可用。".to_owned())
}

fn merged_catalog(
    catalog: &CatalogPayload,
    account: Option<&AccountOverrides>,
) -> Vec<AgentSkillDefinition> {
    catalog
        .professions
        .iter()
        .cloned()
        .map(AgentSkillDefinition::from)
        .map(|base| {
            let value = account.and_then(|account| account.professions.get(&base.key));
            apply_profession_override(base, value)
        })
        .chain(
            catalog
                .project_types
                .iter()
                .cloned()
                .map(AgentSkillDefinition::from)
                .map(|base| {
                    let value = account.and_then(|account| account.project_types.get(&base.key));
                    apply_project_type_override(base, value)
                }),
        )
        .collect()
}

fn catalog_item(
    catalog: &CatalogPayload,
    kind: AgentSkillKind,
    key: &str,
) -> Option<AgentSkillDefinition> {
    match kind {
        AgentSkillKind::Profession => catalog
            .professions
            .iter()
            .find(|value| value.key == key)
            .cloned()
            .map(Into::into),
        AgentSkillKind::ProjectType => catalog
            .project_types
            .iter()
            .find(|value| value.key == key)
            .cloned()
            .map(Into::into),
    }
}

fn apply_profession_override(
    mut base: AgentSkillDefinition,
    value: Option<&ProfessionOverride>,
) -> AgentSkillDefinition {
    if let Some(value) = value {
        base.label.clone_from(&value.label);
        base.description.clone_from(&value.description);
        base.markdown.clone_from(&value.skill_markdown);
        if let Some(value) = &value.label_en {
            base.label_en.clone_from(value);
        }
        if let Some(value) = &value.description_en {
            base.description_en.clone_from(value);
        }
        if let Some(value) = &value.skill_markdown_en {
            base.markdown_en.clone_from(value);
        }
        base.customized = true;
    }
    base.with_progressive_projection()
}

fn apply_project_type_override(
    mut base: AgentSkillDefinition,
    value: Option<&ProjectTypeOverride>,
) -> AgentSkillDefinition {
    if let Some(value) = value {
        base.label.clone_from(&value.label);
        base.description.clone_from(&value.description);
        base.markdown.clone_from(&value.rule_markdown);
        if let Some(value) = &value.label_en {
            base.label_en.clone_from(value);
        }
        if let Some(value) = &value.description_en {
            base.description_en.clone_from(value);
        }
        if let Some(value) = &value.rule_markdown_en {
            base.markdown_en.clone_from(value);
        }
        base.customized = true;
    }
    base.with_progressive_projection()
}

impl AgentSkillDefinition {
    fn with_progressive_projection(mut self) -> Self {
        self.instructions_sha256 = sha256(self.markdown.trim());
        self.instructions_sha256_en = sha256(self.markdown_en.trim());
        let kind = match self.kind {
            AgentSkillKind::Profession => "profession",
            AgentSkillKind::ProjectType => "project_type",
        };
        self.skill_ref = format!("AS-{kind}-{}-{}", self.key, &self.instructions_sha256[..12]);
        self.skill_ref_en = format!(
            "AS-{kind}-{}-{}",
            self.key,
            &self.instructions_sha256_en[..12]
        );
        self.resources = progressive_resources(
            self.kind,
            &self.key,
            &self.label,
            &self.description,
            &self.category_label,
            false,
        );
        self.resources_en = progressive_resources(
            self.kind,
            &self.key,
            &self.label_en,
            &self.description_en,
            &self.category_label_en,
            true,
        );
        self
    }
}

impl From<CatalogProfession> for AgentSkillDefinition {
    fn from(value: CatalogProfession) -> Self {
        Self {
            kind: AgentSkillKind::Profession,
            key: value.key,
            label: value.label,
            label_en: value.label_en,
            description: value.description,
            description_en: value.description_en,
            category_key: value.category_key,
            category_label: value.category_label,
            category_label_en: value.category_label_en,
            markdown: value.skill_markdown,
            markdown_en: value.skill_markdown_en,
            customized: false,
            skill_ref: String::new(),
            skill_ref_en: String::new(),
            instructions_sha256: String::new(),
            instructions_sha256_en: String::new(),
            resources: Vec::new(),
            resources_en: Vec::new(),
        }
        .with_progressive_projection()
    }
}

impl From<CatalogProjectType> for AgentSkillDefinition {
    fn from(value: CatalogProjectType) -> Self {
        Self {
            kind: AgentSkillKind::ProjectType,
            key: value.key,
            label: value.label,
            label_en: value.label_en,
            description: value.description,
            description_en: value.description_en,
            category_key: value.category_key,
            category_label: value.category_label,
            category_label_en: value.category_label_en,
            markdown: value.rule_markdown,
            markdown_en: value.rule_markdown_en,
            customized: false,
            skill_ref: String::new(),
            skill_ref_en: String::new(),
            instructions_sha256: String::new(),
            instructions_sha256_en: String::new(),
            resources: Vec::new(),
            resources_en: Vec::new(),
        }
        .with_progressive_projection()
    }
}

fn progressive_resources(
    kind: AgentSkillKind,
    key: &str,
    label: &str,
    description: &str,
    category: &str,
    english: bool,
) -> Vec<AgentSkillResource> {
    let values = if english {
        english_resources(label, description, category)
    } else {
        chinese_resources(label, description, category)
    };
    let mut resources: Vec<_> = values
        .into_iter()
        .map(|(relative_path, title, summary, markdown)| {
            let markdown = markdown.trim().to_owned();
            AgentSkillResource {
                relative_path: relative_path.to_owned(),
                title: title.to_owned(),
                summary: summary.to_owned(),
                size_bytes: markdown.len(),
                markdown,
            }
        })
        .collect();
    resources.push(worked_example_resource(kind, key, label, english));
    resources
}

fn validate_field(raw: &str, field: &str, maximum_length: usize) -> Result<String, String> {
    let value = raw.trim();
    if value.is_empty() || value.contains('\0') || value.graphemes(true).count() > maximum_length {
        return Err(format!("无效的 Skill 字段：{field}"));
    }
    Ok(value.to_owned())
}

fn load_payload(file: &Path) -> Result<OverridePayload, String> {
    let Some(metadata) = symlink_safe_metadata(file)? else {
        return Ok(OverridePayload {
            schema_version: 2,
            accounts: HashMap::new(),
        });
    };
    if !metadata.is_file() || metadata.len() > MAXIMUM_PAYLOAD_BYTES {
        return Err("Skill 配置不是普通文件或超过本地存储上限。".to_owned());
    }
    let mut bytes = Vec::with_capacity(metadata.len().min(MAXIMUM_PAYLOAD_BYTES) as usize + 1);
    fs::File::open(file)
        .and_then(|file| file.take(MAXIMUM_PAYLOAD_BYTES + 1).read_to_end(&mut bytes))
        .map_err(|_| storage_error())?;
    if bytes.len() as u64 > MAXIMUM_PAYLOAD_BYTES {
        return Err("Skill 配置超过本地存储上限。".to_owned());
    }
    let mut payload: OverridePayload =
        serde_json::from_slice(&bytes).map_err(|_| storage_error())?;
    if !(1..=2).contains(&payload.schema_version) {
        return Err("Skill 配置版本不受支持。".to_owned());
    }
    payload.schema_version = 2;
    Ok(payload)
}

fn persist_payload(file: &Path, payload: &OverridePayload) -> Result<(), String> {
    let parent = file.parent().ok_or_else(storage_error)?;
    ensure_owned_directory(parent).map_err(|_| storage_error())?;
    reject_symlink(parent)?;
    if symlink_safe_metadata(file)?.is_some() {
        reject_symlink(file)?;
    }
    let bytes = serde_json::to_vec_pretty(payload).map_err(|_| storage_error())?;
    if bytes.len() as u64 > MAXIMUM_PAYLOAD_BYTES {
        return Err("Skill 配置超过本地存储上限。".to_owned());
    }
    replace_owned_file(parent, file, ".agent-skill-overrides-", &bytes).map_err(|_| storage_error())
}

fn symlink_safe_metadata(path: &Path) -> Result<Option<fs::Metadata>, String> {
    match fs::symlink_metadata(path) {
        Ok(metadata) if metadata.file_type().is_symlink() => Err(storage_error()),
        Ok(metadata) => Ok(Some(metadata)),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(_) => Err(storage_error()),
    }
}

fn reject_symlink(path: &Path) -> Result<(), String> {
    if fs::symlink_metadata(path)
        .map_err(|_| storage_error())?
        .file_type()
        .is_symlink()
    {
        Err(storage_error())
    } else {
        Ok(())
    }
}

fn storage_error() -> String {
    "无法保存本地 Skill。".to_owned()
}
