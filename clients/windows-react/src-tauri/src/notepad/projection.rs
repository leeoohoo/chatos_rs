use super::*;

pub(super) async fn list_folders(
    manager: &HostManager,
    owner_user_id: &str,
) -> Result<Vec<String>, String> {
    let result = manager
        .execute(HostCommand::ListNotepadFolders(ListNotepadFoldersCommand {
            owner_user_id: owner_user_id.to_owned(),
        }))
        .await?;
    let HostResult::NotepadFolders { folders } = result else {
        return Err("Local Agent Host 返回了错误的记事本文件夹列表。".into());
    };
    // The Host includes the implicit root folder as an empty string.  The
    // macOS client treats that root as a valid note location but does not
    // expose it as a child folder, so keep it out of the projected folder
    // list instead of rejecting an otherwise empty notebook on every load.
    project_folders(folders)
}

pub(super) fn project_folders(folders: Vec<String>) -> Result<Vec<String>, String> {
    let mut projected = folders
        .into_iter()
        .map(|folder| normalize_folder(&folder, true))
        .collect::<Result<Vec<_>, _>>()?
        .into_iter()
        .filter(|folder| !folder.is_empty())
        .collect::<Vec<_>>();
    projected.sort();
    projected.dedup();
    Ok(projected)
}

pub(super) async fn list_notes(
    manager: &HostManager,
    owner_user_id: &str,
    query: Option<String>,
) -> Result<Vec<LocalNotepadNote>, String> {
    let result = manager
        .execute(HostCommand::ListNotepadNotes(ListNotepadNotesCommand {
            owner_user_id: owner_user_id.to_owned(),
            query,
            limit: LOCAL_NOTEPAD_MAX_LIST_LIMIT,
        }))
        .await?;
    let HostResult::NotepadNotes { notes } = result else {
        return Err("Local Agent Host 返回了错误的笔记列表。".into());
    };
    if notes.iter().any(|note| note.owner_user_id != owner_user_id) {
        return Err("Local Agent Host 返回了不属于当前账号的笔记。".into());
    }
    Ok(notes)
}

pub(super) async fn fetch_note(
    manager: &HostManager,
    owner_user_id: &str,
    note_id: &str,
) -> Result<LocalNotepadNoteDetail, String> {
    let result = manager
        .execute(HostCommand::GetNotepadNote(GetNotepadNoteCommand {
            owner_user_id: owner_user_id.to_owned(),
            note_id: note_id.to_owned(),
        }))
        .await?;
    require_note_detail(result, owner_user_id, Some(note_id), None)
}

pub(super) fn require_note_detail(
    result: HostResult,
    owner_user_id: &str,
    note_id: Option<&str>,
    previous_version: Option<u64>,
) -> Result<LocalNotepadNoteDetail, String> {
    let HostResult::NotepadNote { detail } = result else {
        return Err("Local Agent Host 返回了错误的笔记详情。".into());
    };
    if detail.note.owner_user_id != owner_user_id
        || note_id.is_some_and(|expected| detail.note.note_id != expected)
        || detail.note.version == 0
        || previous_version.is_some_and(|version| detail.note.version <= version)
        || detail.content.len() > LOCAL_NOTEPAD_MAX_CONTENT_BYTES
    {
        return Err("Local Agent Host 返回了不匹配的笔记详情。".into());
    }
    Ok(detail)
}

pub(super) fn project_folder_mutation(
    result: HostResult,
    expected_folder: &str,
) -> Result<NotepadFolderMutation, String> {
    let HostResult::NotepadFolderMutation {
        folder,
        affected_notes,
    } = result
    else {
        return Err("Local Agent Host 返回了错误的文件夹变更结果。".into());
    };
    if folder != expected_folder {
        return Err("Local Agent Host 返回了不匹配的文件夹变更结果。".into());
    }
    Ok(NotepadFolderMutation {
        folder,
        affected_notes,
    })
}

pub(super) fn project_note(note: LocalNotepadNote) -> NotepadNoteSummary {
    NotepadNoteSummary {
        note_id: note.note_id,
        title: note.title,
        folder: note.folder,
        tags: note.tags,
        version: note.version,
        created_at_unix_ms: note.created_at_unix_ms,
        updated_at_unix_ms: note.updated_at_unix_ms,
    }
}

pub(super) fn project_detail(detail: LocalNotepadNoteDetail) -> NotepadNoteDetail {
    NotepadNoteDetail {
        note: project_note(detail.note),
        content: detail.content,
    }
}

pub(super) fn validate_query(query: Option<String>) -> Result<Option<String>, String> {
    let query = query.map(|value| value.trim().to_owned());
    match query {
        Some(value) if value.is_empty() => Ok(None),
        Some(value) if value.len() > 1_000 || value.chars().any(char::is_control) => {
            Err("记事本搜索内容无效。".into())
        }
        value => Ok(value),
    }
}

