use super::*;

pub(super) fn validate_material(material: &SshConnectionMaterial) -> Result<(), String> {
    material
        .spec
        .validate()
        .map_err(|_| "远端连接信息无效。".to_owned())?;
    validate_authentication(
        material.spec.authentication_type,
        &material.credentials,
        "本机没有保存这条连接的",
    )?;
    for (path, label) in [
        (
            material.credentials.private_key_path.as_deref(),
            "本机保存的 SSH 私钥文件不可用。",
        ),
        (
            material.credentials.certificate_path.as_deref(),
            "本机保存的 SSH 证书文件不可用。",
        ),
        (
            material.credentials.jump_private_key_path.as_deref(),
            "本机保存的跳板机私钥文件不可用。",
        ),
        (
            material.credentials.jump_certificate_path.as_deref(),
            "本机保存的跳板机证书文件不可用。",
        ),
        (
            material
                .jump_credentials
                .as_ref()
                .and_then(|credentials| credentials.private_key_path.as_deref()),
            "本机保存的跳板机私钥文件不可用。",
        ),
        (
            material
                .jump_credentials
                .as_ref()
                .and_then(|credentials| credentials.certificate_path.as_deref()),
            "本机保存的跳板机证书文件不可用。",
        ),
    ] {
        if let Some(path) = path {
            validate_credential_file(Path::new(path), label)?;
        }
    }
    Ok(())
}

pub(super) fn validate_authentication(
    authentication_type: LocalRemoteAuthenticationType,
    credentials: &RemoteCredentialBundle,
    prefix: &str,
) -> Result<(), String> {
    match authentication_type {
        LocalRemoteAuthenticationType::Password if credentials.password.is_none() => {
            Err(format!("{prefix}登录密码，请重新编辑并保存。"))
        }
        LocalRemoteAuthenticationType::PrivateKey if credentials.private_key_path.is_none() => {
            Err(format!("{prefix}私钥路径，请重新编辑并保存。"))
        }
        LocalRemoteAuthenticationType::PrivateKeyCert if credentials.private_key_path.is_none() => {
            Err(format!("{prefix}私钥路径，请重新编辑并保存。"))
        }
        LocalRemoteAuthenticationType::PrivateKeyCert if credentials.certificate_path.is_none() => {
            Err(format!("{prefix} SSH 证书路径，请重新编辑并保存。"))
        }
        _ => Ok(()),
    }
}

pub(super) fn validate_credential_file(path: &Path, message: &str) -> Result<(), String> {
    let metadata = fs::symlink_metadata(path).map_err(|_| message.to_owned())?;
    if !metadata.is_file() || metadata.file_type().is_symlink() || is_reparse_point(&metadata) {
        Err(message.to_owned())
    } else {
        Ok(())
    }
}

pub(super) fn ssh_config(material: &SshConnectionMaterial) -> Result<String, String> {
    let mut blocks = Vec::new();
    if material.spec.jump_enabled {
        let jump_authentication_type = material.jump_authentication_type.unwrap_or_else(|| {
            if material.credentials.jump_private_key_path.is_none() {
                LocalRemoteAuthenticationType::Password
            } else if material.credentials.jump_certificate_path.is_none() {
                LocalRemoteAuthenticationType::PrivateKey
            } else {
                LocalRemoteAuthenticationType::PrivateKeyCert
            }
        });
        let jump_credentials = material
            .jump_credentials
            .as_ref()
            .unwrap_or(&material.credentials);
        let jump_host = material
            .spec
            .jump_host
            .as_deref()
            .ok_or_else(|| "跳板机地址不可用。".to_owned())?;
        let jump_username = material
            .spec
            .jump_username
            .as_deref()
            .ok_or_else(|| "跳板机用户名不可用。".to_owned())?;
        let mut jump = common_host_block(
            JUMP_ALIAS,
            jump_host,
            material.spec.jump_port.unwrap_or(22),
            jump_username,
            material.spec.host_key_policy,
            10,
        );
        jump.extend(authentication_lines(
            jump_authentication_type,
            jump_credentials
                .jump_private_key_path
                .as_deref()
                .or(jump_credentials.private_key_path.as_deref()),
            jump_credentials
                .jump_certificate_path
                .as_deref()
                .or(jump_credentials.certificate_path.as_deref()),
        ));
        blocks.push(jump.join("\n"));
    }
    let mut target = common_host_block(
        TARGET_ALIAS,
        &material.spec.host,
        material.spec.port,
        &material.spec.username,
        material.spec.host_key_policy,
        if material.spec.jump_enabled { 300 } else { 10 },
    );
    if material.spec.jump_enabled {
        target.push(format!("  ProxyJump {JUMP_ALIAS}"));
    }
    target.extend(authentication_lines(
        material.spec.authentication_type,
        material.credentials.private_key_path.as_deref(),
        material.credentials.certificate_path.as_deref(),
    ));
    blocks.push(target.join("\n"));
    Ok(blocks.join("\n\n") + "\n")
}

