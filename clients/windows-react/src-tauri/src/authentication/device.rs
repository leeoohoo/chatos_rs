//! Device model metadata and settings. The serializable types have no secret field.
use super::{
    runtime_api_base_url, ApiError, CredentialStore, GatewayManagedModelConfig as Model,
    GatewayModelConfig, GatewayModelConfigMutation, GatewayModelProvider,
    GatewayModelProviderMutation, GatewayModelSettings, GatewayModelSettingsMutation,
};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    path::{Path, PathBuf},
    sync::Mutex,
};

static CATALOG_LOCK: Mutex<()> = Mutex::new(());

// Existing profiles and clean installs always use device storage.
pub(crate) const fn enabled() -> bool {
    true
}

fn directory() -> Result<PathBuf, String> {
    let root = dirs::data_local_dir().ok_or("本机模型目录不可用。")?;
    Ok(root
        .join("ChatOS")
        .join("DeviceModels")
        .join(digest(&runtime_api_base_url())))
}
fn digest(value: &str) -> String {
    format!("{:x}", Sha256::digest(value.as_bytes()))
}
fn atomic_write(path: &Path, data: &impl Serialize) -> Result<(), String> {
    let dir = path.parent().ok_or("本机模型目录不可用。")?;
    std::fs::create_dir_all(dir).map_err(|_| "无法创建本机模型目录。")?;
    let mut file = tempfile::NamedTempFile::new_in(dir).map_err(|_| "无法写入本机模型配置。")?;
    serde_json::to_writer(file.as_file_mut(), data).map_err(|_| "无法编码本机模型配置。")?;
    file.as_file()
        .sync_all()
        .map_err(|_| "无法保存本机模型配置。")?;
    file.persist(path).map_err(|_| "无法替换本机模型配置。")?;
    Ok(())
}

use chatos_ai_runtime::device_models::{self, DeviceModel as Parameters};
use chatos_service_runtime::model_transport::{ModelTransport, WireProtocol};
use chatos_service_runtime::model_workload::ModelWorkload;

pub(super) fn credential_id(id: &str) -> &str {
    if id.starts_with("device-") && id.len() == 136 && id.as_bytes()[71] == b'.' {
        &id[..71]
    } else {
        id
    }
}

pub(super) async fn discover(
    auth: &super::AuthenticationManager,
    owner: &str,
    id: Option<&str>,
    input: &GatewayModelProviderMutation<'_>,
    refresh: bool,
) -> Result<GatewayModelProvider, ApiError> {
    let generation = auth
        .session_generation_for_owner(owner)
        .await
        .map_err(error)?;
    let credentials = auth.credentials.as_ref();
    let (revision, protocol, key, existing) = access(credentials, owner, |catalog| {
        let mut protocol = device_models::connection("auto", input.base_url)?;
        let mut key = input.api_key.map(str::to_owned);
        let mut existing = vec![];
        if let Some(id) = id {
            let previous = catalog.provider(id)?;
            if previous.base_url.as_deref() == Some(input.base_url) {
                protocol = previous.provider;
            } else if key.is_none() {
                return Err("更换地址时请重新输入 API Key。".into());
            }
            if refresh && key.is_none() && previous.has_api_key {
                let key_id = provider_key(id, &protocol, input.base_url);
                key = credentials.load_model_credential(owner, &key_id)?;
            }
            existing = catalog
                .data
                .entries
                .iter()
                .filter(|e| e.model.source_provider_id.as_deref() == Some(id))
                .map(|e| e.limits.clone())
                .collect();
        }
        Ok((catalog.data.revision, protocol, key, existing))
    })?;
    let models = if input.clear_api_key || (!refresh && id.is_some() && key.is_none()) {
        existing
    } else {
        let key = key.ok_or_else(|| error("请填写 API Key。".into()))?;
        device_models::discover(&protocol, input.base_url, &key)
            .await
            .map_err(|_| error("无法直接读取模型列表，请检查地址和密钥。原配置已保留。".into()))?
    };
    auth.require_session_generation(owner, generation)
        .await
        .map_err(error)?;
    access(credentials, owner, |catalog| {
        if revision != catalog.data.revision {
            return Err("本机连接已改变，请重新刷新。".into());
        }
        catalog.save(id, input, &protocol, models)
    })
}

