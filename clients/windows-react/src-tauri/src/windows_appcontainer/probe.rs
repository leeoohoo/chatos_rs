use super::*;

pub(crate) fn probe_isolation() -> Result<AppContainerProbe, String> {
    PROBE.get_or_init(run_probe).clone()
}

pub(super) fn run_probe() -> Result<AppContainerProbe, String> {
    let scratch = ProbeScratch::create()?;
    let filesystem_probe = scratch.child("filesystem")?;
    let protected_file = filesystem_probe.join("host-only.txt");
    std::fs::write(&protected_file, b"host-only")
        .map_err(|error| format!("无法写入 AppContainer 探测文件：{error}"))?;

    let system_root =
        std::env::var_os("SystemRoot").ok_or_else(|| "Windows SystemRoot 不可用。".to_owned())?;
    let reader = Path::new(&system_root).join("System32").join("findstr.exe");
    if !reader.is_file() {
        return Err("Windows findstr.exe 不存在，无法验证 AppContainer。".into());
    }

    let profile_name = "ChatOS.AppContainer.Probe";
    let profile = AppContainerProfile::create(profile_name)?;
    let command_line = format!(
        "\"{}\" /r /c:\"host-only\" \"{}\"",
        reader.display(),
        protected_file.display()
    );
    let disabled_network_process = profile.run_with_network(
        &reader,
        &command_line,
        Duration::from_secs(10),
        NetworkAccess::from_policy("disabled")?,
    )?;
    let controlled_network_process = profile.run_with_network(
        &reader,
        &command_line,
        Duration::from_secs(10),
        NetworkAccess::from_policy("controlled")?,
    )?;
    let network_denied = probe_network_isolation(&profile, Path::new(&system_root))?;
    let workspace = scratch.child("workspace")?;
    let lease_data = scratch.child("lease-data")?;
    let lease_manager = WorkspaceLeaseManager::open(&lease_data)?;
    let lease = lease_manager.grant(&workspace, profile.sid, WorkspaceAccess::ReadOnly)?;
    let journal_path = lease.journal_path.clone();
    let workspace_file = workspace.join("workspace.txt");
    std::fs::write(&workspace_file, b"lease-readable")
        .map_err(|error| format!("无法写入 AppContainer 工作区租约探测文件：{error}"))?;
    let granted_exit = read_probe_file(&profile, &reader, &workspace_file)?;
    let read_only_write_file = workspace.join("read-only-write.txt");
    let read_only_write_exit =
        write_probe_file(&profile, Path::new(&system_root), &read_only_write_file)?;
    lease.restore()?;
    let restored_exit = read_probe_file(&profile, &reader, &workspace_file)?;
    let recovery_workspace = scratch.child("recovery-workspace")?;
    let recovery_lease =
        lease_manager.grant(&recovery_workspace, profile.sid, WorkspaceAccess::ReadOnly)?;
    let recovery_journal_path = recovery_lease.journal_path.clone();
    let recovery_file = recovery_workspace.join("recovery.txt");
    std::fs::write(&recovery_file, b"lease-readable")
        .map_err(|error| format!("无法写入 AppContainer 恢复探测文件：{error}"))?;
    let recovery_granted_exit = read_probe_file(&profile, &reader, &recovery_file)?;
    recovery_lease.abandon_for_recovery();
    let recovered_count = lease_manager.recover_all()?;
    let recovered_exit = read_probe_file(&profile, &reader, &recovery_file)?;
    let read_write_workspace = scratch.child("read-write-workspace")?;
    let read_write_lease = lease_manager.grant(
        &read_write_workspace,
        profile.sid,
        WorkspaceAccess::ReadWrite,
    )?;
    let read_write_file = read_write_workspace.join("read-write.txt");
    let read_write_exit = write_probe_file(&profile, Path::new(&system_root), &read_write_file)?;
    let read_write_created = std::fs::read_to_string(&read_write_file)
        .map(|value| value.trim() == "lease-written")
        .unwrap_or(false);
    read_write_lease.restore()?;
    let after_read_write_restore_read_exit = read_probe_file(&profile, &reader, &read_write_file)?;
    std::fs::remove_file(&read_write_file)
        .map_err(|error| format!("无法清理 AppContainer 读写探测文件：{error}"))?;
    let after_read_write_restore_exit =
        write_probe_file(&profile, Path::new(&system_root), &read_write_file)?;
    let nonempty_workspace = scratch.child("nonempty-workspace")?;
    let existing_directory = nonempty_workspace.join("existing");
    std::fs::create_dir(&existing_directory)
        .map_err(|error| format!("无法创建 AppContainer 既有子目录：{error}"))?;
    let existing_file = existing_directory.join("existing.txt");
    std::fs::write(&existing_file, b"lease-readable")
        .map_err(|error| format!("无法写入 AppContainer 非空目录探测文件：{error}"))?;
    let nonempty_lease =
        lease_manager.grant(&nonempty_workspace, profile.sid, WorkspaceAccess::ReadOnly)?;
    let nonempty_granted_exit = read_probe_file(&profile, &reader, &existing_file)?;
    nonempty_lease.restore()?;
    let nonempty_restored_exit = read_probe_file(&profile, &reader, &existing_file)?;
    let nonempty_workspace_tree_verified =
        nonempty_granted_exit == 0 && nonempty_restored_exit != 0;
    let network_capability_policy_verified = disabled_network_process.capability_policy_verified
        && controlled_network_process.capability_policy_verified;
    drop(profile);
    let shell = Path::new(&system_root).join("System32").join("cmd.exe");
    let runtime_environment = restricted_runtime_environment();
    let runtime_output = lease_manager.run_workspace_command(
        &workspace,
        &shell,
        &[
            "/d".to_owned(),
            "/c".to_owned(),
            "echo captured-launcher".to_owned(),
        ],
        WorkspaceAccess::ReadOnly,
        "disabled",
        &runtime_environment,
        Duration::from_secs(10),
        64 * 1_024,
    )?;
    let mut interactive = lease_manager.spawn_workspace_command(
        &workspace,
        &shell,
        &[
            "/d".to_owned(),
            "/q".to_owned(),
            "/v:on".to_owned(),
            "/c".to_owned(),
            "set /p CHATOS_LINE=& echo reply:!CHATOS_LINE!".to_owned(),
        ],
        WorkspaceAccess::ReadOnly,
        "disabled",
        &runtime_environment,
    )?;
    let mut interactive_stdin = interactive
        .take_stdin()
        .ok_or_else(|| "AppContainer 交互运行时 stdin 不可用。".to_owned())?;
    let mut interactive_stdout = interactive
        .take_stdout()
        .ok_or_else(|| "AppContainer 交互运行时 stdout 不可用。".to_owned())?;
    let mut interactive_stderr = interactive
        .take_stderr()
        .ok_or_else(|| "AppContainer 交互运行时 stderr 不可用。".to_owned())?;
    interactive_stdin
        .write_all(b"runtime-roundtrip\r\n")
        .map_err(|error| format!("写入 AppContainer 交互运行时失败：{error}"))?;
    drop(interactive_stdin);
    let interactive_exit = interactive.wait(Duration::from_secs(10))?;
    let mut interactive_stdout_bytes = Vec::new();
    interactive_stdout
        .read_to_end(&mut interactive_stdout_bytes)
        .map_err(|error| format!("读取 AppContainer 交互运行时 stdout 失败：{error}"))?;
    let mut interactive_stderr_bytes = Vec::new();
    interactive_stderr
        .read_to_end(&mut interactive_stderr_bytes)
        .map_err(|error| format!("读取 AppContainer 交互运行时 stderr 失败：{error}"))?;
    let runtime_launcher_verified = runtime_output.exit_code == 0
        && String::from_utf8_lossy(&runtime_output.stdout).trim() == "captured-launcher"
        && runtime_output.stderr.is_empty()
        && interactive_exit == 0
        && String::from_utf8_lossy(&interactive_stdout_bytes).trim() == "reply:runtime-roundtrip"
        && interactive_stderr_bytes.is_empty();
    Ok(AppContainerProbe {
        filesystem_denied: disabled_network_process.exit_code != 0
            && controlled_network_process.exit_code != 0,
        network_denied,
        workspace_lease_verified: granted_exit == 0 && restored_exit != 0 && !journal_path.exists(),
        workspace_recovery_verified: recovery_granted_exit == 0
            && recovered_exit != 0
            && recovered_count == 1
            && !recovery_journal_path.exists(),
        workspace_permission_tiers_verified: read_only_write_exit != 0
            && !read_only_write_file.exists()
            && read_write_exit == 0
            && read_write_created
            && after_read_write_restore_read_exit != 0
            && after_read_write_restore_exit != 0
            && !read_write_file.exists(),
        nonempty_workspace_tree_verified,
        network_capability_policy_verified,
        runtime_launcher_verified,
    })
}

