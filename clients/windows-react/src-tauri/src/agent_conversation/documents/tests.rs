use super::*;
use std::time::Duration;
use tempfile::tempdir;

#[test]
fn stale_cleanup_removes_only_unreferenced_canonical_files() {
    let directory = tempdir().unwrap();
    let database = directory.path().join("AgentGroupChat.pgstore");
    let connection = Connection::open(&database).unwrap();
    connection
        .execute_batch(
            "CREATE TABLE project_agent_message_attachments (relative_path TEXT NOT NULL);\
             CREATE TABLE windows_agent_document_drafts (relative_path TEXT NOT NULL);",
        )
        .unwrap();
    let root = directory.path().join("AgentMessageAttachments");
    let messages = root.join("messages").join("message_1");
    let drafts = root.join("drafts").join("run_1");
    fs::create_dir_all(&messages).unwrap();
    fs::create_dir_all(&drafts).unwrap();
    let referenced = messages.join("attachment_00000000000000000000000000000001");
    let orphan = messages.join("attachment_00000000000000000000000000000002");
    let malformed = messages.join("attachment_NOT-A-UUID");
    let draft = drafts.join("document-draft_00000000000000000000000000000003");
    let unrelated = drafts.join("notes.tmp");
    for path in [&referenced, &orphan, &malformed, &draft, &unrelated] {
        fs::write(path, b"value").unwrap();
    }
    connection
        .execute(
            "INSERT INTO project_agent_message_attachments(relative_path) VALUES ($1)",
            ["messages/message_1/attachment_00000000000000000000000000000001"],
        )
        .unwrap();
    connection
        .execute(
            "INSERT INTO windows_agent_document_drafts(relative_path) VALUES ($1)",
            ["drafts/run_1/document-draft_00000000000000000000000000000003"],
        )
        .unwrap();
    drop(connection);

    let removed =
        cleanup_stale_attachment_files(&database, SystemTime::now() + Duration::from_secs(1));
    assert_eq!(removed, 1);
    assert!(referenced.exists());
    assert!(!orphan.exists());
    assert!(malformed.exists());
    assert!(draft.exists());
    assert!(unrelated.exists());
}

#[test]
fn stale_cleanup_fails_closed_on_malformed_database_reference() {
    let directory = tempdir().unwrap();
    let database = directory.path().join("AgentGroupChat.pgstore");
    let connection = Connection::open(&database).unwrap();
    connection
        .execute_batch(
            "CREATE TABLE project_agent_message_attachments (relative_path TEXT NOT NULL);\
             CREATE TABLE windows_agent_document_drafts (relative_path TEXT NOT NULL);",
        )
        .unwrap();
    let root = directory
        .path()
        .join("AgentMessageAttachments/messages/message_1");
    fs::create_dir_all(&root).unwrap();
    let orphan = root.join("attachment_00000000000000000000000000000001");
    fs::write(&orphan, b"value").unwrap();
    connection
        .execute(
            "INSERT INTO project_agent_message_attachments(relative_path) VALUES ($1)",
            ["../outside"],
        )
        .unwrap();
    drop(connection);

    assert_eq!(
        cleanup_stale_attachment_files(&database, SystemTime::now() + Duration::from_secs(1),),
        0
    );
    assert!(orphan.exists());
}