pub(super) fn common_host_block(
    alias: &str,
    host: &str,
    port: u32,
    username: &str,
    policy: LocalRemoteHostKeyPolicy,
    connect_timeout_seconds: u64,
) -> Vec<String> {
    vec![
        format!("Host {alias}"),
        format!("  HostName {}", ssh_config_value(host)),
        format!("  Port {port}"),
        format!("  User {}", ssh_config_value(username)),
        format!("  ConnectTimeout {}", connect_timeout_seconds.max(1)),
        "  ConnectionAttempts 1".into(),
        "  ServerAliveInterval 5".into(),
        "  ServerAliveCountMax 1".into(),
        format!(
            "  StrictHostKeyChecking {}",
            match policy {
                LocalRemoteHostKeyPolicy::Strict => "yes",
                LocalRemoteHostKeyPolicy::AcceptNew => "accept-new",
            }
        ),
        "  BatchMode no".into(),
        "  RequestTTY no".into(),
        "  LogLevel ERROR".into(),
    ]
}

pub(super) fn authentication_lines(
    authentication_type: LocalRemoteAuthenticationType,
    private_key_path: Option<&str>,
    certificate_path: Option<&str>,
) -> Vec<String> {
    match authentication_type {
        LocalRemoteAuthenticationType::Password => vec![
            "  PubkeyAuthentication no".into(),
            "  PasswordAuthentication yes".into(),
            "  KbdInteractiveAuthentication yes".into(),
            "  PreferredAuthentications keyboard-interactive,password".into(),
        ],
        LocalRemoteAuthenticationType::PrivateKey
        | LocalRemoteAuthenticationType::PrivateKeyCert => {
            let mut lines = vec![
                "  PubkeyAuthentication yes".into(),
                "  PasswordAuthentication no".into(),
                "  KbdInteractiveAuthentication yes".into(),
                "  PreferredAuthentications publickey,keyboard-interactive".into(),
                "  IdentitiesOnly yes".into(),
            ];
            if let Some(path) = private_key_path {
                lines.push(format!("  IdentityFile {}", ssh_config_value(path)));
            }
            if authentication_type == LocalRemoteAuthenticationType::PrivateKeyCert {
                if let Some(path) = certificate_path {
                    lines.push(format!("  CertificateFile {}", ssh_config_value(path)));
                }
            }
            lines
        }
    }
}

pub(super) fn ssh_config_value(value: &str) -> String {
    format!("\"{}\"", value.replace('\\', "\\\\").replace('"', "\\\""))
}

pub(super) fn normalize_verification_code(value: Option<String>) -> Result<Option<String>, String> {
    value
        .map(|value| {
            let value = value.trim();
            if value.is_empty() || value.len() > 1_024 || value.contains(['\0', '\r', '\n']) {
                Err("SSH 二次验证码无效。".to_owned())
            } else {
                Ok(value.to_owned())
            }
        })
        .transpose()
}

pub(super) fn terminal_working_directory(
    material: &SshConnectionMaterial,
) -> Result<String, String> {
    let directory = material
        .spec
        .default_remote_path
        .as_deref()
        .unwrap_or("~")
        .trim();
    if directory.is_empty() {
        return Ok("~".into());
    }
    if directory.len() > 4_096
        || directory.contains('\0')
        || directory.contains(['\r', '\n'])
        || directory.chars().any(|character| character.is_control())
    {
        return Err("远端终端初始目录无效。".into());
    }
    Ok(directory.to_owned())
}

pub(super) fn remote_terminal_startup_command(directory: &str) -> Option<String> {
    if directory == "~" {
        return None;
    }
    let change_directory = if let Some(relative) = directory.strip_prefix("~/") {
        format!("\"$HOME\"/{}", shell_quote(relative))
    } else {
        shell_quote(directory)
    };
    Some(format!(
        "cd -- {change_directory} && exec \"${{SHELL:-/bin/sh}}\" -l"
    ))
}

pub(super) fn shell_quote(value: &str) -> String {
    format!("'{}'", value.replace('\'', "'\\''"))
}

pub(crate) fn connection_fingerprint(material: &SshConnectionMaterial) -> String {
    let mut digest = Sha256::new();
    digest.update(serde_json::to_vec(&material.spec).unwrap_or_default());
    digest.update([0]);
    digest.update(serde_json::to_vec(&material.credentials).unwrap_or_default());
    digest.update([0]);
    if let Some(authentication_type) = material.jump_authentication_type {
        digest.update(authentication_type.as_str().as_bytes());
    }
    digest.update([0]);
    if let Some(credentials) = &material.jump_credentials {
        digest.update(serde_json::to_vec(credentials).unwrap_or_default());
    }
    format!("{:x}", digest.finalize())
}

pub(super) fn finish_outcome(
    outcome: ProcessOutcome,
) -> Result<PresentedRemoteConnectionTestResult, String> {
    if outcome.timed_out {
        return Err(if outcome.prompts.trim().is_empty() {
            "SSH 连接超时，请检查主机地址、端口和网络。".into()
        } else {
            "已连接到 SSH 服务器，但认证等待超时。请使用最新验证码后重试。".into()
        });
    }
    if outcome.output_truncated {
        return Err("SSH 诊断输出超过安全上限，连接测试已终止。".into());
    }
    if outcome.exit_code == 0 && String::from_utf8_lossy(&outcome.stdout).contains(SUCCESS_MARKER) {
        return Ok(PresentedRemoteConnectionTestResult::success());
    }
    Err(user_facing_failure(&outcome.stderr))
}
