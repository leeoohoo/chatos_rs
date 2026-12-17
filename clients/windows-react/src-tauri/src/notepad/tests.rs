use super::*;

fn note() -> LocalNotepadNote {
    LocalNotepadNote {
        note_id: "note-1".into(),
        owner_user_id: "owner-1".into(),
        title: "方案".into(),
        folder: "工作/方案".into(),
        tags: vec!["重要".into()],
        file: "/private/notepad/note-1.md".into(),
        version: 3,
        created_at_unix_ms: 10,
        updated_at_unix_ms: 20,
    }
}

#[test]
fn public_projection_does_not_expose_owner_or_file_path() {
    let projected = project_note(note());
    let json = serde_json::to_value(projected).unwrap();

    assert_eq!(json["noteId"], "note-1");
    assert_eq!(json["version"], 3);
    assert!(json.get("ownerUserId").is_none());
    assert!(json.get("file").is_none());
}

#[test]
fn folders_are_normalized_and_dot_segments_are_rejected() {
    assert_eq!(
        normalize_folder(" 工作\\方案/ ", false).unwrap(),
        "工作/方案"
    );
    assert!(normalize_folder("工作/../秘密", false).is_err());
    assert!(normalize_folder("  ", false).is_err());
    assert_eq!(normalize_folder("  ", true).unwrap(), "");
}

#[test]
fn root_folder_is_not_projected_as_a_child_folder() {
    let projected =
        project_folders(vec!["".into(), " 工作\\方案/ ".into(), "工作/方案".into()]).unwrap();
    assert_eq!(projected, vec!["工作/方案"]);
}

#[test]
fn detail_validation_checks_identity_version_and_size() {
    let detail = LocalNotepadNoteDetail {
        note: note(),
        content: "body".into(),
    };
    assert!(require_note_detail(
        HostResult::NotepadNote {
            detail: detail.clone()
        },
        "owner-1",
        Some("note-1"),
        Some(2),
    )
    .is_ok());
    assert!(require_note_detail(
        HostResult::NotepadNote { detail },
        "owner-2",
        Some("note-1"),
        None,
    )
    .is_err());
}

#[test]
fn image_projection_accepts_only_supported_signatures_and_escapes_alt_text() {
    assert_eq!(
        image_mime_type(b"\x89PNG\r\n\x1a\nrest").unwrap(),
        "image/png"
    );
    assert!(image_mime_type(b"<svg></svg>").is_err());
    assert_eq!(sanitize_image_name("../screen[1].png"), "..screen[1].png");
    assert_eq!(markdown_alt("screen[1].png"), "screen\\[1\\]");
}

#[test]
fn export_file_name_is_safe_and_keeps_markdown_extension() {
    assert_eq!(export_markdown_file_name(" 方案/评审:*? "), "方案评审.md");
    assert_eq!(export_markdown_file_name("..."), "未命名笔记.md");
}
