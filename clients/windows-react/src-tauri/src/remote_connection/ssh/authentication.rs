use super::*;

#[cfg(test)]
pub(super) fn verification_prompt(
    prompts: &str,
    material: &SshConnectionMaterial,
) -> Option<String> {
    let prompt = verification_prompts(prompts).into_iter().next()?;
    Some(sanitize_verification_prompt(prompt, material))
}

pub(super) fn verification_prompts(prompts: &str) -> Vec<&str> {
    prompts
        .lines()
        .filter(|prompt| is_verification_prompt(prompt))
        .collect()
}

pub(super) fn sanitize_verification_prompt(
    prompt: &str,
    material: &SshConnectionMaterial,
) -> String {
    let mut sanitized = prompt
        .chars()
        .filter(|character| !character.is_control())
        .take(MAXIMUM_PRESENTED_PROMPT_CHARACTERS)
        .collect::<String>();
    for secret in all_secrets(material) {
        if !secret.is_empty() {
            sanitized = sanitized.replace(secret, "••••");
        }
    }
    if sanitized.trim().is_empty() {
        "请输入 SSH 二次验证码。".into()
    } else {
        sanitized
    }
}

pub(super) fn is_verification_prompt(prompt: &str) -> bool {
    let prompt = prompt.to_lowercase();
    [
        "verification",
        "one-time",
        "otp",
        "mfa",
        "2fa",
        "sms",
        "token",
        "code",
        "验证码",
    ]
    .iter()
    .any(|marker| prompt.contains(marker))
}

pub(super) fn all_secrets(material: &SshConnectionMaterial) -> Vec<&str> {
    let mut secrets = credential_secrets(&material.credentials);
    if let Some(jump) = &material.jump_credentials {
        secrets.extend(credential_secrets(jump));
    }
    secrets
}

pub(super) fn credential_secrets(credentials: &RemoteCredentialBundle) -> Vec<&str> {
    [
        credentials.password.as_deref(),
        credentials.private_key_path.as_deref(),
        credentials.certificate_path.as_deref(),
        credentials.jump_password.as_deref(),
        credentials.jump_private_key_path.as_deref(),
        credentials.jump_certificate_path.as_deref(),
    ]
    .into_iter()
    .flatten()
    .collect()
}

pub(crate) fn user_facing_failure(stderr: &[u8]) -> String {
    let source = String::from_utf8_lossy(stderr).to_lowercase();
    if source.contains("host key verification failed")
        || source.contains("remote host identification has changed")
    {
        "主机密钥校验失败。请确认服务器密钥，或选择“首次连接时接受新密钥”。".into()
    } else if source.contains("permission denied") {
        "SSH 认证失败，请检查用户名和本机保存的密码或私钥。".into()
    } else if source.contains("connection refused") {
        "远端服务器拒绝连接，请检查 SSH 端口和服务状态。".into()
    } else if source.contains("no route to host")
        || source.contains("operation timed out")
        || source.contains("connection timed out")
    {
        "无法访问远端主机，请检查网络、地址和防火墙。".into()
    } else if source.contains("could not resolve hostname") {
        "无法解析远端主机地址。".into()
    } else if source.contains("identity file") || source.contains("load key") {
        "无法读取本机保存的 SSH 私钥或证书。".into()
    } else {
        "SSH 连接失败，请检查连接信息和本机 OpenSSH 配置。".into()
    }
}

pub(super) fn inherited_ssh_environment() -> Vec<(OsString, OsString)> {
    const ALLOWED: &[&str] = &[
        "SystemRoot",
        "WINDIR",
        "USERPROFILE",
        "HOMEDRIVE",
        "HOMEPATH",
        "HOME",
        "TEMP",
        "TMP",
        "PATH",
        "COMSPEC",
        "PATHEXT",
        "SSH_AUTH_SOCK",
    ];
    let mut environment = ALLOWED
        .iter()
        .filter_map(|key| std::env::var_os(key).map(|value| (OsString::from(key), value)))
        .collect::<Vec<_>>();
    environment.push((OsString::from("LC_ALL"), OsString::from("C")));
    environment
}

