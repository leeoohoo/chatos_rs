use super::*;

impl WorkspaceLeaseManager {
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn run_workspace_command(
        &self,
        workspace: &Path,
        executable: &Path,
        arguments: &[String],
        access: WorkspaceAccess,
        network_policy: &str,
        environment: &[(OsString, OsString)],
        timeout: Duration,
        maximum_output_bytes: usize,
    ) -> Result<SandboxedCommandOutput, String> {
        if maximum_output_bytes == 0 || maximum_output_bytes > 64 * 1_024 * 1_024 {
            return Err("The AppContainer process output limit is invalid.".to_owned());
        }
        let profile = AppContainerProfile::create_journaled(&self.profile_journal_root)?;
        let lease = self.grant(workspace, profile.sid, access)?;
        let command_line = build_windows_command_line(executable.as_os_str(), arguments)?;
        let mut environment = build_environment_block(environment)?;
        let process = profile.run_captured(
            executable,
            &command_line,
            workspace,
            timeout,
            NetworkAccess::from_policy(network_policy)?,
            Some(&mut environment),
            maximum_output_bytes,
        );
        let restored = lease.restore();
        match (process, restored) {
            (Ok(process), Ok(())) if process.capability_policy_verified => {
                Ok(SandboxedCommandOutput {
                    exit_code: i32::try_from(process.exit_code).unwrap_or(-1),
                    stdout: process.stdout,
                    stderr: process.stderr,
                })
            }
            (Ok(_), Ok(())) => Err(
                "The AppContainer runtime process capability policy was not verified.".to_owned(),
            ),
            (Err(process), Ok(())) => Err(process),
            (Ok(_), Err(restore)) => Err(format!(
                "Restoring the AppContainer runtime workspace failed: {restore}"
            )),
            (Err(process), Err(restore)) => Err(format!(
                "{process} Restoring the AppContainer runtime workspace also failed: {restore}"
            )),
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub(crate) fn spawn_workspace_command(
        &self,
        workspace: &Path,
        executable: &Path,
        arguments: &[String],
        access: WorkspaceAccess,
        network_policy: &str,
        environment: &[(OsString, OsString)],
    ) -> Result<SandboxedChild, String> {
        self.spawn_workspace_command_with_leases(
            workspace,
            executable,
            arguments,
            &[(workspace.to_owned(), access)],
            network_policy,
            environment,
        )
    }

    pub fn spawn_workspace_command_with_leases(
        &self,
        current_directory: &Path,
        executable: &Path,
        arguments: &[String],
        workspace_leases: &[(PathBuf, WorkspaceAccess)],
        network_policy: &str,
        environment: &[(OsString, OsString)],
    ) -> Result<SandboxedChild, String> {
        if workspace_leases.is_empty() || workspace_leases.len() > 16 {
            return Err("The interactive AppContainer workspace lease set is invalid.".to_owned());
        }
        let mut canonical_leases: Vec<(PathBuf, WorkspaceAccess)> =
            Vec::with_capacity(workspace_leases.len());
        for (workspace, access) in workspace_leases {
            let workspace = std::fs::canonicalize(workspace).map_err(|error| {
                format!("Resolving an interactive AppContainer workspace failed: {error}")
            })?;
            if !workspace.is_dir()
                || canonical_leases.iter().any(|(existing, _)| {
                    workspace.starts_with(existing) || existing.starts_with(&workspace)
                })
            {
                return Err(
                    "The interactive AppContainer workspace leases overlap or are invalid."
                        .to_owned(),
                );
            }
            canonical_leases.push((workspace, *access));
        }
        let current_directory = std::fs::canonicalize(current_directory).map_err(|error| {
            format!("Resolving the interactive AppContainer working directory failed: {error}")
        })?;
        if !current_directory.is_dir()
            || !canonical_leases
                .iter()
                .any(|(workspace, _)| current_directory.starts_with(workspace))
        {
            return Err(
                "The interactive AppContainer working directory is outside its leases.".to_owned(),
            );
        }
        let command_line = build_windows_command_line(executable.as_os_str(), arguments)?;
        let mut environment = build_environment_block(environment)?;
        let network_access = NetworkAccess::from_policy(network_policy)?;
        let profile = AppContainerProfile::create_journaled(&self.profile_journal_root)?;
        let mut leases = Vec::with_capacity(canonical_leases.len());
        for (workspace, access) in &canonical_leases {
            leases.push(self.grant(workspace, profile.sid, *access)?);
        }
        let process = profile.spawn_interactive(
            executable,
            &command_line,
            &current_directory,
            network_access,
            Some(&mut environment),
        );
        match process {
            Ok(process) => Ok(SandboxedChild {
                termination: process.termination,
                process: process.process,
                stdin: Some(process.stdin),
                stdout: Some(process.stdout),
                stderr: Some(process.stderr),
                leases,
                _profile: profile,
            }),
            Err(process) => match restore_directory_leases(leases) {
                Ok(()) => Err(process),
                Err(restore) => Err(format!(
                    "{process} Restoring the interactive AppContainer workspace also failed: {restore}"
                )),
            },
        }
    }

    pub(super) fn grant(
        &self,
        workspace: &Path,
        sid: PSID,
        access: WorkspaceAccess,
    ) -> Result<DirectoryLease, String> {
        let workspace = std::fs::canonicalize(workspace)
            .map_err(|error| format!("Resolving the AppContainer workspace failed: {error}"))?;
        if !workspace.is_dir() {
            return Err("The AppContainer workspace is not a directory.".to_owned());
        }
        {
            let mut active = self.active_workspaces.lock().map_err(|_| {
                "The AppContainer workspace lease registry is unavailable.".to_owned()
            })?;
            if !active.insert(workspace.clone()) {
                return Err("The AppContainer workspace already has an active lease.".to_owned());
            }
        }
        let journal_path = self
            .journal_root
            .join(format!("{}.json", uuid::Uuid::new_v4()));
        match DirectoryLease::grant(
            &workspace,
            sid,
            access,
            &journal_path,
            self.active_workspaces.clone(),
        ) {
            Ok(lease) => Ok(lease),
            Err(error) => {
                if let Ok(mut active) = self.active_workspaces.lock() {
                    active.remove(&workspace);
                }
                Err(error)
            }
        }
    }

    pub(super) fn recover_all(&self) -> Result<usize, String> {
        let mut entries = Vec::new();
        for (visited, entry) in std::fs::read_dir(&self.journal_root)
            .map_err(|error| format!("Reading AppContainer workspace leases failed: {error}"))?
            .enumerate()
        {
            if visited >= MAXIMUM_LEASE_JOURNAL_ENTRIES {
                return Err(
                    "Too many AppContainer workspace lease records require recovery.".to_owned(),
                );
            }
            entries.push(entry.map_err(|error| {
                format!("Reading AppContainer workspace leases failed: {error}")
            })?);
        }
        entries.sort_by_key(std::fs::DirEntry::file_name);
        let mut recovered = 0;
        for entry in entries {
            let file_type = entry.file_type().map_err(|error| {
                format!("Inspecting an AppContainer workspace lease failed: {error}")
            })?;
            if !file_type.is_file() {
                return Err("The AppContainer workspace lease directory is invalid.".to_owned());
            }
            let path = entry.path();
            let name = entry.file_name();
            if canonical_uuid_name(&name, WORKSPACE_JOURNAL_TEMPORARY_PREFIX, ".tmp")
                || canonical_uuid_name(&name, "", ".tmp")
            {
                std::fs::remove_file(&path).map_err(|error| {
                    format!("Removing an incomplete workspace lease journal failed: {error}")
                })?;
            } else if path.extension().and_then(|value| value.to_str()) == Some("json") {
                DirectoryLease::recover(&path)?;
                recovered += 1;
            } else {
                return Err(
                    "The AppContainer workspace lease directory contains an unknown record."
                        .to_owned(),
                );
            }
        }
        Ok(recovered)
    }

    pub(super) fn recover_profiles(&self) -> Result<usize, String> {
        let mut entries = Vec::new();
        for (visited, entry) in std::fs::read_dir(&self.profile_journal_root)
            .map_err(|error| format!("Reading AppContainer profile leases failed: {error}"))?
            .enumerate()
        {
            if visited >= MAXIMUM_LEASE_JOURNAL_ENTRIES {
                return Err("Too many AppContainer profile leases require recovery.".to_owned());
            }
            entries.push(
                entry.map_err(|error| {
                    format!("Reading AppContainer profile leases failed: {error}")
                })?,
            );
        }
        entries.sort_by_key(std::fs::DirEntry::file_name);
        let mut recovered = 0;
        for entry in entries {
            let file_type = entry.file_type().map_err(|error| {
                format!("Inspecting an AppContainer profile lease failed: {error}")
            })?;
            if !file_type.is_file() {
                return Err("The AppContainer profile lease directory is invalid.".to_owned());
            }
            let path = entry.path();
            let name = entry.file_name();
            if canonical_uuid_name(&name, PROFILE_JOURNAL_TEMPORARY_PREFIX, ".tmp")
                || canonical_uuid_name(&name, "", ".tmp")
            {
                std::fs::remove_file(&path).map_err(|error| {
                    format!("Removing an incomplete AppContainer profile lease failed: {error}")
                })?;
            } else if canonical_uuid_name(&name, "", ".json") {
                recover_profile_journal(&path)?;
                recovered += 1;
            } else {
                return Err(
                    "The AppContainer profile lease directory contains an unknown record."
                        .to_owned(),
                );
            }
        }
        Ok(recovered)
    }
}