pub(super) struct ProbeScratch {
    pub(super) root: PathBuf,
}

impl ProbeScratch {
    pub(super) fn create() -> Result<Self, String> {
        let temporary_directory = std::env::temp_dir();
        let cutoff = SystemTime::now()
            .checked_sub(PROBE_TEMPORARY_AGE)
            .unwrap_or(UNIX_EPOCH);
        cleanup_stale_probe_directories_in(&temporary_directory, cutoff);
        let root =
            temporary_directory.join(format!("{PROBE_TEMPORARY_PREFIX}{}", uuid::Uuid::new_v4()));
        std::fs::create_dir(&root)
            .map_err(|error| format!("无法创建 AppContainer 探测目录：{error}"))?;
        let scratch = Self { root };
        if !safe_probe_directory(&scratch.root) {
            return Err("AppContainer 探测目录不安全。".to_owned());
        }
        Ok(scratch)
    }

    pub(super) fn child(&self, name: &str) -> Result<PathBuf, String> {
        let path = self.root.join(name);
        std::fs::create_dir(&path)
            .map_err(|error| format!("无法创建 AppContainer 探测子目录：{error}"))?;
        if safe_probe_directory(&path) {
            Ok(path)
        } else {
            let _ = std::fs::remove_dir(&path);
            Err("AppContainer 探测子目录不安全。".to_owned())
        }
    }
}

