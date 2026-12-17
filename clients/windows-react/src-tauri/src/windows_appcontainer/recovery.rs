use super::*;

pub(super) fn restore_tree_lease(journal: &DirectoryLeaseJournal) -> Result<(), String> {
    if journal.workspace_path_utf16.is_empty()
        || journal.workspace_path_utf16.contains(&0)
        || journal.sid_sddl.is_empty()
        || !journal.original_dacl_sddl.is_empty()
        || journal.entries.is_empty()
        || journal.entries.len() > MAXIMUM_LEASE_TREE_ENTRIES
    {
        return Err("The workspace ACL tree journal is invalid.".to_owned());
    }
    let workspace = PathBuf::from(OsString::from_wide(&journal.workspace_path_utf16));
    if !workspace.is_absolute() {
        return Err("The workspace ACL tree journal root is invalid.".to_owned());
    }
    if journal.version != 3 && !journal.parent_entries.is_empty() {
        return Err("The workspace ACL parent journal is unsupported for this version.".to_owned());
    }
    let sid = LocalSid::from_sddl(&journal.sid_sddl)?;
    let restore_parent_entries = || -> Result<(), String> {
        let expected_parent = workspace
            .parent()
            .ok_or_else(|| "The workspace ACL tree has no parent directory.".to_owned())?;
        for entry in &journal.parent_entries {
            if entry.path_utf16.is_empty()
                || entry.path_utf16.contains(&0)
                || entry.original_dacl_sddl.is_empty()
            {
                return Err("The workspace ACL parent journal entry is invalid.".to_owned());
            }
            if journal.version == 3
                && (entry.volume_serial_number.is_none() || entry.file_index.is_none())
            {
                return Err("The workspace ACL parent journal identity is invalid.".to_owned());
            }
            let path = PathBuf::from(OsString::from_wide(&entry.path_utf16));
            if !path.is_absolute()
                || std::fs::canonicalize(&path).ok().as_deref()
                    != std::fs::canonicalize(expected_parent).ok().as_deref()
            {
                return Err("The workspace ACL parent journal path is invalid.".to_owned());
            }
            let current = open_acl_handle(&path)?;
            if !current.is_directory
                || (journal.version == 3
                    && current.identity
                        != (FileIdentity {
                            volume_serial_number: entry.volume_serial_number.unwrap(),
                            file_index: entry.file_index.unwrap(),
                        }))
            {
                return Err("The workspace ACL parent changed identity.".to_owned());
            }
            revoke_sid_access_handle(&current.file, sid.0, true)?;
        }
        Ok(())
    };
    match std::fs::symlink_metadata(&workspace) {
        Ok(metadata) => {
            if !metadata.is_dir() || is_reparse_point(&metadata) {
                return Err("The workspace ACL tree journal root is invalid.".to_owned());
            }
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            restore_parent_entries()?;
            return Ok(());
        }
        Err(error) => {
            return Err(format!(
                "Inspecting the workspace ACL recovery root failed: {error}"
            ))
        }
    }
    let workspace = std::fs::canonicalize(&workspace)
        .map_err(|error| format!("Resolving the workspace ACL recovery root failed: {error}"))?;
    restore_parent_entries()?;
    let mut original_paths = HashSet::with_capacity(journal.entries.len());
    let mut restored_entries = Vec::with_capacity(journal.entries.len());
    for entry in &journal.entries {
        if entry.original_dacl_sddl.is_empty() || entry.relative_path_utf16.contains(&0) {
            return Err("The workspace ACL tree journal entry is invalid.".to_owned());
        }
        let relative = PathBuf::from(OsString::from_wide(&entry.relative_path_utf16));
        if !safe_relative_lease_path(&relative) {
            return Err("The workspace ACL tree journal path is invalid.".to_owned());
        }
        if !original_paths.insert(relative.clone()) {
            return Err("The workspace ACL tree journal contains duplicate paths.".to_owned());
        }
        if journal.version == 3
            && (entry.volume_serial_number.is_none() || entry.file_index.is_none())
        {
            return Err("The workspace ACL tree journal identity is invalid.".to_owned());
        }
        restored_entries.push((relative, entry));
    }
    if !original_paths.contains(Path::new("")) {
        return Err("The workspace ACL tree journal does not contain its root.".to_owned());
    }
    if !journal
        .entries
        .iter()
        .any(|entry| entry.relative_path_utf16.is_empty() && entry.is_directory)
    {
        return Err("The workspace ACL tree journal root entry is invalid.".to_owned());
    }

    let current_before_restore = lease_tree_handles(&workspace)?;
    let mut current_by_path = current_before_restore
        .iter()
        .enumerate()
        .map(|(index, entry)| {
            entry
                .path
                .strip_prefix(&workspace)
                .map(|relative| (relative.to_owned(), index))
                .map_err(|_| "The workspace ACL recovery tree escaped its root.".to_owned())
        })
        .collect::<Result<HashMap<_, _>, _>>()?;

    let mut matched_entries = Vec::with_capacity(restored_entries.len());
    for (relative, journal_entry) in &restored_entries {
        if let Some(index) = current_by_path.remove(relative) {
            let current = &current_before_restore[index];
            if current.is_directory != journal_entry.is_directory {
                return Err("A workspace ACL recovery entry changed type.".to_owned());
            }
            if journal.version == 3
                && current.identity
                    != (FileIdentity {
                        volume_serial_number: journal_entry.volume_serial_number.unwrap(),
                        file_index: journal_entry.file_index.unwrap(),
                    })
            {
                return Err("A workspace ACL recovery entry changed identity.".to_owned());
            }
            matched_entries.push((index, *journal_entry));
        }
    }

    for (index, journal_entry) in matched_entries {
        restore_dacl_from_sddl_handle(
            &current_before_restore[index].file,
            &journal_entry.original_dacl_sddl,
        )?;
    }

    for (_, index) in current_by_path {
        let current = &current_before_restore[index];
        let relative = current
            .path
            .strip_prefix(&workspace)
            .map_err(|_| "The workspace ACL recovery tree escaped its root.".to_owned())?;
        if !original_paths.contains(relative) {
            revoke_sid_access_handle(&current.file, sid.0, current.is_directory)?;
        }
    }
    Ok(())
}

