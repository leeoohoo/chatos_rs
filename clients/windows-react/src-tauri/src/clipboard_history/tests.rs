use super::*;

#[test]
fn store_deduplicates_pins_orders_and_removes_payloads() {
    let directory = tempfile::tempdir().unwrap();
    let store = ClipboardHistoryStore::open(directory.path().into()).unwrap();
    let first = store.add(text("first")).unwrap();
    let second = store.add(text("second")).unwrap();
    let repeated = store.add(text("first")).unwrap();
    assert_eq!(first.id, repeated.id);
    assert_eq!(store.entries(500).unwrap().len(), 2);
    store.set_pinned(second.id, true).unwrap();
    assert_eq!(store.entries(500).unwrap()[0].id, second.id);
    let payload = directory.path().join(&first.payload_reference);
    assert!(payload.is_file());
    store.delete(first.id).unwrap();
    assert!(!payload.exists());
}

#[test]
fn restoration_promotes_existing_record_and_clear_keeps_pins() {
    let directory = tempfile::tempdir().unwrap();
    let store = ClipboardHistoryStore::open(directory.path().into()).unwrap();
    let first = store.add(text("first")).unwrap();
    let second = store.add(text("second")).unwrap();
    store.record_use(first.id).unwrap();
    assert_eq!(store.entries(500).unwrap()[0].id, first.id);
    store.set_pinned(second.id, true).unwrap();
    store.clear().unwrap();
    assert_eq!(store.entries(500).unwrap().len(), 1);
    assert!(store.payload(&second).is_ok());
    assert!(!directory.path().join(first.payload_reference).exists());
}

#[test]
fn store_rejects_a_non_file_database_destination() {
    let directory = tempfile::tempdir().unwrap();
    fs::create_dir(directory.path().join("clipboard.sqlite3")).unwrap();
    assert!(ClipboardHistoryStore::open(directory.path().into()).is_err());
}

#[cfg(unix)]
#[test]
fn store_rejects_a_database_symlink() {
    let directory = tempfile::tempdir().unwrap();
    let target = directory.path().join("target.sqlite3");
    fs::write(&target, b"not a database").unwrap();
    std::os::unix::fs::symlink(&target, directory.path().join("clipboard.sqlite3")).unwrap();
    assert!(ClipboardHistoryStore::open(directory.path().into()).is_err());
}

#[test]
fn safe_projection_never_contains_hash_or_payload_reference() {
    let directory = tempfile::tempdir().unwrap();
    let manager = ClipboardHistoryManager::default();
    manager.open(directory.path().into()).unwrap();
    let entry = manager
        .store()
        .unwrap()
        .add(text("hello secret path"))
        .unwrap();
    let projection = manager.list("zh-CN".into()).unwrap();
    let json = serde_json::to_string(&projection).unwrap();
    assert!(json.contains(&entry.id.to_string()));
    assert!(!json.contains(&entry.content_hash));
    assert!(!json.contains("Payloads/"));
}

#[test]
fn sensitive_policy_matches_macos_filters() {
    assert!(should_ignore_sensitive_text(
        "-----BEGIN PRIVATE KEY-----\nabc"
    ));
    assert!(should_ignore_sensitive_text(
        r#"{"access_token":"one","refresh_token":"two"}"#
    ));
    assert!(!should_ignore_sensitive_text("ordinary project notes"));
}

fn text(value: &str) -> CapturedClipboard {
    CapturedClipboard {
        kind: ClipboardKind::Text,
        bytes: value.as_bytes().to_vec(),
        preview: Some(value.into()),
        extension: "txt",
    }
}
