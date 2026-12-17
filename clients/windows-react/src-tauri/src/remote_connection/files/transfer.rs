use super::*;

pub(super) fn prepare_upload_file(path: &Path) -> Result<(PathBuf, String, u64), String> {
    let original = fs::symlink_metadata(path).map_err(|_| local_selection_error())?;
    validate_regular_local_file(&original)?;
    let canonical = fs::canonicalize(path).map_err(|_| local_selection_error())?;
    let metadata = fs::symlink_metadata(&canonical).map_err(|_| local_selection_error())?;
    validate_regular_local_file(&metadata)?;
    if metadata.len() > MAXIMUM_TRANSFER_BYTES {
        return Err(format!(
            "单个上传文件不能超过 {} GiB。",
            MAXIMUM_TRANSFER_BYTES / 1_024 / 1_024 / 1_024
        ));
    }
    let file_name = canonical
        .file_name()
        .and_then(|value| value.to_str())
        .ok_or_else(local_selection_error)
        .and_then(validate_local_file_name)?;
    Ok((canonical, file_name, metadata.len()))
}

pub(super) fn revalidate_upload_file(
    selection: &PendingLocalSelection,
) -> Result<(PathBuf, u64), String> {
    let expected_size = selection.size.ok_or_else(selection_expired)?;
    let (canonical, file_name, size) = prepare_upload_file(&selection.path)?;
    if canonical != selection.path || file_name != selection.file_name || size != expected_size {
        return Err("所选本机文件已发生变化，请重新选择。".into());
    }
    Ok((canonical, size))
}

pub(super) fn prepare_download_destination(path: &Path) -> Result<(PathBuf, String), String> {
    let parent = path.parent().ok_or_else(local_selection_error)?;
    validate_download_parent(parent)?;
    let canonical_parent = fs::canonicalize(parent).map_err(|_| local_selection_error())?;
    validate_download_parent(&canonical_parent)?;
    let file_name = path
        .file_name()
        .and_then(|value| value.to_str())
        .ok_or_else(local_selection_error)
        .and_then(validate_local_file_name)?;
    let destination = canonical_parent.join(&file_name);
    if let Ok(metadata) = fs::symlink_metadata(&destination) {
        validate_regular_local_file(&metadata)?;
    }
    Ok((destination, file_name))
}

pub(super) fn revalidate_download_destination(
    selection: &PendingLocalSelection,
    overwrite: bool,
) -> Result<PathBuf, String> {
    let (destination, file_name) = prepare_download_destination(&selection.path)?;
    if destination != selection.path || file_name != selection.file_name {
        return Err("本机下载位置已发生变化，请重新选择。".into());
    }
    revalidate_download_path(&destination, overwrite)?;
    Ok(destination)
}

pub(super) fn revalidate_download_path(destination: &Path, overwrite: bool) -> Result<(), String> {
    let parent = destination.parent().ok_or_else(local_selection_error)?;
    validate_download_parent(parent)?;
    match fs::symlink_metadata(destination) {
        Ok(metadata) => {
            validate_regular_local_file(&metadata)?;
            if !overwrite {
                return Err("本机目标文件已存在，请确认覆盖后重试。".into());
            }
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        Err(_) => return Err(local_selection_error()),
    }
    Ok(())
}

pub(super) fn validate_download_parent(parent: &Path) -> Result<(), String> {
    let metadata = fs::symlink_metadata(parent).map_err(|_| local_selection_error())?;
    if !metadata.is_dir() || metadata.file_type().is_symlink() || is_reparse_point(&metadata) {
        Err(local_selection_error())
    } else {
        Ok(())
    }
}

pub(super) fn validate_regular_local_file(metadata: &fs::Metadata) -> Result<(), String> {
    if !metadata.is_file() || metadata.file_type().is_symlink() || is_reparse_point(metadata) {
        Err(local_selection_error())
    } else {
        Ok(())
    }
}

pub(super) fn download_temporary_path(
    destination: &Path,
    selection_id: &str,
    operation_id: &str,
) -> Result<PathBuf, String> {
    validate_selection_id(selection_id)?;
    validate_operation_id(operation_id)?;
    let parent = destination.parent().ok_or_else(local_selection_error)?;
    let mut digest = Sha256::new();
    digest.update(selection_id.as_bytes());
    digest.update([0]);
    digest.update(operation_id.as_bytes());
    let suffix = format!("{:x}", digest.finalize());
    Ok(parent.join(format!(".chatos-download-{}.tmp", &suffix[..24])))
}

pub(super) fn cleanup_stale_download_temporaries(parent: &Path, cutoff: SystemTime) -> usize {
    let Ok(metadata) = fs::symlink_metadata(parent) else {
        return 0;
    };
    if !metadata.is_dir() || metadata.file_type().is_symlink() || is_reparse_point(&metadata) {
        return 0;
    }
    let Ok(entries) = fs::read_dir(parent) else {
        return 0;
    };
    entries
        .take(MAXIMUM_DOWNLOAD_CLEANUP_ENTRIES)
        .filter_map(Result::ok)
        .filter(|entry| canonical_download_temporary_name(&entry.file_name()))
        .filter(|entry| try_remove_stale_owned_file(&entry.path(), cutoff))
        .count()
}

pub(super) fn canonical_download_temporary_name(name: &std::ffi::OsStr) -> bool {
    let Some(value) = name
        .to_str()
        .and_then(|value| value.strip_prefix(DOWNLOAD_TEMPORARY_PREFIX))
        .and_then(|value| value.strip_suffix(".tmp"))
    else {
        return false;
    };
    value.len() == 24
        && value
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

pub(super) fn persist_download(
    source: &Path,
    destination: &Path,
    overwrite: bool,
) -> Result<(), String> {
    validate_download_commit_paths(source, destination, overwrite)?;
    if overwrite {
        replace_file(source, destination).map_err(|_| "无法保存下载文件。".to_owned())
    } else {
        fs::hard_link(source, destination).map_err(|error| {
            if error.kind() == std::io::ErrorKind::AlreadyExists {
                "本机目标文件已存在，请确认覆盖后重试。".to_owned()
            } else {
                "无法保存下载文件。".to_owned()
            }
        })?;
        let _ = fs::remove_file(source);
        Ok(())
    }
}

pub(super) fn validate_download_commit_paths(
    source: &Path,
    destination: &Path,
    overwrite: bool,
) -> Result<(), String> {
    let destination_parent = destination.parent().ok_or_else(local_selection_error)?;
    validate_download_parent(destination_parent)?;

    let source_parent = source.parent().ok_or_else(local_selection_error)?;
    validate_download_parent(source_parent)?;
    let source_parent = fs::canonicalize(source_parent).map_err(|_| local_selection_error())?;
    let destination_parent =
        fs::canonicalize(destination_parent).map_err(|_| local_selection_error())?;
    if source_parent != destination_parent {
        return Err(local_selection_error());
    }

    let source_metadata = fs::symlink_metadata(source).map_err(|_| local_selection_error())?;
    validate_regular_local_file(&source_metadata)?;
    revalidate_download_path(destination, overwrite)
}
