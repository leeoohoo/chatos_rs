use super::*;
use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, Ordering};
#[derive(Default)]
struct Vault {
    keys: Mutex<HashMap<(String, String), String>>,
    locked: AtomicBool,
}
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
            .keys
            .lock()
            .unwrap()
            .get(&(owner.into(), credential_id(id).into()))
            .cloned())
    }
    fn save_model_credential(&self, owner: &str, id: &str, key: &str) -> Result<(), String> {
        self.keys
            .lock()
            .unwrap()
            .insert((owner.into(), credential_id(id).into()), key.into());
        Ok(())
    }
    fn delete_model_credential(&self, owner: &str, id: &str) -> Result<(), String> {
        if self.locked.load(Ordering::Relaxed) {
            return Err("vault locked".into());
        }
        self.keys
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
    assert_eq!(vault.keys.lock().unwrap().len(), 1);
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
    assert!(vault.keys.lock().unwrap().is_empty());
    assert!(restored.settings().memory_summary_model_config_id.is_none());
    assert!(Catalog::open(&vault, "owner", path)
        .unwrap()
        .managed()
        .iter()
        .all(|m| !m.has_api_key));
}

#[test]
fn delete_preserves_provider_defaults_and_key_on_write_or_vault_failure() {
    let tmp = tempfile::tempdir().unwrap();
    let path = tmp.path().join("models.json");
    let vault = Vault::default();
    let mut catalog = Catalog::open(&vault, "owner", path.clone()).unwrap();
    let input = GatewayModelProviderMutation {
        name: "provider",
        base_url: "https://example.test/v1",
        api_key: Some("synthetic-key"),
        clear_api_key: false,
    };
    let id = catalog
        .save(
            None,
            &input,
            "chat_compatible",
            vec![Parameters {
                model: "demo".into(),
                reported_input_tokens: None,
                reported_max_output_tokens: None,
            }],
        )
        .unwrap()
        .id;
    let model = catalog.settings().memory_summary_model_config_id.unwrap();
    let check_original = |catalog: &Catalog<'_>| {
        assert_eq!(
            catalog.settings().memory_summary_model_config_id.as_ref(),
            Some(&model)
        );
        assert!(catalog.provider(&id).unwrap().has_api_key);
        assert_eq!(
            vault
                .load_model_credential("owner", &model)
                .unwrap()
                .as_deref(),
            input.api_key
        );
    };

    // An existing directory cannot be atomically replaced by a file.
    catalog.path = tmp.path().to_owned();
    assert!(catalog.delete(&id).is_err());
    check_original(&catalog);
    check_original(&Catalog::open(&vault, "owner", path.clone()).unwrap());

    catalog.path = path.clone();
    vault.locked.store(true, Ordering::Relaxed);
    assert_eq!(catalog.delete(&id).unwrap_err(), "vault locked");
    check_original(&catalog);
    check_original(&Catalog::open(&vault, "owner", path.clone()).unwrap());

    vault.locked.store(false, Ordering::Relaxed);
    catalog.delete(&id).unwrap();
    let reopened = Catalog::open(&vault, "owner", path).unwrap();
    assert!(reopened.providers().is_empty());
    assert!(reopened.settings().memory_summary_model_config_id.is_none());
    assert!(vault.keys.lock().unwrap().is_empty());
}
