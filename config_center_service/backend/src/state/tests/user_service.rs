// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

#[test]
fn user_service_smtp_backfill_adds_all_service_defaults() {
    let definitions = builtin_definitions();
    let defaults = user_service_smtp_default_values(&definitions);
    let mut values = BTreeMap::new();

    let changed_keys = ensure_user_service_smtp_values(&mut values, &defaults);

    assert_eq!(defaults.len(), 6);
    for key in defaults.keys() {
        assert!(
            values.contains_key(key),
            "missing User Service SMTP config key {key}"
        );
    }
    assert_eq!(
        values.get(USER_SERVICE_SMTP_HOST_CONFIG_KEY),
        Some(&Value::Null)
    );
    assert_eq!(
        values.get(USER_SERVICE_SMTP_PORT_CONFIG_KEY),
        Some(&json!(587))
    );
    assert_eq!(
        values.get(USER_SERVICE_SMTP_USERNAME_CONFIG_KEY),
        Some(&Value::Null)
    );
    assert_eq!(
        values.get(USER_SERVICE_SMTP_PASSWORD_CONFIG_KEY),
        Some(&Value::Null)
    );
    assert_eq!(
        values.get(USER_SERVICE_EMAIL_FROM_CONFIG_KEY),
        Some(&Value::Null)
    );
    assert_eq!(
        values.get(USER_SERVICE_EMAIL_FROM_NAME_CONFIG_KEY),
        Some(&json!("Chat OS"))
    );
    assert!(changed_keys.contains(&USER_SERVICE_SMTP_HOST_CONFIG_KEY.to_string()));
    assert!(changed_keys.contains(&USER_SERVICE_SMTP_PORT_CONFIG_KEY.to_string()));
    assert!(changed_keys.contains(&USER_SERVICE_SMTP_USERNAME_CONFIG_KEY.to_string()));
    assert!(changed_keys.contains(&USER_SERVICE_SMTP_PASSWORD_CONFIG_KEY.to_string()));
    assert!(changed_keys.contains(&USER_SERVICE_EMAIL_FROM_CONFIG_KEY.to_string()));
    assert!(changed_keys.contains(&USER_SERVICE_EMAIL_FROM_NAME_CONFIG_KEY.to_string()));
}

#[test]
fn user_service_runtime_backfill_adds_all_service_defaults() {
    let definitions = builtin_definitions();
    let defaults = user_service_runtime_default_values(&definitions);
    let mut values = BTreeMap::new();

    let changed_keys = ensure_user_service_runtime_values(&mut values, &defaults);

    assert_eq!(defaults.len(), USER_SERVICE_RUNTIME_CONFIG_KEYS.len());
    for key in defaults.keys() {
        assert!(
            values.contains_key(key),
            "missing User Service runtime config key {key}"
        );
    }
    assert_eq!(
        values.get(USER_SERVICE_PORT_CONFIG_KEY),
        Some(&json!(39190))
    );
    assert_eq!(
        values.get(USER_SERVICE_INTERNAL_MTLS_PORT_CONFIG_KEY),
        Some(&json!(39192))
    );
    assert_eq!(
        values.get(USER_SERVICE_HARNESS_PROVISIONING_ENABLED_CONFIG_KEY),
        Some(&json!(true))
    );
    assert_eq!(
        values.get(USER_SERVICE_HARNESS_BASE_URL_CONFIG_KEY),
        Some(&json!("http://harness:3000"))
    );
    assert_eq!(
        values.get(USER_SERVICE_SUPER_ADMIN_USERNAME_CONFIG_KEY),
        Some(&json!("admin"))
    );
    assert_eq!(
        values.get(USER_SERVICE_SUPER_ADMIN_DISPLAY_NAME_CONFIG_KEY),
        Some(&json!("System Admin"))
    );
    assert_eq!(
        values.get(USER_SERVICE_ALLOW_EMPTY_DATABASE_ADMIN_CREATION_CONFIG_KEY),
        Some(&json!(false))
    );
    assert_eq!(
        values.get(USER_SERVICE_JWT_ISSUER_CONFIG_KEY),
        Some(&json!("user_service"))
    );
    assert_eq!(
        values.get(USER_SERVICE_USER_ACCESS_TTL_SECONDS_CONFIG_KEY),
        Some(&json!(43_200))
    );
    assert_eq!(
        values.get(USER_SERVICE_REGISTER_CODE_TTL_SECONDS_CONFIG_KEY),
        Some(&json!(600))
    );
    assert!(
        changed_keys.contains(&USER_SERVICE_DOWNSTREAM_REQUEST_TIMEOUT_MS_CONFIG_KEY.to_string())
    );
    assert!(
        changed_keys.contains(&USER_SERVICE_HARNESS_PROVISIONING_ENABLED_CONFIG_KEY.to_string())
    );
    assert!(changed_keys.contains(&USER_SERVICE_HARNESS_BASE_URL_CONFIG_KEY.to_string()));
    assert!(changed_keys.contains(&USER_SERVICE_SUPER_ADMIN_PASSWORD_CONFIG_KEY.to_string()));
    assert!(changed_keys
        .contains(&USER_SERVICE_ALLOW_EMPTY_DATABASE_ADMIN_CREATION_CONFIG_KEY.to_string()));
    assert!(changed_keys.contains(&USER_SERVICE_LOGIN_LOCKOUT_SECONDS_CONFIG_KEY.to_string()));
}

