use super::*;

pub(super) fn ensure_workspace_grant(
    app_data_directory: &Path,
    owner_user_id: &str,
    grant: &WorkspaceGrant,
) -> Result<(), String> {
    connector_state::update_owner_state(app_data_directory, owner_user_id, |state| {
        let values = state
            .entry("workspaces")
            .or_insert_with(|| Value::Array(Vec::new()))
            .as_array_mut()
            .ok_or_else(creation_error)?;
        let mut matched = false;
        let grant_key = path_key(Path::new(&grant.absolute_root))?;
        for value in values.iter() {
            let existing: WorkspaceGrant =
                serde_json::from_value(value.clone()).map_err(|_| creation_error())?;
            if existing.id == grant.id {
                if existing != *grant {
                    return Err("文件夹授权标识发生冲突。".into());
                }
                matched = true;
            } else if path_key(Path::new(&existing.absolute_root)).ok().as_deref()
                == Some(grant_key.as_str())
            {
                return Err("文件夹授权路径发生冲突。".into());
            }
        }
        if !matched {
            if values.len() >= 1_024 {
                return Err("本机文件夹授权数量已达上限。".into());
            }
            values.push(json!(grant));
        }
        Ok(())
    })
}

pub(super) fn workspace_grants(state: &Map<String, Value>) -> Result<Vec<WorkspaceGrant>, String> {
    state
        .get("workspaces")
        .and_then(Value::as_array)
        .ok_or_else(creation_error)?
        .iter()
        .map(|value| serde_json::from_value(value.clone()).map_err(|_| creation_error()))
        .collect()
}

pub(super) fn persist_journal(
    connector_directory: &Path,
    journal: &CreationJournal,
) -> Result<PathBuf, String> {
    let directory = journal_directory(connector_directory)?;
    let path = directory.join(format!("{}.json", journal.project.id));
    if path.exists() {
        return Err(creation_error());
    }
    let mut bytes = serde_json::to_vec_pretty(journal).map_err(|_| creation_error())?;
    bytes.push(b'\n');
    if bytes.len() as u64 > MAXIMUM_JOURNAL_BYTES {
        return Err(creation_error());
    }
    create_owned_file(&directory, &path, ".project-creation-", &bytes)
        .map_err(|_| creation_error())?;
    Ok(path)
}

pub(super) fn load_journals(directory: &Path) -> Result<Vec<(PathBuf, CreationJournal)>, String> {
    let mut paths = Vec::with_capacity(MAXIMUM_JOURNALS);
    for (visited, entry) in fs::read_dir(directory)
        .map_err(|_| creation_error())?
        .enumerate()
    {
        if visited >= MAXIMUM_JOURNAL_DIRECTORY_ENTRIES {
            return Err("项目创建恢复记录过多。".into());
        }
        let entry = entry.map_err(|_| creation_error())?;
        let path = entry.path();
        if path.extension().and_then(|value| value.to_str()) != Some("json") {
            continue;
        }
        if paths.len() >= MAXIMUM_JOURNALS {
            return Err("项目创建恢复记录过多。".into());
        }
        paths.push(path);
    }
    paths.sort();
    paths
        .into_iter()
        .map(|path| {
            let metadata = fs::symlink_metadata(&path).map_err(|_| creation_error())?;
            if !metadata.is_file()
                || is_link_or_reparse_point(&metadata)
                || metadata.len() > MAXIMUM_JOURNAL_BYTES
            {
                return Err(creation_error());
            }
            let mut bytes = Vec::with_capacity(metadata.len() as usize);
            let mut options = OpenOptions::new();
            options.read(true);
            #[cfg(windows)]
            {
                use std::os::windows::fs::OpenOptionsExt;
                const FILE_FLAG_OPEN_REPARSE_POINT: u32 = 0x0020_0000;
                options
                    .share_mode(0)
                    .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT);
            }
            options
                .open(&path)
                .and_then(|file| file.take(MAXIMUM_JOURNAL_BYTES + 1).read_to_end(&mut bytes))
                .map_err(|_| creation_error())?;
            if bytes.len() as u64 > MAXIMUM_JOURNAL_BYTES {
                return Err(creation_error());
            }
            let journal = serde_json::from_slice(&bytes).map_err(|_| creation_error())?;
            Ok((path, journal))
        })
        .collect()
}

pub(super) fn remove_journal(path: &Path) -> Result<(), String> {
    fs::remove_file(path).map_err(|_| creation_error())
}

pub(super) fn connector_directory(app_data_directory: &Path) -> Result<PathBuf, String> {
    ensure_owned_directory(app_data_directory).map_err(|_| creation_error())?;
    validate_private_directory(app_data_directory)?;
    let app_data = fs::canonicalize(app_data_directory).map_err(|_| creation_error())?;
    let connector = app_data.join("NativeConnector");
    ensure_owned_directory(&connector).map_err(|_| creation_error())?;
    validate_private_directory(&connector)?;
    let connector = fs::canonicalize(connector).map_err(|_| creation_error())?;
    if !connector.starts_with(app_data) {
        return Err(creation_error());
    }
    Ok(connector)
}

pub(super) fn journal_directory(connector_directory: &Path) -> Result<PathBuf, String> {
    let canonical_connector =
        fs::canonicalize(connector_directory).map_err(|_| creation_error())?;
    let requested = canonical_connector.join("ProjectCreationJournal");
    ensure_owned_directory(&requested).map_err(|_| creation_error())?;
    validate_private_directory(&requested)?;
    let canonical = fs::canonicalize(requested).map_err(|_| creation_error())?;
    if !canonical.starts_with(canonical_connector) {
        return Err(creation_error());
    }
    Ok(canonical)
}

pub(super) fn validate_private_directory(path: &Path) -> Result<(), String> {
    let metadata = fs::symlink_metadata(path).map_err(|_| creation_error())?;
    if !metadata.is_dir() || is_link_or_reparse_point(&metadata) {
        Err(creation_error())
    } else {
        Ok(())
    }
}

pub(super) fn validate_journal(journal: &CreationJournal) -> Result<(), String> {
    if journal.schema_version != JOURNAL_SCHEMA_VERSION {
        return Err(creation_error());
    }
    validate_owner(&journal.owner_user_id)?;
    validate_route_identifier(&journal.workspace.id, "workspaceId")?;
    validate_route_identifier(&journal.project.id, "projectId")?;
    if validate_project_name(journal.project.name.clone())? != journal.project.name
        || validate_project_description(journal.project.description.clone())?
            != journal.project.description
    {
        return Err(creation_error());
    }
    validate_project_type(&journal.project.project_type_key)?;
    if journal.project.created_at_unix_ms < 0
        || journal.workspace.fingerprint.len() != 64
        || !journal
            .workspace
            .fingerprint
            .bytes()
            .all(|value| value.is_ascii_hexdigit())
    {
        return Err(creation_error());
    }
    let root = Path::new(&journal.workspace.absolute_root);
    if !root.is_absolute()
        || journal.workspace.absolute_root.is_empty()
        || journal.workspace.absolute_root.len() > 16_384
        || journal
            .workspace
            .absolute_root
            .chars()
            .any(char::is_control)
    {
        return Err(creation_error());
    }
    Ok(())
}
