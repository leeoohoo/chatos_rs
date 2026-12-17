use super::*;

pub(super) fn normalize_path(raw: &str) -> Result<String, CodeWriteError> {
    let first = raw.split('/').next().unwrap_or_default().as_bytes();
    let drive_prefixed = first.len() >= 2 && first[1] == b':' && first[0].is_ascii_alphabetic();
    if raw.is_empty()
        || raw.len() > 4_096
        || raw.trim() != raw
        || raw.starts_with('/')
        || raw.starts_with('~')
        || raw.contains('\\')
        || raw.contains('\0')
        || drive_prefixed
        || raw
            .split('/')
            .any(|component| component.is_empty() || component == "." || component == "..")
    {
        return Err(invalid_arguments(
            "paths must be normalized project-relative paths",
        ));
    }
    Ok(raw.to_owned())
}

pub(super) fn validate_ownership(path: &str, owned_paths: &[String]) -> Result<(), CodeWriteError> {
    if owned_paths.is_empty()
        || owned_paths
            .iter()
            .any(|owned| path == owned || path.starts_with(&format!("{owned}/")))
    {
        Ok(())
    } else {
        Err(invalid_arguments(
            "the edit target is outside this Task's owned_paths",
        ))
    }
}

pub(super) fn validate_no_path_overlap(
    path: &str,
    kind: &str,
    files: &HashMap<String, FileState>,
) -> Result<(), CodeWriteError> {
    for (existing_path, existing) in files {
        if existing_path != path
            && (path.starts_with(&format!("{existing_path}/"))
                || existing_path.starts_with(&format!("{path}/")))
            && (kind == "delete" || matches!(existing.working, FileSnapshot::Missing))
        {
            return Err(invalid_arguments(
                "one edit session cannot delete overlapping project paths",
            ));
        }
    }
    Ok(())
}

pub(super) fn replace_text(
    content: &str,
    old_text: &str,
    new_text: &str,
    start_line: Option<usize>,
    end_line: Option<usize>,
    expected_matches: usize,
) -> Result<(String, usize), CodeWriteError> {
    if old_text.is_empty() {
        return Err(invalid_arguments("old_text cannot be empty"));
    }
    let (start, end) = line_byte_range(content, start_line, end_line)?;
    let ranges = content[start..end]
        .match_indices(old_text)
        .map(|(offset, _)| start + offset..start + offset + old_text.len())
        .collect::<Vec<_>>();
    if ranges.len() != expected_matches {
        return Err(CodeWriteError::rejected(format!(
            "replace_text expected {expected_matches} matches but found {}.",
            ranges.len()
        )));
    }
    let mut result = content.to_owned();
    for range in ranges.iter().rev() {
        result.replace_range(range.clone(), new_text);
    }
    Ok((result, ranges.len()))
}

pub(super) fn line_byte_range(
    content: &str,
    start_line: Option<usize>,
    end_line: Option<usize>,
) -> Result<(usize, usize), CodeWriteError> {
    let (Some(start_line), Some(end_line)) = (start_line, end_line) else {
        return Ok((0, content.len()));
    };
    if start_line == 0 || end_line < start_line {
        return Err(invalid_arguments("the line range is invalid"));
    }
    let mut starts = vec![0usize];
    starts.extend(content.match_indices('\n').map(|(index, _)| index + 1));
    let start = starts.get(start_line - 1).copied().unwrap_or(content.len());
    let end = starts.get(end_line).copied().unwrap_or(content.len());
    Ok((start, end))
}

pub(super) fn unique_sibling(target: &Path, label: &str) -> PathBuf {
    let parent = target.parent().unwrap_or_else(|| Path::new("."));
    parent.join(format!(".{label}-{}", Uuid::new_v4()))
}

pub(super) fn cleanup_stale_edit_artifacts(directory: &Path, cutoff: SystemTime) -> usize {
    let Ok(metadata) = fs::symlink_metadata(directory) else {
        return 0;
    };
    if !metadata.is_dir()
        || metadata.file_type().is_symlink()
        || is_windows_reparse_point(&metadata)
    {
        return 0;
    }
    let Ok(entries) = fs::read_dir(directory) else {
        return 0;
    };
    let mut removed = 0usize;
    for entry in entries.take(MAXIMUM_EDIT_ARTIFACTS_PER_DIRECTORY) {
        let Ok(entry) = entry else {
            continue;
        };
        if !canonical_edit_artifact_name(&entry.file_name()) {
            continue;
        }
        let path = entry.path();
        let Ok(metadata) = fs::symlink_metadata(&path) else {
            continue;
        };
        if !metadata.is_file()
            || metadata.file_type().is_symlink()
            || is_windows_reparse_point(&metadata)
            || !metadata.modified().is_ok_and(|modified| modified <= cutoff)
            || !single_link_regular_file(&path, &metadata)
        {
            continue;
        }
        if fs::remove_file(path).is_ok() {
            removed = removed.saturating_add(1);
        }
    }
    removed
}