#[test]
fn user_service_runtime_snapshot_projects_service_configuration() {
    let definitions = builtin_definitions();
    let values = BTreeMap::from([
        (USER_SERVICE_PORT_CONFIG_KEY.to_string(), json!(39190)),
        (
            USER_SERVICE_INTERNAL_MTLS_PORT_CONFIG_KEY.to_string(),
            json!(39192),
        ),
        (
            USER_SERVICE_DOWNSTREAM_REQUEST_TIMEOUT_MS_CONFIG_KEY.to_string(),
            json!(5_000),
        ),
        (
            USER_SERVICE_JWT_ISSUER_CONFIG_KEY.to_string(),
            json!("user_service"),
        ),
        (
            USER_SERVICE_USER_AUDIENCE_CONFIG_KEY.to_string(),
            json!("user_service"),
        ),
        (
            USER_SERVICE_USER_ACCESS_TTL_SECONDS_CONFIG_KEY.to_string(),
            json!(43_200),
        ),
        (
            USER_SERVICE_SUPER_ADMIN_USERNAME_CONFIG_KEY.to_string(),
            json!("admin"),
        ),
        (
            USER_SERVICE_SUPER_ADMIN_PASSWORD_CONFIG_KEY.to_string(),
            json!("admin123456"),
        ),
        (
            USER_SERVICE_SUPER_ADMIN_DISPLAY_NAME_CONFIG_KEY.to_string(),
            json!("System Admin"),
        ),
        (
            USER_SERVICE_ALLOW_EMPTY_DATABASE_ADMIN_CREATION_CONFIG_KEY.to_string(),
            json!(false),
        ),
        (
            USER_SERVICE_REGISTER_CODE_TTL_SECONDS_CONFIG_KEY.to_string(),
            json!(600),
        ),
        (
            USER_SERVICE_REGISTER_CODE_RESEND_SECONDS_CONFIG_KEY.to_string(),
            json!(60),
        ),
        (
            USER_SERVICE_REGISTER_CODE_HOURLY_LIMIT_CONFIG_KEY.to_string(),
            json!(5),
        ),
        (
            USER_SERVICE_REGISTER_CODE_MAX_ATTEMPTS_CONFIG_KEY.to_string(),
            json!(5),
        ),
        (
            USER_SERVICE_LOGIN_MAX_FAILED_ATTEMPTS_CONFIG_KEY.to_string(),
            json!(5),
        ),
        (
            USER_SERVICE_LOGIN_FAILURE_WINDOW_SECONDS_CONFIG_KEY.to_string(),
            json!(300),
        ),
        (
            USER_SERVICE_LOGIN_LOCKOUT_SECONDS_CONFIG_KEY.to_string(),
            json!(300),
        ),
        (
            USER_SERVICE_HARNESS_PROVISIONING_ENABLED_CONFIG_KEY.to_string(),
            json!(true),
        ),
        (
            USER_SERVICE_HARNESS_BASE_URL_CONFIG_KEY.to_string(),
            Value::Null,
        ),
        (
            USER_SERVICE_HARNESS_SYNTHETIC_EMAIL_DOMAIN_CONFIG_KEY.to_string(),
            json!("chatos.local"),
        ),
        (
            USER_SERVICE_HARNESS_SPACE_PREFIX_CONFIG_KEY.to_string(),
            json!("u-"),
        ),
        (
            USER_SERVICE_HARNESS_REQUEST_TIMEOUT_MS_CONFIG_KEY.to_string(),
            json!(5_000),
        ),
        (
            USER_SERVICE_HARNESS_PROJECT_PAT_PREFIX_CONFIG_KEY.to_string(),
            json!("chatos-project-import"),
        ),
    ]);

    let snapshot = build_snapshot("local", "user-service", 1, &definitions, &values)
        .expect("User Service runtime snapshot");

    assert_eq!(
        snapshot.env.get("USER_SERVICE_PORT"),
        Some(&"39190".to_string())
    );
    assert_eq!(
        snapshot.env.get("USER_SERVICE_INTERNAL_MTLS_PORT"),
        Some(&"39192".to_string())
    );
    assert_eq!(
        snapshot
            .env
            .get("USER_SERVICE_DOWNSTREAM_REQUEST_TIMEOUT_MS"),
        Some(&"5000".to_string())
    );
    assert_eq!(
        snapshot.env.get("USER_SERVICE_JWT_ISSUER"),
        Some(&"user_service".to_string())
    );
    assert_eq!(
        snapshot.env.get("USER_SERVICE_USER_AUDIENCE"),
        Some(&"user_service".to_string())
    );
    assert_eq!(
        snapshot.env.get("USER_SERVICE_SUPER_ADMIN_USERNAME"),
        Some(&"admin".to_string())
    );
    assert_eq!(
        snapshot.env.get("USER_SERVICE_SUPER_ADMIN_DISPLAY_NAME"),
        Some(&"System Admin".to_string())
    );
    assert_eq!(
        snapshot
            .env
            .get("USER_SERVICE_ALLOW_EMPTY_DATABASE_ADMIN_CREATION"),
        Some(&"false".to_string())
    );
    assert_eq!(
        snapshot
            .env
            .get("USER_SERVICE_HARNESS_PROVISIONING_ENABLED"),
        Some(&"true".to_string())
    );
    assert_eq!(
        snapshot.env.get("USER_SERVICE_REGISTER_CODE_HOURLY_LIMIT"),
        Some(&"5".to_string())
    );
    assert_eq!(
        snapshot
            .env
            .get("USER_SERVICE_LOGIN_FAILURE_WINDOW_SECONDS"),
        Some(&"300".to_string())
    );
    assert!(!snapshot.env.contains_key("USER_SERVICE_HARNESS_BASE_URL"));
    assert_eq!(
        snapshot
            .env
            .get("USER_SERVICE_HARNESS_SYNTHETIC_EMAIL_DOMAIN"),
        Some(&"chatos.local".to_string())
    );
    assert_eq!(
        snapshot.env.get("USER_SERVICE_HARNESS_SPACE_PREFIX"),
        Some(&"u-".to_string())
    );
    assert_eq!(
        snapshot.env.get("USER_SERVICE_HARNESS_REQUEST_TIMEOUT_MS"),
        Some(&"5000".to_string())
    );
    assert_eq!(
        snapshot.env.get("USER_SERVICE_HARNESS_PROJECT_PAT_PREFIX"),
        Some(&"chatos-project-import".to_string())
    );
}

