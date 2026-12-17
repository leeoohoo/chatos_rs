use super::*;

pub(super) fn create_project_transaction(
    app_data_directory: &Path,
    owner_user_id: &str,
    selection: &PendingSelection,
    name: &str,
    description: &str,
    project_type_key: &str,
) -> Result<CreatedLocalProject, String> {
    if selection.owner_user_id != owner_user_id {
        return Err(selection_expired());
    }
    let (canonical_root, _) = prepare_selected_directory(&selection.canonical_root)?;
    if canonical_root != selection.canonical_root {
        return Err("所选项目目录在保存前发生了变化，请重新选择。".into());
    }
    recover_project_creations(app_data_directory, owner_user_id)?;
    let connector_directory = connector_directory(app_data_directory)?;
    let database = connector_directory.join("Projects.sqlite3");
    let mut connection = open_project_registry(&database)?;
    let state = connector_state::read_owner_state(app_data_directory, owner_user_id)?;
    let workspace = select_workspace_grant(&state, owner_user_id, &canonical_root)?;
    reject_duplicate_project(
        &connection,
        &state,
        owner_user_id,
        &workspace,
        &canonical_root,
    )?;

    let created_at_unix_ms = unix_milliseconds()?;
    let project = JournalProject {
        id: uuid::Uuid::new_v4().to_string().to_lowercase(),
        name: name.to_owned(),
        description: description.to_owned(),
        project_type_key: project_type_key.to_owned(),
        created_at_unix_ms,
    };
    let journal = CreationJournal {
        schema_version: JOURNAL_SCHEMA_VERSION,
        owner_user_id: owner_user_id.to_owned(),
        workspace,
        project,
    };
    validate_journal(&journal)?;
    let journal_path = persist_journal(&connector_directory, &journal)?;
    if let Err(error) = insert_journal_project(&mut connection, &journal) {
        let _ = remove_journal(&journal_path);
        return Err(error);
    }
    if let Err(error) =
        ensure_workspace_grant(app_data_directory, owner_user_id, &journal.workspace)
    {
        return Err(format!(
            "项目已安全写入恢复队列，但文件夹授权尚未完成：{error}"
        ));
    }
    // Both authoritative stores are committed. A transient cleanup failure must not turn a
    // successful project into an apparent failure; recovery is idempotent and retries it.
    let _ = remove_journal(&journal_path);
    Ok(CreatedLocalProject {
        id: journal.project.id,
        name: journal.project.name,
        revision: 1,
        project_type_key: journal.project.project_type_key,
    })
}

pub(super) fn prepare_selected_directory(path: &Path) -> Result<(PathBuf, String), String> {
    if !path.is_absolute() {
        return Err(invalid_directory());
    }
    let metadata = fs::symlink_metadata(path).map_err(|_| invalid_directory())?;
    if !metadata.is_dir() || is_link_or_reparse_point(&metadata) {
        return Err("项目根目录不能是文件、符号链接或 Windows 重解析点。".into());
    }
    let canonical = fs::canonicalize(path).map_err(|_| invalid_directory())?;
    let canonical_text = canonical.to_str().ok_or_else(invalid_directory)?;
    if canonical_text.is_empty()
        || canonical_text.len() > 16_384
        || canonical_text.chars().any(char::is_control)
    {
        return Err(invalid_directory());
    }
    let canonical_metadata = fs::metadata(&canonical).map_err(|_| invalid_directory())?;
    if !canonical_metadata.is_dir() {
        return Err(invalid_directory());
    }
    let directory_name = canonical
        .file_name()
        .and_then(|value| value.to_str())
        .filter(|value| !value.trim().is_empty() && !value.chars().any(char::is_control))
        .map(str::to_owned)
        .unwrap_or_else(|| "所选磁盘根目录".into());
    Ok((canonical, directory_name))
}

#[cfg(windows)]
pub(super) fn is_link_or_reparse_point(metadata: &fs::Metadata) -> bool {
    use std::os::windows::fs::MetadataExt;
    metadata.file_type().is_symlink() || metadata.file_attributes() & 0x400 != 0
}

#[cfg(not(windows))]
pub(super) fn is_link_or_reparse_point(metadata: &fs::Metadata) -> bool {
    metadata.file_type().is_symlink()
}

pub(super) fn select_workspace_grant(
    state: &Map<String, Value>,
    owner_user_id: &str,
    canonical_root: &Path,
) -> Result<WorkspaceGrant, String> {
    let root_key = path_key(canonical_root)?;
    for workspace in workspace_grants(state)? {
        let existing = PathBuf::from(&workspace.absolute_root);
        if existing.is_absolute()
            && fs::canonicalize(&existing)
                .ok()
                .and_then(|path| path_key(&path).ok())
                .as_deref()
                == Some(root_key.as_str())
        {
            return Ok(workspace);
        }
    }
    let digest = sha256(&format!(
        "chatos.windows.workspace.id.v1\0{owner_user_id}\0{root_key}"
    ));
    let id = format!("windows-folder-{}", &digest[..32]);
    let fingerprint = sha256(&format!(
        "chatos.windows.workspace.fingerprint.v1\0{owner_user_id}\0{root_key}"
    ));
    Ok(WorkspaceGrant {
        id,
        absolute_root: canonical_root
            .to_str()
            .ok_or_else(invalid_directory)?
            .to_owned(),
        fingerprint,
    })
}