impl Drop for ProbeScratch {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

pub(super) fn cleanup_stale_probe_directories_in(directory: &Path, cutoff: SystemTime) -> usize {
    let Ok(entries) = std::fs::read_dir(directory) else {
        return 0;
    };
    entries
        .take(MAXIMUM_PROBE_TEMPORARY_DIRECTORY_ENTRIES)
        .filter_map(Result::ok)
        .filter(|entry| canonical_probe_temporary_name(&entry.file_name()))
        .filter(|entry| {
            try_remove_stale_owned_directory_tree(
                &entry.path(),
                cutoff,
                MAXIMUM_PROBE_TEMPORARY_TREE_ENTRIES,
            )
        })
        .count()
}

pub(super) fn canonical_probe_temporary_name(name: &OsStr) -> bool {
    let Some(value) = name
        .to_str()
        .and_then(|value| value.strip_prefix(PROBE_TEMPORARY_PREFIX))
    else {
        return false;
    };
    uuid::Uuid::parse_str(value).is_ok_and(|uuid| uuid.to_string() == value)
}

pub(super) fn safe_probe_directory(path: &Path) -> bool {
    std::fs::symlink_metadata(path).is_ok_and(|metadata| {
        metadata.file_type().is_dir()
            && !metadata.file_type().is_symlink()
            && metadata.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT == 0
    })
}

pub(super) fn read_probe_file(
    profile: &AppContainerProfile,
    reader: &Path,
    file: &Path,
) -> Result<u32, String> {
    let command_line = format!(
        "\"{}\" /r /c:\"lease-readable\" \"{}\"",
        reader.display(),
        file.display()
    );
    profile.run(reader, &command_line, Duration::from_secs(10))
}

pub(super) fn write_probe_file(
    profile: &AppContainerProfile,
    system_root: &Path,
    file: &Path,
) -> Result<u32, String> {
    let shell = system_root.join("System32").join("cmd.exe");
    if !shell.is_file() {
        return Err("Windows cmd.exe 不存在，无法验证 AppContainer 工作区写权限。".into());
    }
    let command_line = format!(
        "\"{}\" /d /c echo lease-written>\"{}\"",
        shell.display(),
        file.display()
    );
    profile.run(&shell, &command_line, Duration::from_secs(10))
}

pub(super) fn probe_network_isolation(
    profile: &AppContainerProfile,
    system_root: &Path,
) -> Result<bool, String> {
    let curl = system_root.join("System32").join("curl.exe");
    if !curl.is_file() {
        return Err("Windows curl.exe 不存在，无法验证 AppContainer 网络隔离。".into());
    }
    let listener = TcpListener::bind((std::net::Ipv4Addr::LOCALHOST, 0))
        .map_err(|error| format!("无法启动 AppContainer 网络探测端点：{error}"))?;
    listener
        .set_nonblocking(true)
        .map_err(|error| format!("无法配置 AppContainer 网络探测端点：{error}"))?;
    let port = listener
        .local_addr()
        .map_err(|error| format!("无法读取 AppContainer 网络探测端口：{error}"))?
        .port();
    let command_line = format!(
        "\"{}\" --silent --show-error --connect-timeout 2 --max-time 3 http://127.0.0.1:{port}/",
        curl.display()
    );
    let exit_code = profile.run(&curl, &command_line, Duration::from_secs(10))?;
    let connection_reached_host = match listener.accept() {
        Ok(_) => true,
        Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => false,
        Err(error) => return Err(format!("读取 AppContainer 网络探测结果失败：{error}")),
    };
    Ok(exit_code != 0 && !connection_reached_host)
}