#[test]
fn user_service_smtp_snapshot_skips_null_env_aliases_until_configured() {
    let definitions = builtin_definitions();
    let values = BTreeMap::from([
        (USER_SERVICE_SMTP_HOST_CONFIG_KEY.to_string(), Value::Null),
        (USER_SERVICE_SMTP_PORT_CONFIG_KEY.to_string(), json!(587)),
        (
            USER_SERVICE_SMTP_USERNAME_CONFIG_KEY.to_string(),
            Value::Null,
        ),
        (
            USER_SERVICE_SMTP_PASSWORD_CONFIG_KEY.to_string(),
            Value::Null,
        ),
        (USER_SERVICE_EMAIL_FROM_CONFIG_KEY.to_string(), Value::Null),
        (
            USER_SERVICE_EMAIL_FROM_NAME_CONFIG_KEY.to_string(),
            json!("Chat OS"),
        ),
    ]);

    let snapshot = build_snapshot("local", "user-service", 1, &definitions, &values)
        .expect("User Service snapshot");

    assert!(!snapshot.env.contains_key("USER_SERVICE_SMTP_HOST"));
    assert!(!snapshot.env.contains_key("USER_SERVICE_SMTP_USERNAME"));
    assert!(!snapshot.env.contains_key("USER_SERVICE_SMTP_PASSWORD"));
    assert!(!snapshot.env.contains_key("USER_SERVICE_EMAIL_FROM"));
    assert_eq!(
        snapshot.env.get("USER_SERVICE_SMTP_PORT"),
        Some(&"587".to_string())
    );
    assert_eq!(
        snapshot.env.get("USER_SERVICE_EMAIL_FROM_NAME"),
        Some(&"Chat OS".to_string())
    );
}