#[cfg(windows)]
pub(super) fn restrict_open_ssh_search_environment(
    environment: &mut Vec<(OsString, OsString)>,
    executable: &Path,
) -> Result<(), String> {
    let open_ssh_directory = executable
        .parent()
        .ok_or_else(|| "Windows OpenSSH 不可用。".to_owned())?;
    let system_directory = open_ssh_directory
        .parent()
        .ok_or_else(|| "Windows OpenSSH 不可用。".to_owned())?;
    let windows_directory = system_directory
        .parent()
        .ok_or_else(|| "Windows OpenSSH 不可用。".to_owned())?;
    let command_processor = system_directory.join("cmd.exe");
    validate_regular_executable(&command_processor, "Windows 命令处理器不可用。")?;
    environment.retain(|(key, _)| {
        !["PATH", "SystemRoot", "WINDIR", "COMSPEC"]
            .iter()
            .any(|reserved| key.to_string_lossy().eq_ignore_ascii_case(reserved))
    });
    environment.extend([
        (
            OsString::from("PATH"),
            open_ssh_directory.as_os_str().to_owned(),
        ),
        (
            OsString::from("SystemRoot"),
            windows_directory.as_os_str().to_owned(),
        ),
        (
            OsString::from("WINDIR"),
            windows_directory.as_os_str().to_owned(),
        ),
        (
            OsString::from("COMSPEC"),
            command_processor.as_os_str().to_owned(),
        ),
    ]);
    Ok(())
}

#[cfg(not(windows))]
pub(super) fn restrict_open_ssh_search_environment(
    _environment: &mut Vec<(OsString, OsString)>,
    _executable: &Path,
) -> Result<(), String> {
    Ok(())
}

#[cfg(windows)]
pub(super) fn ssh_executable() -> Result<PathBuf, String> {
    use std::os::windows::ffi::OsStringExt;
    use windows_sys::Win32::System::SystemInformation::GetWindowsDirectoryW;
    let mut buffer = vec![0_u16; 32_768];
    let length = unsafe { GetWindowsDirectoryW(buffer.as_mut_ptr(), buffer.len() as u32) };
    if length == 0 || length as usize >= buffer.len() {
        return Err("Windows OpenSSH 不可用。".into());
    }
    let windows = PathBuf::from(OsString::from_wide(&buffer[..length as usize]));
    let executable = windows.join("System32").join("OpenSSH").join("ssh.exe");
    validate_regular_executable(&executable, "Windows OpenSSH 不可用。")?;
    Ok(executable)
}

#[cfg(not(windows))]
pub(super) fn ssh_executable() -> Result<PathBuf, String> {
    let executable = PathBuf::from("/usr/bin/ssh");
    validate_regular_executable(&executable, "本机 OpenSSH 不可用。")?;
    Ok(executable)
}

pub(super) fn validate_regular_executable(path: &Path, message: &str) -> Result<(), String> {
    let metadata = fs::symlink_metadata(path).map_err(|_| message.to_owned())?;
    if !metadata.is_file() || metadata.file_type().is_symlink() || is_reparse_point(&metadata) {
        Err(message.to_owned())
    } else {
        Ok(())
    }
}

pub(super) fn reject_reparse_point(path: &Path) -> Result<(), String> {
    let metadata = fs::symlink_metadata(path).map_err(|_| runtime_error())?;
    if metadata.file_type().is_symlink() || is_reparse_point(&metadata) {
        Err(runtime_error())
    } else {
        Ok(())
    }
}

pub(crate) use crate::secure_file::is_windows_reparse_point as is_reparse_point;

