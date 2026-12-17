use super::*;

pub(super) fn load_project_manifest(
    directory: &Path,
    expected_project_id: &str,
) -> Result<StoryProject, String> {
    validate_private_directory(directory)?;
    let bytes = read_private_file(&directory.join("project.json"), MAXIMUM_PROJECT_BYTES)?;
    let project: StoryProject = serde_json::from_slice(&bytes).map_err(|_| store_error())?;
    if project.id != expected_project_id {
        return Err(store_error());
    }
    project.validate()?;
    Ok(project)
}

pub(super) fn commit_project_manifest(directory: &Path, bytes: &[u8]) -> Result<(), String> {
    commit_private_json(directory, "project.json.tmp", "project.json", bytes)
}

pub(super) fn media_batch_store_error() -> String {
    "批量制作记录暂时无法读取或保存。".into()
}

pub(super) fn commit_private_json(
    directory: &Path,
    temporary_name: &str,
    target_name: &str,
    bytes: &[u8],
) -> Result<(), String> {
    if !valid_storage_filename(temporary_name) || !valid_storage_filename(target_name) {
        return Err(store_error());
    }
    validate_private_directory(directory)?;
    let temporary = directory.join(temporary_name);
    let target = directory.join(target_name);
    if let Ok(metadata) = fs::symlink_metadata(&temporary) {
        if !is_private_file_metadata(&metadata) {
            return Err(store_error());
        }
        fs::remove_file(&temporary).map_err(|_| store_error())?;
    }
    replace_owned_file(directory, &target, ".story-json-", bytes).map_err(|_| store_error())?;
    sync_directory(directory)
}

pub(super) fn read_private_file(path: &Path, maximum_bytes: usize) -> Result<Vec<u8>, String> {
    let link_metadata = fs::symlink_metadata(path).map_err(|_| store_error())?;
    if !is_private_file_metadata(&link_metadata)
        || link_metadata.len() == 0
        || link_metadata.len() > maximum_bytes as u64
    {
        return Err(store_error());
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
    let mut file = options.open(path).map_err(|_| store_error())?;
    let before = file.metadata().map_err(|_| store_error())?;
    if !is_private_file_metadata(&before) {
        return Err(store_error());
    }
    let mut bytes = Vec::with_capacity(before.len() as usize);
    (&mut file)
        .take((maximum_bytes + 1) as u64)
        .read_to_end(&mut bytes)
        .map_err(|_| store_error())?;
    let after = file.metadata().map_err(|_| store_error())?;
    if before.len() != after.len()
        || before.modified().ok() != after.modified().ok()
        || bytes.len() != before.len() as usize
        || bytes.len() > maximum_bytes
    {
        return Err(store_error());
    }
    Ok(bytes)
}

pub(super) fn private_child_directory(parent: &Path, name: &str) -> Result<PathBuf, String> {
    validate_private_directory(parent)?;
    let path = parent.join(name);
    match fs::symlink_metadata(&path) {
        Ok(metadata) => {
            if !is_private_directory_metadata(&metadata) {
                return Err(store_error());
            }
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            fs::create_dir(&path).map_err(|_| store_error())?;
        }
        Err(_) => return Err(store_error()),
    }
    set_private_directory_permissions(&path)?;
    validate_private_directory(&path)?;
    sync_directory(parent)?;
    Ok(path)
}

pub(super) fn validate_private_directory(path: &Path) -> Result<(), String> {
    let metadata = fs::symlink_metadata(path).map_err(|_| store_error())?;
    if !is_private_directory_metadata(&metadata) {
        return Err(store_error());
    }
    Ok(())
}

pub(super) fn validate_optional_private_directory(path: &Path) -> Result<bool, String> {
    match fs::symlink_metadata(path) {
        Ok(metadata) if is_private_directory_metadata(&metadata) => Ok(true),
        Ok(_) => Err(store_error()),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(false),
        Err(_) => Err(store_error()),
    }
}

pub(super) fn is_private_directory_metadata(metadata: &fs::Metadata) -> bool {
    metadata.file_type().is_dir()
        && !metadata.file_type().is_symlink()
        && !is_windows_reparse_point(metadata)
}

pub(super) fn is_private_file_metadata(metadata: &fs::Metadata) -> bool {
    metadata.file_type().is_file()
        && !metadata.file_type().is_symlink()
        && !is_windows_reparse_point(metadata)
}

pub(super) use crate::secure_file::is_windows_reparse_point;

pub(super) fn set_private_directory_permissions(path: &Path) -> Result<(), String> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(path, fs::Permissions::from_mode(0o700)).map_err(|_| store_error())?;
    }
    #[cfg(not(unix))]
    let _ = path;
    Ok(())
}

pub(super) fn write_private_file(path: &Path, bytes: &[u8]) -> Result<(), String> {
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
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    let mut file = options.open(path).map_err(|_| store_error())?;
    file.write_all(bytes)
        .and_then(|_| file.sync_all())
        .map_err(|_| store_error())
}

pub(super) fn sync_directory(path: &Path) -> Result<(), String> {
    #[cfg(unix)]
    {
        File::open(path)
            .and_then(|directory| directory.sync_all())
            .map_err(|_| store_error())?;
    }
    #[cfg(not(unix))]
    let _ = path;
    Ok(())
}
