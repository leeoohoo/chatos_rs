use super::*;

pub(super) fn state_for_operation(
    path: &str,
    operation: &Map<String, Value>,
    session: &EditSession,
) -> Result<FileState, CodeWriteError> {
    if let Some(state) = session.files.get(path) {
        if operation.contains_key("expected_sha256") {
            let expected = expected_sha(operation)?;
            if !expected.matches(&state.base) && !expected.matches(&state.working) {
                return Err(stale_context(path));
            }
        }
        return Ok(state.clone());
    }
    let snapshot = snapshot(path, &session.project_root)?;
    let no_op_write = operation.get("kind").and_then(Value::as_str) == Some("write")
        && operation.get("content").and_then(Value::as_str) == snapshot.content();
    if !no_op_write {
        if !operation.contains_key("expected_sha256") {
            return Err(invalid_arguments(&format!(
                "expected_sha256 is required before the first edit to {path}"
            )));
        }
        if !expected_sha(operation)?.matches(&snapshot) {
            return Err(stale_context(path));
        }
    }
    Ok(FileState {
        path: path.to_owned(),
        base: snapshot.clone(),
        working: snapshot,
        staged_operations: 0,
    })
}

pub(super) fn expected_sha(operation: &Map<String, Value>) -> Result<ExpectedSha, CodeWriteError> {
    match operation.get("expected_sha256") {
        Some(Value::Null) => Ok(ExpectedSha::Missing),
        Some(Value::String(value))
            if value.len() == 64
                && value
                    .bytes()
                    .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte)) =>
        {
            Ok(ExpectedSha::Hash(value.clone()))
        }
        _ => Err(invalid_arguments("expected_sha256 is invalid")),
    }
}

pub(super) fn snapshot(path: &str, root: &Path) -> Result<FileSnapshot, CodeWriteError> {
    let target = resolve_path(root, path)?;
    let metadata = match fs::symlink_metadata(&target) {
        Ok(metadata) => metadata,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            return Ok(FileSnapshot::Missing)
        }
        Err(_) => return Err(invalid_arguments("the project target is unavailable")),
    };
    if metadata.file_type().is_symlink() {
        return Err(invalid_arguments(
            "symbolic-link edit targets are not supported",
        ));
    }
    if metadata.is_dir() {
        return Ok(FileSnapshot::Directory);
    }
    if !metadata.is_file() || metadata.len() > MAXIMUM_WRITE_BYTES as u64 {
        return Err(invalid_arguments(
            "the project file is unavailable or too large",
        ));
    }
    let mut bytes = Vec::with_capacity(metadata.len() as usize);
    File::open(target)
        .and_then(|file| {
            file.take(MAXIMUM_WRITE_BYTES as u64 + 1)
                .read_to_end(&mut bytes)
        })
        .map_err(|_| invalid_arguments("the project file is unavailable"))?;
    if bytes.len() > MAXIMUM_WRITE_BYTES || bytes.iter().take(8_000).any(|byte| *byte == 0) {
        return Err(invalid_arguments(
            "binary or oversized files cannot be edited",
        ));
    }
    String::from_utf8(bytes)
        .map(FileSnapshot::File)
        .map_err(|_| invalid_arguments("the project file is not UTF-8 text"))
}

pub(super) fn validate_current_baselines(
    states: &[FileState],
    root: &Path,
) -> Result<(), CodeWriteError> {
    let mut conflicts = Vec::new();
    for state in states {
        if snapshot(&state.path, root)? != state.base {
            conflicts.push(state.path.as_str());
        }
    }
    if conflicts.is_empty() {
        Ok(())
    } else {
        Err(CodeWriteError::rejected(format!(
            "The project changed after it was read; reopen the edit session: {}.",
            conflicts.join(", ")
        )))
    }
}

pub(super) struct PreparedChange {
    pub(super) target: PathBuf,
    pub(super) temporary: Option<PathBuf>,
    pub(super) backup: Option<PathBuf>,
}