pub(super) fn validate_identifier(value: &str) -> Result<(), String> {
    if value.is_empty()
        || value.trim() != value
        || value.len() > 1_024
        || value.chars().any(char::is_control)
    {
        return Err("笔记标识无效。".into());
    }
    Ok(())
}

pub(super) fn normalize_folder(value: &str, allow_empty: bool) -> Result<String, String> {
    if value.contains('\0') || value.len() > 1_000 {
        return Err("记事本文件夹无效。".into());
    }
    let replaced = value.trim().replace('\\', "/");
    let mut parts = Vec::new();
    for part in replaced.split('/') {
        let part = part.trim();
        if part.is_empty() {
            continue;
        }
        if matches!(part, "." | "..") || part.chars().any(char::is_control) {
            return Err("记事本文件夹无效。".into());
        }
        parts.push(part);
    }
    let normalized = parts.join("/");
    if normalized.is_empty() && !allow_empty {
        return Err("记事本文件夹不能为空。".into());
    }
    Ok(normalized)
}

pub(super) fn validate_note_fields(
    title: &str,
    content: &str,
    tags: &[String],
) -> Result<(), String> {
    if title.len() > 1_000 || title.contains('\0') || title.chars().any(|value| value == '\r') {
        return Err("笔记标题无效。".into());
    }
    if content.len() > LOCAL_NOTEPAD_MAX_CONTENT_BYTES || content.contains('\0') {
        return Err(format!(
            "笔记正文不能超过 {} KiB。",
            LOCAL_NOTEPAD_MAX_CONTENT_BYTES / 1_024
        ));
    }
    if tags.len() > LOCAL_NOTEPAD_MAX_TAGS
        || tags.iter().any(|tag| {
            tag.trim().is_empty()
                || tag.trim() != tag
                || tag.len() > 128
                || tag.chars().any(char::is_control)
        })
    {
        return Err("笔记标签无效。".into());
    }
    Ok(())
}

pub(super) fn export_markdown_file_name(title: &str) -> String {
    let cleaned = title
        .trim()
        .chars()
        .filter(|value| {
            !value.is_control()
                && !matches!(value, '<' | '>' | ':' | '"' | '/' | '\\' | '|' | '?' | '*')
        })
        .collect::<String>();
    let cleaned = cleaned.trim_end_matches([' ', '.']);
    let base = if cleaned.is_empty() {
        "未命名笔记"
    } else {
        cleaned
    };
    format!("{base}.md")
}

pub(super) fn normalize_tags(tags: Vec<String>) -> Vec<String> {
    let mut result = Vec::new();
    for tag in tags {
        if !result.contains(&tag) {
            result.push(tag);
        }
    }
    result
}

pub(super) struct NotepadImageCandidate {
    pub(super) name: String,
    pub(super) mime_type: String,
    pub(super) bytes: Vec<u8>,
}

pub(super) fn read_image_file(path: &Path) -> Result<NotepadImageCandidate, String> {
    let name = path
        .file_name()
        .and_then(|value| value.to_str())
        .map(sanitize_image_name)
        .unwrap_or_else(|| "笔记图片".into());
    let before = fs::symlink_metadata(path).map_err(|_| format!("无法读取“{name}”。"))?;
    if !before.file_type().is_file() || before.file_type().is_symlink() {
        return Err(format!("“{name}”不是可导入的图片文件。"));
    }
    if before.len() == 0 || before.len() > LOCAL_NOTEPAD_MAX_IMAGE_BYTES as u64 {
        return Err(format!("“{name}”必须小于 512 KiB。"));
    }
    let mut options = OpenOptions::new();
    options.read(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.custom_flags(libc::O_NOFOLLOW);
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        const FILE_FLAG_OPEN_REPARSE_POINT: u32 = 0x0020_0000;
        options.custom_flags(FILE_FLAG_OPEN_REPARSE_POINT);
    }
    let mut file = options
        .open(path)
        .map_err(|_| format!("无法读取“{name}”。"))?;
    let opened = file.metadata().map_err(|_| format!("无法读取“{name}”。"))?;
    if !opened.is_file() || opened.len() != before.len() {
        return Err(format!("“{name}”在读取前发生了变化，请重新选择。"));
    }
    let mut bytes = Vec::with_capacity(opened.len() as usize);
    file.by_ref()
        .take((LOCAL_NOTEPAD_MAX_IMAGE_BYTES + 1) as u64)
        .read_to_end(&mut bytes)
        .map_err(|_| format!("无法读取“{name}”。"))?;
    let after = file.metadata().map_err(|_| format!("无法读取“{name}”。"))?;
    if bytes.len() != opened.len() as usize
        || bytes.len() > LOCAL_NOTEPAD_MAX_IMAGE_BYTES
        || after.len() != opened.len()
        || before.modified().ok() != after.modified().ok()
    {
        return Err(format!("“{name}”在读取期间发生了变化，请重新选择。"));
    }
    let mime_type = image_mime_type(&bytes)?;
    Ok(NotepadImageCandidate {
        name,
        mime_type: mime_type.into(),
        bytes,
    })
}