pub(super) fn canonical_edit_artifact_name(name: &OsStr) -> bool {
    let Some(value) = name.to_str() else {
        return false;
    };
    [".chatos-edit-", ".chatos-backup-"]
        .into_iter()
        .any(|prefix| {
            value
                .strip_prefix(prefix)
                .and_then(|suffix| Uuid::parse_str(suffix).ok())
                .is_some_and(|uuid| uuid.to_string() == value[prefix.len()..])
        })
}

pub(super) fn session_result(session: &EditSession, reused: bool) -> Value {
    json!({
        "outcome": "already_applied",
        "changed": false,
        "changed_target_count": 0,
        "result": {
            "session_id": session.id,
            "reused": reused,
            "purpose": session.purpose,
        }
    })
}

pub(super) fn path_summary(file: &FileState) -> Value {
    json!({
        "path": file.path,
        "change_kind": change_kind(file),
        "staged_operation_count": file.staged_operations,
    })
}

pub(super) fn change_kind(file: &FileState) -> &'static str {
    if matches!(file.working, FileSnapshot::Missing) {
        "delete"
    } else if matches!(file.base, FileSnapshot::Missing) {
        "create"
    } else {
        "update"
    }
}

pub(super) fn validate_write_size(content: &str) -> Result<(), CodeWriteError> {
    if content.len() <= MAXIMUM_WRITE_BYTES {
        Ok(())
    } else {
        Err(invalid_arguments("the staged file is too large"))
    }
}

pub(super) fn required_string<'a>(
    arguments: &'a Map<String, Value>,
    field: &str,
) -> Result<&'a str, CodeWriteError> {
    let value = arguments
        .get(field)
        .and_then(Value::as_str)
        .filter(|value| {
            !value.is_empty()
                && value.len() <= 4_096
                && value.trim() == *value
                && !value.chars().any(char::is_control)
        })
        .ok_or_else(|| invalid_arguments(&format!("{field} is required")))?;
    Ok(value)
}

pub(super) fn required_raw_string<'a>(
    arguments: &'a Map<String, Value>,
    field: &str,
) -> Result<&'a str, CodeWriteError> {
    arguments
        .get(field)
        .and_then(Value::as_str)
        .ok_or_else(|| invalid_arguments(&format!("{field} is required")))
}

pub(super) fn optional_string(
    arguments: &Map<String, Value>,
    field: &str,
    maximum: usize,
) -> Result<Option<String>, CodeWriteError> {
    let Some(value) = arguments.get(field) else {
        return Ok(None);
    };
    let value = value
        .as_str()
        .ok_or_else(|| invalid_arguments(&format!("{field} is invalid")))?;
    if value.len() > maximum || value.chars().any(char::is_control) {
        return Err(invalid_arguments(&format!("{field} is invalid")));
    }
    Ok(Some(value.to_owned()))
}

pub(super) fn optional_bool(
    arguments: &Map<String, Value>,
    field: &str,
) -> Result<Option<bool>, CodeWriteError> {
    arguments
        .get(field)
        .map(|value| {
            value
                .as_bool()
                .ok_or_else(|| invalid_arguments(&format!("{field} is invalid")))
        })
        .transpose()
}

pub(super) fn optional_usize(
    arguments: &Map<String, Value>,
    field: &str,
) -> Result<Option<usize>, CodeWriteError> {
    arguments
        .get(field)
        .map(|value| {
            value
                .as_u64()
                .and_then(|value| usize::try_from(value).ok())
                .ok_or_else(|| invalid_arguments(&format!("{field} is invalid")))
        })
        .transpose()
}

pub(super) fn invalid_arguments(message: &str) -> CodeWriteError {
    CodeWriteError::rejected(format!("The project edit was rejected: {message}."))
}

pub(super) fn stale_context(path: &str) -> CodeWriteError {
    CodeWriteError::rejected(format!(
        "The project edit context for {path} is stale; read the file again."
    ))
}

pub(super) fn session_unavailable() -> CodeWriteError {
    CodeWriteError::rejected("The project edit session is unavailable.")
}