pub(super) fn apply_transaction(states: &[FileState], root: &Path) -> Result<(), CodeWriteError> {
    validate_current_baselines(states, root)?;
    let cutoff = SystemTime::now()
        .checked_sub(STALE_EDIT_ARTIFACT_AGE)
        .unwrap_or(UNIX_EPOCH);
    let mut artifact_directories = HashSet::new();
    for state in states {
        let target = resolve_path(root, &state.path)?;
        if let Some(parent) = target.parent() {
            artifact_directories.insert(parent.to_owned());
        }
    }
    for directory in artifact_directories {
        cleanup_stale_edit_artifacts(&directory, cutoff);
    }
    let mut created_directories = Vec::new();
    let mut prepared = Vec::with_capacity(states.len());
    for state in states {
        let target = resolve_path(root, &state.path)?;
        let parent = target.parent().ok_or_else(CodeWriteError::commit_failed)?;
        create_safe_directories(root, parent, &mut created_directories)?;
        let temporary = match &state.working {
            FileSnapshot::File(content) => {
                let temporary = unique_sibling(&target, "chatos-edit");
                let mut options = OpenOptions::new();
                options.write(true).create_new(true);
                #[cfg(windows)]
                {
                    use std::os::windows::fs::OpenOptionsExt;
                    const FILE_FLAG_OPEN_REPARSE_POINT: u32 = 0x0020_0000;
                    options
                        .share_mode(0)
                        .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT);
                }
                let file = options.open(&temporary);
                let Ok(mut file) = file else {
                    cleanup_prepared(&prepared, &created_directories);
                    return Err(CodeWriteError::commit_failed());
                };
                if file.write_all(content.as_bytes()).is_err() || file.sync_all().is_err() {
                    let _ = fs::remove_file(&temporary);
                    cleanup_prepared(&prepared, &created_directories);
                    return Err(CodeWriteError::commit_failed());
                }
                Some(temporary)
            }
            FileSnapshot::Missing => None,
            FileSnapshot::Directory => {
                cleanup_prepared(&prepared, &created_directories);
                return Err(CodeWriteError::commit_failed());
            }
        };
        prepared.push(PreparedChange {
            target,
            temporary,
            backup: None,
        });
    }

    for (index, state) in states.iter().enumerate() {
        let current = match snapshot(&state.path, root) {
            Ok(current) => current,
            Err(_) => {
                rollback(&mut prepared, index, &created_directories);
                return Err(CodeWriteError::commit_failed());
            }
        };
        if current != state.base {
            rollback(&mut prepared, index, &created_directories);
            return Err(CodeWriteError::rejected(
                "The project changed while the staged edit was being committed.",
            ));
        }
        if prepared[index].target.exists() {
            let backup = unique_sibling(&prepared[index].target, "chatos-backup");
            if fs::rename(&prepared[index].target, &backup).is_err() {
                rollback(&mut prepared, index, &created_directories);
                return Err(CodeWriteError::commit_failed());
            }
            prepared[index].backup = Some(backup);
        }
        if let Some(temporary) = prepared[index].temporary.as_ref() {
            if fs::rename(temporary, &prepared[index].target).is_err() {
                if let Some(backup) = prepared[index].backup.as_ref() {
                    let _ = fs::rename(backup, &prepared[index].target);
                }
                rollback(&mut prepared, index, &created_directories);
                return Err(CodeWriteError::commit_failed());
            }
        }
    }
    for change in &prepared {
        if let Some(backup) = &change.backup {
            let _ = fs::remove_file(backup);
        }
    }
    Ok(())
}

pub(super) fn rollback(
    prepared: &mut [PreparedChange],
    applied_count: usize,
    created_directories: &[PathBuf],
) {
    for change in prepared.iter().take(applied_count).rev() {
        if change.target.exists() {
            let _ = fs::remove_file(&change.target);
        }
        if let Some(backup) = &change.backup {
            let _ = fs::rename(backup, &change.target);
        }
    }
    cleanup_prepared(prepared, created_directories);
}

pub(super) fn cleanup_prepared(prepared: &[PreparedChange], created_directories: &[PathBuf]) {
    for change in prepared {
        if let Some(temporary) = &change.temporary {
            let _ = fs::remove_file(temporary);
        }
    }
    for directory in created_directories.iter().rev() {
        let _ = fs::remove_dir(directory);
    }
}

pub(super) fn create_safe_directories(
    root: &Path,
    parent: &Path,
    created: &mut Vec<PathBuf>,
) -> Result<(), CodeWriteError> {
    let relative = parent
        .strip_prefix(root)
        .map_err(|_| CodeWriteError::commit_failed())?;
    let mut current = root.to_path_buf();
    for component in relative.components() {
        let Component::Normal(component) = component else {
            return Err(CodeWriteError::commit_failed());
        };
        current.push(component);
        match fs::symlink_metadata(&current) {
            Ok(metadata) if metadata.file_type().is_symlink() || !metadata.is_dir() => {
                return Err(CodeWriteError::commit_failed())
            }
            Ok(_) => {}
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                fs::create_dir(&current).map_err(|_| CodeWriteError::commit_failed())?;
                created.push(current.clone());
            }
            Err(_) => return Err(CodeWriteError::commit_failed()),
        }
    }
    Ok(())
}

pub(super) fn resolve_path(root: &Path, relative: &str) -> Result<PathBuf, CodeWriteError> {
    let relative = normalize_path(relative)?;
    let canonical_root =
        fs::canonicalize(root).map_err(|_| invalid_arguments("the project root is unavailable"))?;
    let mut current = canonical_root.clone();
    let components = Path::new(&relative).components().collect::<Vec<_>>();
    for (index, component) in components.iter().enumerate() {
        let Component::Normal(component) = component else {
            return Err(invalid_arguments("the project path is invalid"));
        };
        current.push(component);
        match fs::symlink_metadata(&current) {
            Ok(metadata) if metadata.file_type().is_symlink() => {
                return Err(invalid_arguments("symbolic-link paths cannot be edited"));
            }
            Ok(metadata) if index + 1 < components.len() && !metadata.is_dir() => {
                return Err(invalid_arguments(
                    "a project path parent is not a directory",
                ));
            }
            Ok(_) => {}
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(_) => return Err(invalid_arguments("the project path is unavailable")),
        }
    }
    if !current.starts_with(&canonical_root) {
        return Err(invalid_arguments(
            "the project path escapes the project root",
        ));
    }
    Ok(current)
}