#[derive(Serialize, Deserialize)]
struct Entry {
    model: Model,
    limits: Parameters,
}
fn provider_key(id: &str, provider: &str, base: &str) -> String {
    format!("device-{}", digest(&[id, provider, base].join("\0")))
}
fn reference(provider_id: &str, provider: &str, base: &str, model: &str) -> String {
    format!(
        "{}.{}",
        provider_key(provider_id, provider, base),
        digest(model)
    )
}
impl Entry {
    fn provider(&self) -> GatewayModelProvider {
        let m = &self.model;
        GatewayModelProvider {
            owner_user_id: m.owner_user_id.clone(),
            id: m.source_provider_id.clone().unwrap_or_default(),
            name: m.name.clone(),
            provider: m.provider.clone(),
            prompt_vendor: m.prompt_vendor.clone(),
            base_url: m.base_url.clone(),
            has_api_key: m.has_api_key,
            enabled: Some(m.enabled),
            supports_images: Some(m.supports_images),
            supports_reasoning: Some(m.supports_reasoning),
            supports_responses: Some(m.supports_responses),
            last_sync_status: None,
            last_sync_error: None,
            imported_model_count: Some(1),
        }
    }
    fn config(&self, api_key: Option<String>) -> GatewayModelConfig {
        let m = &self.model;
        // Host IPC uses zero for absent metadata. Never synthesize a model limit.
        let window = self.limits.reported_input_tokens.unwrap_or_default();
        let provider = device_models::inference_connection(
            &m.provider,
            m.base_url.as_deref().unwrap_or_default(),
        );
        GatewayModelConfig {
            id: m.id.clone(),
            owner_user_id: m.owner_user_id.clone(),
            name: format!("{} · {}", m.name, m.model),
            provider: provider.into(),
            prompt_vendor: m.prompt_vendor.clone(),
            model: m.model.clone(),
            api_key,
            base_url: m.base_url.clone(),
            task_thinking_level: m.task_thinking_level.clone(),
            temperature: m.temperature,
            max_output_tokens: m.max_output_tokens.or_else(|| {
                (provider == "anthropic_messages")
                    .then_some(self.limits.reported_max_output_tokens)
                    .flatten()
            }),
            model_capability_revision: Some(format!("device-v2-{window}")),
            context_window_tokens: Some(window),
            output_reserve_tokens: Some(0),
            protocol_overhead_estimator_id: Some("responses-json-v1".into()),
            tokenizer_id: None,
            responses_compaction_threshold: None,
            enabled: m.enabled,
            task_enabled: Some(m.enabled),
            has_api_key: m.has_api_key,
            supports_images: m.supports_images,
            supports_reasoning: m.supports_reasoning,
            supports_responses: ModelTransport::resolve(provider).protocol
                == WireProtocol::Responses,
        }
    }
}

#[derive(Serialize, Deserialize, Default)]
struct Data {
    revision: u64,
    entries: Vec<Entry>,
    settings: GatewayModelSettings,
}

pub(super) struct Catalog<'a> {
    owner: &'a str,
    path: PathBuf,
    credentials: &'a dyn CredentialStore,
    data: Data,
}

