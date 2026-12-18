use super::*;

pub(super) async fn execute_mutation(
    client: &dyn HostCommandClient,
    manager: &RemoteConnectionManager,
    owner_user_id: &str,
    input: RemoteFileOperationInput,
    kind: &str,
    parent_path: &str,
    mutation: &str,
) -> Result<PresentedRemoteFileMutationResponse, String> {
    let operation = RemoteFileOperation {
        identity: format!("{kind}\0{parent_path}\0{mutation}"),
        command: mutation_and_listing_script(parent_path, mutation),
    };
    match manager
        .execute_remote_file_operation(client, owner_user_id, &input, &operation)
        .await?
    {
        SshProcessProgress::VerificationRequired(prompt) => {
            Ok(PresentedRemoteFileMutationResponse::VerificationRequired { prompt })
        }
        SshProcessProgress::Completed(outcome) => {
            Ok(PresentedRemoteFileMutationResponse::Completed {
                result: finish_mutation(outcome)?,
            })
        }
    }
}

pub(super) fn operation_fingerprint(
    material: &SshConnectionMaterial,
    operation: &RemoteFileOperation,
) -> String {
    let mut digest = Sha256::new();
    digest.update(connection_fingerprint(material));
    digest.update([0]);
    digest.update(operation.identity.as_bytes());
    format!("{:x}", digest.finalize())
}

pub(super) fn finish_listing(
    outcome: ProcessOutcome,
) -> Result<PresentedRemoteDirectoryListing, String> {
    if outcome.timed_out {
        return Err("远端目录读取超时。".into());
    }
    if outcome.output_truncated {
        return Err("远端目录响应超过安全上限。".into());
    }
    if outcome.exit_code != 0 {
        return Err(remote_file_failure(&outcome.stderr));
    }
    parse_listing(&outcome.stdout)
}

pub(super) fn finish_mutation(
    outcome: ProcessOutcome,
) -> Result<PresentedRemoteFileMutationResult, String> {
    let committed = has_nul_field(&outcome.stdout, COMMITTED_MARKER.as_bytes());
    if !committed {
        if outcome.timed_out {
            return Err("远端文件操作超时，未确认是否提交。请刷新目录后再操作。".into());
        }
        if outcome.output_truncated {
            return Err("远端文件操作响应超过安全上限。".into());
        }
        if outcome.exit_code != 0 {
            return Err(remote_file_failure(&outcome.stderr));
        }
        return Err("远端文件操作没有返回有效的提交确认。".into());
    }
    let refreshed_listing = if !outcome.timed_out && !outcome.output_truncated {
        parse_listing_after_marker(&outcome.stdout).ok()
    } else {
        None
    };
    Ok(PresentedRemoteFileMutationResult {
        committed: true,
        message: refreshed_listing
            .is_none()
            .then(|| "远端操作已完成，但目录刷新失败，请手动刷新。".into()),
        refreshed_listing,
    })
}

pub(super) fn parse_listing_after_marker(
    bytes: &[u8],
) -> Result<PresentedRemoteDirectoryListing, String> {
    let fields = nul_fields(bytes);
    let marker_index = fields
        .iter()
        .position(|field| *field == COMMITTED_MARKER.as_bytes())
        .ok_or_else(remote_response_error)?;
    let remaining = fields
        .get(marker_index + 1..)
        .ok_or_else(remote_response_error)?;
    parse_listing_fields(remaining)
}

pub(super) fn parse_listing(bytes: &[u8]) -> Result<PresentedRemoteDirectoryListing, String> {
    let fields = nul_fields(bytes);
    parse_listing_fields(&fields)
}

