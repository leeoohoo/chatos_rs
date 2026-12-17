use super::*;

pub(super) struct DirectoryLease {
    pub(super) workspace: PathBuf,
    pub(super) journal_path: PathBuf,
    pub(super) active_workspaces: Arc<Mutex<HashSet<PathBuf>>>,
    pub(super) entries: Vec<LiveLeaseEntry>,
    pub(super) parent_entries: Vec<LiveLeaseEntry>,
    pub(super) sid_sddl: String,
    pub(super) restored: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub(super) struct FileIdentity {
    pub(super) volume_serial_number: u32,
    pub(super) file_index: u64,
}

pub(super) struct LeaseTreeHandle {
    pub(super) path: PathBuf,
    pub(super) is_directory: bool,
    pub(super) identity: FileIdentity,
    pub(super) file: File,
}

pub(super) struct LiveLeaseEntry {
    pub(super) original_dacl_sddl: String,
    pub(super) identity: FileIdentity,
    pub(super) file: File,
}

#[derive(serde::Deserialize, serde::Serialize)]
#[serde(deny_unknown_fields)]
pub(super) struct DirectoryLeaseJournal {
    pub(super) version: u32,
    pub(super) access: WorkspaceAccess,
    pub(super) workspace_path_utf16: Vec<u16>,
    #[serde(default)]
    pub(super) original_dacl_sddl: String,
    #[serde(default)]
    pub(super) sid_sddl: String,
    #[serde(default)]
    pub(super) entries: Vec<DirectoryLeaseJournalEntry>,
    #[serde(default)]
    pub(super) parent_entries: Vec<DirectoryLeaseParentJournalEntry>,
}

#[derive(serde::Deserialize, serde::Serialize)]
#[serde(deny_unknown_fields)]
pub(super) struct DirectoryLeaseJournalEntry {
    pub(super) relative_path_utf16: Vec<u16>,
    pub(super) original_dacl_sddl: String,
    pub(super) is_directory: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) volume_serial_number: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) file_index: Option<u64>,
}

#[derive(serde::Deserialize, serde::Serialize)]
#[serde(deny_unknown_fields)]
pub(super) struct DirectoryLeaseParentJournalEntry {
    pub(super) path_utf16: Vec<u16>,
    pub(super) original_dacl_sddl: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) volume_serial_number: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) file_index: Option<u64>,
}

#[derive(serde::Deserialize, serde::Serialize)]
#[serde(deny_unknown_fields)]
pub(super) struct ProfileLeaseJournal {
    pub(super) version: u32,
    pub(super) profile_name: String,
}

impl DirectoryLease {
    pub(super) fn grant(
        path: &Path,
        sid: PSID,
        access: WorkspaceAccess,
        journal_path: &Path,
        active_workspaces: Arc<Mutex<HashSet<PathBuf>>>,
    ) -> Result<Self, String> {
        if journal_path.exists() {
            Self::recover(journal_path)?;
        }
        let tree = lease_tree_handles(path)?;
        let parent = path
            .parent()
            .ok_or_else(|| "The workspace ACL tree has no parent directory.".to_owned())?;
        let parent = open_acl_handle(parent)?;
        if !parent.is_directory {
            return Err("The workspace ACL tree parent is not a directory.".to_owned());
        }
        let mut entries = Vec::with_capacity(tree.len());
        for entry in &tree {
            let relative = entry
                .path
                .strip_prefix(path)
                .map_err(|_| "The workspace ACL lease tree escaped its root.".to_owned())?;
            entries.push(DirectoryLeaseJournalEntry {
                relative_path_utf16: relative.as_os_str().encode_wide().collect(),
                original_dacl_sddl: read_dacl_sddl_handle(&entry.file)?,
                is_directory: entry.is_directory,
                volume_serial_number: Some(entry.identity.volume_serial_number),
                file_index: Some(entry.identity.file_index),
            });
        }
        let parent_entries = vec![DirectoryLeaseParentJournalEntry {
            path_utf16: parent.path.as_os_str().encode_wide().collect(),
            original_dacl_sddl: read_dacl_sddl_handle(&parent.file)?,
            volume_serial_number: Some(parent.identity.volume_serial_number),
            file_index: Some(parent.identity.file_index),
        }];
        let parent_original_dacl_sddl = parent_entries[0].original_dacl_sddl.clone();
        let sid_sddl = sid_to_sddl(sid)?;
        let journal = DirectoryLeaseJournal {
            version: 3,
            access,
            workspace_path_utf16: path.as_os_str().encode_wide().collect(),
            original_dacl_sddl: String::new(),
            sid_sddl: sid_sddl.clone(),
            entries,
            parent_entries,
        };
        write_lease_journal(journal_path, &journal)?;

        for (granted, entry) in tree.iter().enumerate() {
            if let Err(failure) =
                grant_sid_access_handle(&entry.file, sid, access, entry.is_directory)
            {
                let restore_result = tree[..granted]
                    .iter()
                    .zip(journal.entries[..granted].iter())
                    .try_for_each(|(tree_entry, journal_entry)| {
                        restore_dacl_from_sddl_handle(
                            &tree_entry.file,
                            &journal_entry.original_dacl_sddl,
                        )
                    });
                if restore_result.is_ok() {
                    let _ = std::fs::remove_file(journal_path);
                    return Err(failure);
                }
                return Err(format!(
                    "{failure} Restoring the partial workspace ACL lease also failed: {}",
                    restore_result.unwrap_err()
                ));
            }
        }
        if let Err(failure) = grant_sid_traverse_access_handle(&parent.file, sid) {
            let restore_result = tree.iter().zip(journal.entries.iter()).try_for_each(
                |(tree_entry, journal_entry)| {
                    restore_dacl_from_sddl_handle(
                        &tree_entry.file,
                        &journal_entry.original_dacl_sddl,
                    )
                },
            );
            if restore_result.is_ok() {
                let _ = std::fs::remove_file(journal_path);
                return Err(failure);
            }
            return Err(format!(
                "{failure} Restoring the partial workspace ACL lease also failed: {}",
                restore_result.unwrap_err()
            ));
        }
        let live_entries = tree
            .into_iter()
            .zip(journal.entries)
            .map(|(tree_entry, journal_entry)| LiveLeaseEntry {
                original_dacl_sddl: journal_entry.original_dacl_sddl,
                identity: tree_entry.identity,
                file: tree_entry.file,
            })
            .collect();
        let live_parent_entries = vec![LiveLeaseEntry {
            original_dacl_sddl: parent_original_dacl_sddl,
            identity: parent.identity,
            file: parent.file,
        }];
        Ok(Self {
            workspace: path.to_owned(),
            journal_path: journal_path.to_owned(),
            active_workspaces,
            entries: live_entries,
            parent_entries: live_parent_entries,
            sid_sddl,
            restored: false,
        })
    }