pub(super) fn error(message: String) -> ApiError {
    ApiError {
        message,
        unauthorized: false,
    }
}
pub(super) fn access<T>(
    credentials: &dyn CredentialStore,
    owner: &str,
    action: impl FnOnce(&mut Catalog<'_>) -> Result<T, String>,
) -> Result<T, ApiError> {
    let _guard = CATALOG_LOCK
        .lock()
        .map_err(|_| error("本机模型目录不可用。".into()))?;
    let path = directory()
        .map_err(error)?
        .join(format!("{}.json", digest(owner)));
    let mut catalog = Catalog::open(credentials, owner, path).map_err(error)?;
    action(&mut catalog).map_err(error)
}

impl<'a> Catalog<'a> {
    fn open(
        credentials: &'a dyn CredentialStore,
        owner: &'a str,
        path: PathBuf,
    ) -> Result<Self, String> {
        let mut data: Data = match std::fs::read(&path) {
            Ok(bytes) => serde_json::from_slice(&bytes).map_err(|_| "本机模型目录格式无效。")?,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Data::default(),
            Err(_) => return Err("无法打开本机模型目录。".into()),
        };
        let mut available = std::collections::HashMap::new();
        for item in &mut data.entries {
            let m = &mut item.model;
            // Legacy provider-level flags must not strip image parts or hide reasoning.
            m.supports_images = true;
            m.supports_reasoning = true;
            let base = m.base_url.as_deref().ok_or("缺少本机模型地址。")?;
            device_models::endpoint(base)?;
            if item.limits.reported_input_tokens.is_some_and(|n| n <= 0)
                || item
                    .limits
                    .reported_max_output_tokens
                    .is_some_and(|n| n <= 0)
            {
                return Err("模型目录损坏，请刷新。".into());
            }
            let id = m
                .source_provider_id
                .as_deref()
                .ok_or("本机模型缺少连接。")?;
            if m.owner_user_id != owner
                || m.model != item.limits.model
                || m.id != reference(id, &m.provider, base, &m.model)
            {
                return Err("本机模型与凭据不匹配。".into());
            }
            let key = credential_id(&m.id).to_owned();
            if !available.contains_key(&key) {
                available.insert(
                    key.clone(),
                    credentials.load_model_credential(owner, &key)?.is_some(),
                );
            }
            m.has_api_key &= available[&key];
        }
        Ok(Self {
            path,
            owner,
            credentials,
            data,
        })
    }

    fn persist(&mut self) -> Result<(), String> {
        if !self.data.entries.iter().any(|e| {
            e.model.enabled
                && e.model.has_api_key
                && ModelWorkload::for_model(&e.model.model) == ModelWorkload::Chat
                && Some(&e.model.id) == self.data.settings.memory_summary_model_config_id.as_ref()
        }) {
            self.data.settings.memory_summary_model_config_id = None;
            self.data.settings.memory_summary_thinking_level = None;
        }
        self.data.revision = self.data.revision.wrapping_add(1);
        atomic_write(&self.path, &self.data)
    }

    pub(super) fn settings(&self) -> GatewayModelSettings {
        self.data.settings.clone()
    }
    pub(super) fn providers(&self) -> Vec<GatewayModelProvider> {
        let mut items: Vec<GatewayModelProvider> = Vec::new();
        for entry in &self.data.entries {
            let provider = entry.provider();
            if let Some(m) = items.iter_mut().find(|m| m.id == provider.id) {
                *m.imported_model_count.get_or_insert(0) += 1;
            } else {
                items.push(provider)
            }
        }
        items
    }
    pub(super) fn managed(&self) -> Vec<Model> {
        self.data.entries.iter().map(|e| e.model.clone()).collect()
    }
    pub(super) fn provider(&self, id: &str) -> Result<GatewayModelProvider, String> {
        self.providers()
            .into_iter()
            .find(|v| v.id == id)
            .ok_or_else(|| "本机连接不存在。".into())
    }
    pub(super) fn models(
        &self,
        refs: Option<&[String]>,
    ) -> Result<Vec<GatewayModelConfig>, String> {
        let Some(ids) = refs else {
            return Ok(self.data.entries.iter().map(|e| e.config(None)).collect());
        };
        let mut keys = std::collections::HashMap::new();
        ids.iter()
            .map(|id| {
                let entry = self
                    .data
                    .entries
                    .iter()
                    .find(|e| &e.model.id == id && e.model.enabled && e.model.has_api_key)
                    .ok_or("本机模型不可用。")?;
                let key = credential_id(id);
                if !keys.contains_key(key) {
                    keys.insert(
                        key,
                        self.credentials.load_model_credential(self.owner, key)?,
                    );
                }
                Ok(entry.config(keys[key].clone()))
            })
            .collect()
    }

    fn save(
        &mut self,
        id: Option<&str>,
        input: &GatewayModelProviderMutation<'_>,
        protocol: &str,
        models: Vec<Parameters>,
    ) -> Result<GatewayModelProvider, String> {
        if models.is_empty() {
            return Err("供应商未返回可用模型。".into());
        }
        let first_chat = !self
            .data
            .entries
            .iter()
            .any(|entry| ModelWorkload::for_model(&entry.model.model) == ModelWorkload::Chat);
        let old = id.map(|id| self.provider(id)).transpose()?;
        let provider_id = id
            .map(str::to_owned)
            .unwrap_or_else(|| uuid::Uuid::new_v4().to_string());
        let key_id = provider_key(&provider_id, protocol, input.base_url);
        let old_id = old.as_ref().map(|m| {
            provider_key(
                &m.id,
                &m.provider,
                m.base_url.as_deref().unwrap_or_default(),
            )
        });
        if old_id.as_ref() != Some(&key_id) && input.api_key.is_none()
            || input.clear_api_key && input.api_key.is_some()
        {
            return Err("更换地址时请重新输入 API Key。".into());
        }
        let original = self
            .credentials
            .load_model_credential(self.owner, &key_id)?;
        let previous = old.as_ref().filter(|_| old_id.as_ref() == Some(&key_id));
        let prompt_vendor = chatos_plugin_management_sdk::normalize_agent_prompt_vendor(
            previous.and_then(|item| item.prompt_vendor.as_deref()),
            protocol,
        )
        .map(|vendor| vendor.to_string());
        let mut refreshed = Vec::new();
        for limits in models {
            let model_id = reference(&provider_id, protocol, input.base_url, &limits.model);
            let retained = self
                .data
                .entries
                .iter()
                .find(|e| e.model.id == model_id)
                .map(|e| &e.model);
            let model = Model {
                id: model_id,
                owner_user_id: self.owner.into(),
                source_provider_id: Some(provider_id.clone()),
                name: input.name.into(),
                provider: protocol.into(),
                prompt_vendor: prompt_vendor.clone(),
                model: limits.model.clone(),
                base_url: Some(input.base_url.into()),
                task_thinking_level: retained.and_then(|m| m.task_thinking_level.clone()),
                temperature: retained.and_then(|m| m.temperature),
                max_output_tokens: retained.and_then(|m| m.max_output_tokens),
                enabled: old.as_ref().and_then(|item| item.enabled).unwrap_or(true),
                has_api_key: !input.clear_api_key
                    && (original.is_some() || input.api_key.is_some()),
                supports_images: true,
                supports_reasoning: true,
                supports_responses: ModelTransport::resolve(protocol).protocol
                    == WireProtocol::Responses,
            };
            refreshed.push(Entry { model, limits });
        }
        if first_chat {
            self.data.settings.memory_summary_model_config_id = refreshed
                .iter()
                .find(|entry| ModelWorkload::for_model(&entry.model.model) == ModelWorkload::Chat)
                .map(|entry| entry.model.id.clone());
        }
        let pos = self
            .data
            .entries
            .iter()
            .position(|e| e.model.source_provider_id.as_deref() == id)
            .unwrap_or(self.data.entries.len());
        self.data
            .entries
            .retain(|e| e.model.source_provider_id.as_deref() != id);
        self.data.entries.splice(pos..pos, refreshed);
        if let Some(key) = input.api_key {
            self.credentials
                .save_model_credential(self.owner, &key_id, key)?
        }
        if let Err(err) = self.persist() {
            if input.api_key.is_some() {
                if let Some(key) = original {
                    self.credentials
                        .save_model_credential(self.owner, &key_id, &key)?
                } else {
                    self.credentials
                        .delete_model_credential(self.owner, &key_id)?
                }
            }
            return Err(err);
        }
        if let Some(old) = old_id.filter(|old| *old != key_id || input.clear_api_key) {
            self.credentials.delete_model_credential(self.owner, &old)?
        }
        self.provider(&provider_id)
    }
    pub(super) fn delete(&mut self, id: &str) -> Result<(), String> {
        let old = self.provider(id)?;
        let key = provider_key(
            id,
            &old.provider,
            old.base_url.as_deref().unwrap_or_default(),
        );
        self.credentials.delete_model_credential(self.owner, &key)?;
        self.data
            .entries
            .retain(|e| e.model.source_provider_id.as_deref() != Some(id));
        self.persist()
    }
    pub(super) fn configure(
        &mut self,
        input: &GatewayModelSettingsMutation<'_>,
    ) -> Result<GatewayModelSettings, String> {
        self.data.settings = GatewayModelSettings {
            model_request_max_retries: Some(input.model_request_max_retries),
            memory_summary_model_config_id: input.memory_summary_model_config_id.map(str::to_owned),
            memory_summary_thinking_level: input.memory_summary_thinking_level.map(str::to_owned),
        };
        self.persist()?;
        Ok(self.settings())
    }
    pub(super) fn update(
        &mut self,
        id: &str,
        input: &GatewayModelConfigMutation<'_>,
    ) -> Result<Model, String> {
        let entry = self
            .data
            .entries
            .iter_mut()
            .find(|e| e.model.id == id)
            .ok_or("本机模型不存在。")?;
        if input.max_output_tokens.is_some_and(|v| v <= 0) {
            return Err("指定的输出上限必须是正整数。".into());
        }
        let m = &mut entry.model;
        m.temperature = input.temperature;
        m.task_thinking_level = input.task_thinking_level.map(str::to_owned);
        m.max_output_tokens = input.max_output_tokens;
        let result = m.clone();
        self.persist()?;
        Ok(result)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;
    #[derive(Default)]
    struct Vault(Mutex<HashMap<(String, String), String>>);
    impl CredentialStore for Vault {
        fn load_access_token(&self) -> Result<Option<String>, String> {
            panic!("unexpected server token read")
        }
        fn save_access_token(&self, _: &str) -> Result<(), String> {
            panic!("unexpected server token write")
        }
        fn delete_access_token(&self) -> Result<(), String> {
            panic!("unexpected server token removal")
        }
        fn load_model_credential(&self, owner: &str, id: &str) -> Result<Option<String>, String> {
            Ok(self
                .0
                .lock()
                .unwrap()
                .get(&(owner.into(), credential_id(id).into()))
                .cloned())
        }
        fn save_model_credential(&self, owner: &str, id: &str, key: &str) -> Result<(), String> {
            self.0
                .lock()
                .unwrap()
                .insert((owner.into(), credential_id(id).into()), key.into());
            Ok(())
        }
        fn delete_model_credential(&self, owner: &str, id: &str) -> Result<(), String> {
            self.0
                .lock()
                .unwrap()
                .remove(&(owner.into(), credential_id(id).into()));
            Ok(())
        }
    }

    #[test]
    fn device_memory_is_unconditional() {
        assert!(enabled());
    }

    #[test]
    fn one_credential_many_models_and_no_server_secret_or_endpoint_reuse() {
        let tmp = tempfile::tempdir().unwrap();
        let path = tmp.path().join("models.json");
        let vault = Vault::default();
        let mut input = GatewayModelProviderMutation {
            name: "provider",
            base_url: "https://example.test/v1",
            api_key: Some("synthetic-key"),
            clear_api_key: false,
        };
        let models = ["gpt-image-2", "MiniMax-H3", "gpt-6-luna", "gpt-6.1-sol"]
            .map(|name| Parameters {
                model: name.into(),
                reported_input_tokens: (name == "gpt-6.1-sol").then_some(32_768),
                reported_max_output_tokens: Some(4096),
            })
            .to_vec();
        let mut catalog = Catalog::open(&vault, "owner", path.clone()).unwrap();
        let id = catalog
            .save(None, &input, "chat_compatible", models.clone())
            .unwrap()
            .id;
        assert!(!std::fs::read_to_string(&path)
            .unwrap()
            .contains("synthetic-key"));
        assert_eq!(vault.0.lock().unwrap().len(), 1);
        let mut restored = Catalog::open(&vault, "owner", path.clone()).unwrap();
        let options = restored.models(None).unwrap();
        assert!(options.iter().all(|m| m.api_key.is_none()));
        assert_eq!(options.len(), 4);
        assert!(options.iter().all(|o| o.max_output_tokens.is_none()));
        assert_eq!(options[2].context_window_tokens, Some(0));
        assert_eq!(options[2].output_reserve_tokens, Some(0));
        assert_eq!(options[3].context_window_tokens, Some(32_768));
        assert_eq!(options[3].output_reserve_tokens, Some(0));
        assert!(options
            .iter()
            .all(|m| m.supports_images && m.supports_reasoning && m.enabled));
        assert!(options.iter().all(|m| m.provider == "auto_responses"));
        assert!(options.iter().all(|m| m.task_thinking_level.is_none()));
        assert_eq!(
            restored.settings().memory_summary_model_config_id.as_ref(),
            Some(&options[2].id)
        );
        assert_eq!(
            restored.provider(&id).unwrap().imported_model_count,
            Some(4)
        );
        assert!(restored
            .models(Some(&[options[0].id.clone(), options[1].id.clone()]))
            .unwrap()
            .iter()
            .all(|m| m.api_key.as_deref() == Some("synthetic-key")));
        assert!(Catalog::open(&vault, "different", path.clone()).is_err());
        input.api_key = None;
        input.base_url = "https://another.example/v1";
        assert!(restored
            .save(Some(&id), &input, "chat_compatible", models.clone())
            .is_err());
        input.base_url = "https://example.test/v1";
        input.clear_api_key = true;
        restored
            .save(Some(&id), &input, "chat_compatible", models)
            .unwrap();
        assert!(vault.0.lock().unwrap().is_empty());
        assert!(restored.settings().memory_summary_model_config_id.is_none());
        assert!(Catalog::open(&vault, "owner", path)
            .unwrap()
            .managed()
            .iter()
            .all(|m| !m.has_api_key));
    }
}