pub(super) fn parse_listing_fields(
    fields: &[&[u8]],
) -> Result<PresentedRemoteDirectoryListing, String> {
    let marker_index = fields
        .iter()
        .position(|field| *field == LISTING_MARKER.as_bytes())
        .ok_or_else(remote_response_error)?;
    let fields = fields
        .get(marker_index..)
        .ok_or_else(remote_response_error)?;
    let path = fields
        .get(1)
        .and_then(|field| std::str::from_utf8(field).ok())
        .ok_or_else(remote_response_error)
        .and_then(validate_resolved_remote_path)?;
    let mut entries = Vec::new();
    let mut truncated = false;
    let mut index = 2;
    while index < fields.len() {
        if fields[index] == TRUNCATED_MARKER.as_bytes() {
            truncated = true;
            index += 1;
            break;
        }
        if index + 4 >= fields.len() || entries.len() >= MAXIMUM_DIRECTORY_ENTRIES {
            return Err(remote_response_error());
        }
        let kind = match utf8_field(fields[index])? {
            "directory" => PresentedRemoteFileKind::Directory,
            "file" => PresentedRemoteFileKind::File,
            "symlink" => PresentedRemoteFileKind::Symlink,
            "other" => PresentedRemoteFileKind::Other,
            _ => return Err(remote_response_error()),
        };
        let name = validate_remote_name(utf8_field(fields[index + 1])?)?;
        let size = parse_optional_u64(fields[index + 2])?;
        let modified_at_epoch_seconds = parse_optional_i64(fields[index + 3])?;
        let permissions = optional_safe_field(fields[index + 4], 64)?;
        entries.push(PresentedRemoteFileEntry {
            path: join_remote_path(&path, &name),
            name,
            kind,
            size: (kind != PresentedRemoteFileKind::Directory)
                .then_some(size)
                .flatten(),
            modified_at_epoch_seconds,
            permissions,
        });
        index += 5;
    }
    if index != fields.len() {
        return Err(remote_response_error());
    }
    entries.sort_by(|left, right| {
        let left_directory = left.kind == PresentedRemoteFileKind::Directory;
        let right_directory = right.kind == PresentedRemoteFileKind::Directory;
        right_directory
            .cmp(&left_directory)
            .then_with(|| left.name.to_lowercase().cmp(&right.name.to_lowercase()))
            .then_with(|| left.name.cmp(&right.name))
    });
    Ok(PresentedRemoteDirectoryListing {
        parent_path: parent_remote_path(&path),
        path,
        entries,
        truncated,
    })
}

pub(super) fn listing_script(path: &str) -> String {
    format!(
        "set -e; candidate={}; case \"$candidate\" in '~') candidate=\"$HOME\" ;; '~/'*) candidate=\"$HOME/${{candidate#~/}}\" ;; esac; cd -- \"$candidate\"; {}",
        shell_quote(path),
        listing_body()
    )
}

pub(super) fn mutation_and_listing_script(parent_path: &str, mutation: &str) -> String {
    format!(
        "set -e; parent={}; case \"$parent\" in '~') parent=\"$HOME\" ;; '~/'*) parent=\"$HOME/${{parent#~/}}\" ;; esac; cd -- \"$parent\"; {mutation}; printf '\\0{}\\0'; set +e; {}",
        shell_quote(parent_path),
        COMMITTED_MARKER,
        listing_body()
    )
}

pub(super) fn listing_body() -> String {
    format!(
        "resolved=$(pwd -P) || exit 66; printf '\\0{}\\0%s\\0' \"$resolved\"; count=0; for item in ./* ./.[!.]* ./..?*; do [ -e \"$item\" ] || [ -L \"$item\" ] || continue; count=$((count + 1)); if [ \"$count\" -gt {} ]; then printf '{}\\0'; break; fi; if [ -L \"$item\" ]; then kind=symlink; elif [ -d \"$item\" ]; then kind=directory; elif [ -f \"$item\" ]; then kind=file; else kind=other; fi; name=${{item#./}}; metadata=$(stat -c '%s %Y %A' -- \"$item\" 2>/dev/null || stat -f '%z %m %Sp' \"$item\" 2>/dev/null || true); size=${{metadata%% *}}; remainder=${{metadata#* }}; modified=${{remainder%% *}}; permissions=${{remainder#* }}; printf '%s\\0%s\\0%s\\0%s\\0%s\\0' \"$kind\" \"$name\" \"$size\" \"$modified\" \"$permissions\"; done",
        LISTING_MARKER, MAXIMUM_DIRECTORY_ENTRIES, TRUNCATED_MARKER
    )
}