pub(super) fn set_private_directory_permissions(path: &Path) -> Result<(), String> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(path, fs::Permissions::from_mode(0o700))
            .map_err(|_| runtime_error())?;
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
    let mut file = options.open(path).map_err(|_| runtime_error())?;
    file.write_all(bytes).map_err(|_| runtime_error())?;
    file.sync_all().map_err(|_| runtime_error())
}

pub(super) fn read_bounded_text(path: &Path, maximum: usize) -> String {
    let Ok(mut file) = File::open(path) else {
        return String::new();
    };
    let Ok(metadata) = file.metadata() else {
        return String::new();
    };
    if !metadata.is_file() {
        return String::new();
    }
    let mut bytes = Vec::new();
    if metadata.len() > maximum as u64 {
        use std::io::Seek;
        if file
            .seek(std::io::SeekFrom::End(-(maximum as i64)))
            .is_err()
        {
            return String::new();
        }
    }
    if file.take(maximum as u64).read_to_end(&mut bytes).is_err() {
        return String::new();
    }
    String::from_utf8_lossy(&bytes).into_owned()
}

#[cfg(unix)]
pub(super) fn failed_exit_status() -> std::process::ExitStatus {
    use std::os::unix::process::ExitStatusExt;
    std::process::ExitStatus::from_raw(1 << 8)
}

#[cfg(windows)]
pub(super) fn failed_exit_status() -> std::process::ExitStatus {
    use std::os::windows::process::ExitStatusExt;
    std::process::ExitStatus::from_raw(1)
}

pub(super) fn runtime_error() -> String {
    "无法准备安全的 SSH 临时运行目录。".into()
}

pub fn run_askpass_helper_if_requested() -> bool {
    if std::env::var_os(ASKPASS_MODE_VARIABLE).as_deref() != Some(OsStr::new("1")) {
        return false;
    }
    let mut arguments = std::env::args_os();
    let _executable = arguments.next();
    let prompt = arguments
        .next()
        .and_then(|value| value.into_string().ok())
        .unwrap_or_default();
    append_prompt_log(&prompt);
    let target_password = std::env::var("CHATOS_SSH_TARGET_PASSWORD").unwrap_or_default();
    let jump_password = std::env::var("CHATOS_SSH_JUMP_PASSWORD").unwrap_or_default();
    let jump_host = std::env::var("CHATOS_SSH_JUMP_HOST").unwrap_or_default();
    let jump_user = std::env::var("CHATOS_SSH_JUMP_USER").unwrap_or_default();
    let verification_file = std::env::var_os("CHATOS_SSH_VERIFICATION_FILE").map(PathBuf::from);
    let verification_code = std::env::var(VERIFICATION_CODE_VARIABLE).unwrap_or_default();
    let response = askpass_response(
        &prompt,
        &target_password,
        &jump_password,
        &jump_host,
        &jump_user,
        &verification_code,
        verification_file.as_deref(),
    );
    let _ = writeln!(std::io::stdout(), "{response}");
    true
}

pub(super) fn append_prompt_log(prompt: &str) {
    let Some(path) = std::env::var_os("CHATOS_SSH_PROMPT_LOG") else {
        return;
    };
    let path = PathBuf::from(path);
    let Ok(metadata) = fs::symlink_metadata(&path) else {
        return;
    };
    if !metadata.is_file()
        || metadata.file_type().is_symlink()
        || is_reparse_point(&metadata)
        || metadata.len() >= MAXIMUM_PROMPT_BYTES as u64
    {
        return;
    }
    let sanitized = prompt
        .chars()
        .map(|character| {
            if character.is_control() {
                ' '
            } else {
                character
            }
        })
        .take(4_096)
        .collect::<String>();
    let mut options = OpenOptions::new();
    options.append(true);
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        const FILE_FLAG_OPEN_REPARSE_POINT: u32 = 0x0020_0000;
        options
            .share_mode(0)
            .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT);
    }
    if let Ok(mut file) = options.open(path) {
        let _ = writeln!(file, "{sanitized}");
    }
}