pub(super) fn safe_relative_lease_path(path: &Path) -> bool {
    path.as_os_str().is_empty()
        || (!path.is_absolute()
            && path
                .components()
                .all(|component| matches!(component, std::path::Component::Normal(_))))
}

pub(super) fn lease_tree_handles(root: &Path) -> Result<Vec<LeaseTreeHandle>, String> {
    let root_entry = open_acl_handle(root)?;
    if !root_entry.is_directory {
        return Err("The workspace ACL tree root is invalid.".to_owned());
    }
    let root_final_path = final_path_from_handle(&root_entry.file)?;
    let mut result = vec![root_entry];
    let mut pending = vec![root.to_owned()];
    while let Some(directory) = pending.pop() {
        let remaining = MAXIMUM_LEASE_TREE_ENTRIES.saturating_sub(result.len());
        let mut children = Vec::new();
        for child in std::fs::read_dir(&directory)
            .map_err(|error| format!("Reading the workspace ACL tree failed: {error}"))?
        {
            if children.len() >= remaining {
                return Err("The workspace ACL tree exceeds its entry limit.".to_owned());
            }
            children.push(
                child.map_err(|error| format!("Reading the workspace ACL tree failed: {error}"))?,
            );
        }
        children.sort_by_key(std::fs::DirEntry::file_name);
        for child in children {
            let path = child.path();
            // A reparse point below an otherwise regular workspace is not part of the
            // workspace ACL lease.  Do not follow it or grant the AppContainer SID access to
            // the link target; ignoring the entry lets ordinary Git/workspace operations keep
            // working when repositories contain package-manager junctions (for example
            // node_modules links).  A reparse workspace root is still rejected above, and a
            // reparse race between this metadata check and opening the handle fails closed.
            let metadata = std::fs::symlink_metadata(&path)
                .map_err(|error| format!("Reading the workspace ACL tree failed: {error}"))?;
            if is_reparse_point(&metadata) {
                continue;
            }
            if metadata.is_dir()
                && path
                    .file_name()
                    .and_then(|name| name.to_str())
                    .is_some_and(|name| IGNORED_WORKSPACE_LEASE_DIRECTORIES.contains(&name))
            {
                continue;
            }
            let entry = open_acl_handle(&path)?;
            let final_path = final_path_from_handle(&entry.file)?;
            if !final_path.starts_with(&root_final_path) || final_path == root_final_path {
                return Err("The workspace ACL tree handle escaped its root.".to_owned());
            }
            let is_directory = entry.is_directory;
            result.push(entry);
            if is_directory {
                pending.push(path);
            }
        }
    }
    result.sort_by(|left, right| {
        right
            .is_directory
            .cmp(&left.is_directory)
            .then_with(|| {
                left.path
                    .components()
                    .count()
                    .cmp(&right.path.components().count())
            })
            .then_with(|| left.path.cmp(&right.path))
    });
    Ok(result)
}