pub(super) fn upload_script(name: &str, expected_bytes: u64, overwrite: bool) -> String {
    let name = shell_quote(name);
    let commit = if overwrite {
        "if [ -e \"$target\" ] && [ ! -L \"$target\" ]; then mode=$(stat -c '%a' -- \"$target\" 2>/dev/null || stat -f '%Lp' \"$target\" 2>/dev/null || true); [ -z \"$mode\" ] || chmod \"$mode\" \"$tmp\"; fi; mv -f -- \"$tmp\" \"$target\""
    } else {
        "ln -- \"$tmp\" \"$target\" 2>/dev/null || exit 73; rm -f -- \"$tmp\""
    };
    format!(
        "target={name}; if [ -L \"$target\" ]; then exit 73; fi; tmp=$(mktemp './.chatos-upload.XXXXXX'); cleanup() {{ rm -f -- \"$tmp\"; }}; trap cleanup EXIT HUP INT TERM; cat > \"$tmp\"; actual=$(wc -c < \"$tmp\" | tr -d '[:space:]'); [ \"$actual\" = '{expected_bytes}' ] || exit 74; {commit}; trap - EXIT HUP INT TERM"
    )
}

pub(super) fn download_script(path: &str) -> String {
    format!(
        "set -e; source={}; [ -f \"$source\" ] && [ ! -L \"$source\" ] || exit 66; size=$(stat -c '%s' -- \"$source\" 2>/dev/null || stat -f '%z' \"$source\" 2>/dev/null || exit 66); case \"$size\" in ''|*[!0-9]*) exit 66 ;; esac; [ \"$size\" -le {} ] || exit 75; printf '\\0{}\\0%s\\0' \"$size\" >&2; cat -- \"$source\"",
        shell_quote(path),
        MAXIMUM_TRANSFER_BYTES,
        DOWNLOAD_SIZE_MARKER
    )
}

pub(super) fn finish_download(
    outcome: &mut ProcessOutcome,
    destination: &Path,
    overwrite: bool,
) -> Result<u64, String> {
    if outcome.timed_out {
        return Err("远端文件下载超时，未修改本机目标文件。".into());
    }
    if outcome.output_truncated || outcome.stdout_bytes > MAXIMUM_TRANSFER_BYTES {
        return Err(format!(
            "远端文件超过 {} GiB 下载上限，未修改本机目标文件。",
            MAXIMUM_TRANSFER_BYTES / 1_024 / 1_024 / 1_024
        ));
    }
    if outcome.exit_code != 0 {
        return Err(remote_file_failure(&outcome.stderr));
    }
    let expected_size = download_size_from_diagnostics(&outcome.stderr)?;
    if outcome.stdout_bytes != expected_size {
        return Err("远端文件在下载期间发生变化，未修改本机目标文件。".into());
    }
    let temporary = outcome
        .take_output_file()
        .ok_or_else(|| "远端下载没有生成本机临时文件。".to_owned())?;
    let result = revalidate_download_path(destination, overwrite)
        .and_then(|()| persist_download(&temporary, destination, overwrite));
    if result.is_err() {
        let _ = fs::remove_file(&temporary);
    }
    result.map(|()| outcome.stdout_bytes)
}

pub(super) fn download_size_from_diagnostics(stderr: &[u8]) -> Result<u64, String> {
    let fields = nul_fields(stderr);
    let marker = fields
        .iter()
        .position(|field| *field == DOWNLOAD_SIZE_MARKER.as_bytes())
        .ok_or_else(|| "远端下载没有返回有效的文件大小。".to_owned())?;
    let size = fields
        .get(marker + 1)
        .ok_or_else(|| "远端下载没有返回有效的文件大小。".to_owned())?;
    parse_optional_u64(size)?
        .filter(|size| *size <= MAXIMUM_TRANSFER_BYTES)
        .ok_or_else(|| "远端下载文件大小无效。".to_owned())
}