#[test]
fn user_service_smtp_snapshot_exposes_environment_aliases_when_values_are_present() {
    let definitions = builtin_definitions();
    let values = BTreeMap::from([
        (
            USER_SERVICE_SMTP_HOST_CONFIG_KEY.to_string(),
            json!("smtp.example.com"),
        ),
        (USER_SERVICE_SMTP_PORT_CONFIG_KEY.to_string(), json!(465)),
        (
            USER_SERVICE_SMTP_USERNAME_CONFIG_KEY.to_string(),
            json!("mailer@example.com"),
        ),
        (
            USER_SERVICE_SMTP_PASSWORD_CONFIG_KEY.to_string(),
            json!("mailer-password"),
        ),
        (
            USER_SERVICE_EMAIL_FROM_CONFIG_KEY.to_string(),
            json!("mailer@example.com"),
        ),
        (
            USER_SERVICE_EMAIL_FROM_NAME_CONFIG_KEY.to_string(),
            json!("Chat OS Mailer"),
        ),
    ]);

    let snapshot = build_snapshot("local", "user-service", 1, &definitions, &values)
        .expect("User Service snapshot");

    assert_eq!(
        snapshot.env.get("USER_SERVICE_SMTP_HOST"),
        Some(&"smtp.example.com".to_string())
    );
    assert_eq!(
        snapshot.env.get("USER_SERVICE_SMTP_PORT"),
        Some(&"465".to_string())
    );
    assert_eq!(
        snapshot.env.get("USER_SERVICE_SMTP_USERNAME"),
        Some(&"mailer@example.com".to_string())
    );
    assert_eq!(
        snapshot.env.get("USER_SERVICE_SMTP_PASSWORD"),
        Some(&"mailer-password".to_string())
    );
    assert_eq!(
        snapshot.env.get("USER_SERVICE_EMAIL_FROM"),
        Some(&"mailer@example.com".to_string())
    );
    assert_eq!(
        snapshot.env.get("USER_SERVICE_EMAIL_FROM_NAME"),
        Some(&"Chat OS Mailer".to_string())
    );
}

#[test]
fn publishing_a_new_user_service_secret_preserves_the_previous_primary_key() {
    let current = BTreeMap::from([
        (
            USER_SERVICE_SECRET_KEY_CONFIG_KEY.to_string(),
            json!("old-primary"),
        ),
        (
            USER_SERVICE_PREVIOUS_SECRET_KEYS_CONFIG_KEY.to_string(),
            json!("older-key"),
        ),
    ]);
    let mut next = BTreeMap::from([
        (
            USER_SERVICE_SECRET_KEY_CONFIG_KEY.to_string(),
            json!("new-primary"),
        ),
        (
            USER_SERVICE_PREVIOUS_SECRET_KEYS_CONFIG_KEY.to_string(),
            json!("older-key"),
        ),
    ]);
    let mut changed_keys = vec![USER_SERVICE_SECRET_KEY_CONFIG_KEY.to_string()];

    releases::preserve_user_service_secret_rotation(&current, &mut next, &mut changed_keys);

    assert_eq!(
        next.get(USER_SERVICE_PREVIOUS_SECRET_KEYS_CONFIG_KEY),
        Some(&json!("older-key,old-primary"))
    );
    assert!(changed_keys
        .iter()
        .any(|key| key == USER_SERVICE_PREVIOUS_SECRET_KEYS_CONFIG_KEY));
}