pub(super) fn reject_duplicate_project(
    connection: &Connection,
    state: &Map<String, Value>,
    owner_user_id: &str,
    selected_workspace: &WorkspaceGrant,
    canonical_root: &Path,
) -> Result<(), String> {
    let selected_key = path_key(canonical_root)?;
    let grants = workspace_grants(state)?;
    let mut statement = connection
        .prepare(
            "SELECT workspace_id, relative_root FROM local_project_records \
             WHERE owner_user_id = ?1 AND status IN ('active', 'archived')",
        )
        .map_err(|_| creation_error())?;
    let bindings = statement
        .query_map(params![owner_user_id], |row| {
            Ok(RegistryBinding {
                workspace_id: row.get(0)?,
                relative_root: row.get(1)?,
            })
        })
        .map_err(|_| creation_error())?
        .collect::<Result<Vec<_>, _>>()
        .map_err(|_| creation_error())?;
    for binding in bindings {
        if binding.workspace_id == selected_workspace.id && binding.relative_root.is_empty() {
            return Err(duplicate_project());
        }
        if resolved_binding_key(&binding, &grants).as_deref() == Some(selected_key.as_str()) {
            return Err(duplicate_project());
        }
    }
    Ok(())
}

pub(super) fn resolved_binding_key(
    binding: &RegistryBinding,
    grants: &[WorkspaceGrant],
) -> Option<String> {
    if !valid_relative_root(&binding.relative_root) {
        return None;
    }
    let workspace = grants
        .iter()
        .find(|workspace| workspace.id == binding.workspace_id)?;
    let root = fs::canonicalize(&workspace.absolute_root).ok()?;
    let candidate = if binding.relative_root.is_empty() {
        root.clone()
    } else {
        root.join(&binding.relative_root)
    };
    let resolved = fs::canonicalize(candidate).ok()?;
    if !resolved.starts_with(root) || !resolved.metadata().ok()?.is_dir() {
        return None;
    }
    path_key(&resolved).ok()
}

pub(super) fn insert_journal_project(
    connection: &mut Connection,
    journal: &CreationJournal,
) -> Result<(), String> {
    let transaction = connection
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .map_err(|_| creation_error())?;
    transaction
        .execute(
            "INSERT INTO local_project_records (owner_user_id, id, name, description, \
             workspace_id, relative_root, project_type_key, revision, status, \
             created_at_unix_ms, updated_at_unix_ms) \
             VALUES (?1, ?2, ?3, ?4, ?5, '', ?6, 1, 'active', ?7, ?7)",
            params![
                journal.owner_user_id,
                journal.project.id,
                journal.project.name,
                journal.project.description,
                journal.workspace.id,
                journal.project.project_type_key,
                journal.project.created_at_unix_ms,
            ],
        )
        .map_err(|_| creation_error())?;
    transaction.commit().map_err(|_| creation_error())
}

pub(super) fn ensure_journal_project(
    connection: &mut Connection,
    journal: &CreationJournal,
) -> Result<(), String> {
    let existing = connection
        .query_row(
            "SELECT name, description, workspace_id, relative_root, project_type_key, \
             revision, status, created_at_unix_ms, updated_at_unix_ms \
             FROM local_project_records WHERE owner_user_id = ?1 AND id = ?2",
            params![journal.owner_user_id, journal.project.id],
            |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, String>(1)?,
                    row.get::<_, String>(2)?,
                    row.get::<_, String>(3)?,
                    row.get::<_, String>(4)?,
                    row.get::<_, i64>(5)?,
                    row.get::<_, String>(6)?,
                    row.get::<_, i64>(7)?,
                    row.get::<_, i64>(8)?,
                ))
            },
        )
        .optional()
        .map_err(|_| creation_error())?;
    if let Some(existing) = existing {
        let expected = (
            journal.project.name.clone(),
            journal.project.description.clone(),
            journal.workspace.id.clone(),
            String::new(),
            journal.project.project_type_key.clone(),
            1,
            "active".to_owned(),
            journal.project.created_at_unix_ms,
            journal.project.created_at_unix_ms,
        );
        return if existing == expected {
            Ok(())
        } else {
            Err("项目创建恢复记录与本地注册表冲突。".into())
        };
    }
    insert_journal_project(connection, journal)
}