    pub(super) fn recover(journal_path: &Path) -> Result<(), String> {
        restore_lease_journal(journal_path)
    }

    pub(super) fn restore(mut self) -> Result<(), String> {
        self.restore_inner()
    }

    pub(super) fn abandon_for_recovery(mut self) {
        self.restored = true;
        self.release_active_workspace();
    }

    pub(super) fn restore_inner(&mut self) -> Result<(), String> {
        if self.restored {
            return Ok(());
        }
        for entry in &self.entries {
            restore_dacl_from_sddl_handle(&entry.file, &entry.original_dacl_sddl)?;
        }
        let sid = LocalSid::from_sddl(&self.sid_sddl)?;
        for entry in &self.parent_entries {
            revoke_sid_access_handle(&entry.file, sid.0, true)?;
        }
        let original_identities = self
            .entries
            .iter()
            .map(|entry| entry.identity)
            .collect::<HashSet<_>>();
        let root = self
            .entries
            .first()
            .ok_or_else(|| "The live workspace ACL lease has no root handle.".to_owned())?;
        let current_workspace = final_path_from_handle(&root.file)?;
        let current = lease_tree_handles(&current_workspace)?;
        for entry in current {
            if !original_identities.contains(&entry.identity) {
                revoke_sid_access_handle(&entry.file, sid.0, entry.is_directory)?;
            }
        }
        std::fs::remove_file(&self.journal_path).map_err(|error| {
            format!("Removing the restored workspace ACL journal failed: {error}")
        })?;
        self.restored = true;
        self.release_active_workspace();
        Ok(())
    }

    pub(super) fn release_active_workspace(&self) {
        if let Ok(mut active) = self.active_workspaces.lock() {
            active.remove(&self.workspace);
        }
    }
}

impl Drop for DirectoryLease {
    fn drop(&mut self) {
        let _ = self.restore_inner();
    }
}

pub(super) fn restore_directory_leases(mut leases: Vec<DirectoryLease>) -> Result<(), String> {
    let mut failures = Vec::new();
    while let Some(lease) = leases.pop() {
        if let Err(error) = lease.restore() {
            failures.push(error);
        }
    }
    if failures.is_empty() {
        Ok(())
    } else {
        Err(failures.join(" "))
    }
}

pub(super) fn restore_lease_journal(journal_path: &Path) -> Result<(), String> {
    let mut bytes = Vec::with_capacity(MAXIMUM_LEASE_JOURNAL_BYTES + 1);
    File::open(journal_path)
        .map_err(|error| format!("Reading the workspace ACL journal failed: {error}"))?
        .take(MAXIMUM_LEASE_JOURNAL_BYTES as u64 + 1)
        .read_to_end(&mut bytes)
        .map_err(|error| format!("Reading the workspace ACL journal failed: {error}"))?;
    if bytes.len() > MAXIMUM_LEASE_JOURNAL_BYTES {
        return Err("The workspace ACL journal exceeds its safety limit.".to_owned());
    }
    let journal: DirectoryLeaseJournal = serde_json::from_slice(&bytes)
        .map_err(|error| format!("Parsing the workspace ACL journal failed: {error}"))?;
    match journal.version {
        1 => {
            if journal.workspace_path_utf16.is_empty()
                || journal.workspace_path_utf16.contains(&0)
                || journal.original_dacl_sddl.is_empty()
                || !journal.entries.is_empty()
                || !journal.sid_sddl.is_empty()
            {
                return Err("The workspace ACL journal is invalid.".to_owned());
            }
            let workspace = PathBuf::from(OsString::from_wide(&journal.workspace_path_utf16));
            if !workspace.is_absolute() {
                return Err("The workspace ACL journal root is invalid.".to_owned());
            }
            match std::fs::symlink_metadata(&workspace) {
                Ok(metadata) => {
                    if !metadata.is_dir() || is_reparse_point(&metadata) {
                        return Err("The workspace ACL journal root is invalid.".to_owned());
                    }
                    restore_dacl_from_sddl(&workspace, &journal.original_dacl_sddl)?;
                }
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
                Err(error) => {
                    return Err(format!(
                        "Inspecting the workspace ACL journal root failed: {error}"
                    ))
                }
            }
        }
        2 | 3 => restore_tree_lease(&journal)?,
        _ => return Err("The workspace ACL journal version is unsupported.".to_owned()),
    }
    std::fs::remove_file(journal_path)
        .map_err(|error| format!("Removing the restored workspace ACL journal failed: {error}"))
}
