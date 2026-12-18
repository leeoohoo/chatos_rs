use super::*;

impl RemoteConnectionManager {
    pub(super) async fn execute_remote_file_operation(
        &self,
        client: &dyn HostCommandClient,
        owner_user_id: &str,
        input: &RemoteFileOperationInput,
        operation: &RemoteFileOperation,
    ) -> Result<SshProcessProgress, String> {
        validate_operation_id(&input.operation_id)?;
        let _mutation = self.mutation.lock().await;
        if input.verification_code.is_none() {
            self.file_executor.reset().await;
        }
        let material = self
            .saved_material(client, owner_user_id, &input.connection_id)
            .await?;
        let fingerprint = operation_fingerprint(&material, operation);
        self.file_executor
            .execute(
                format!("remote-file:{}", input.operation_id),
                fingerprint,
                material,
                operation.command.clone(),
                input.verification_code.clone(),
                REMOTE_OPERATION_TIMEOUT,
                INTERACTIVE_SESSION_TIMEOUT,
                SshProcessInput::None,
                SshProcessOutput::Capture {
                    maximum_bytes: MAXIMUM_DIRECTORY_OUTPUT_BYTES,
                },
            )
            .await
    }

    pub(super) async fn execute_remote_file_transfer(
        &self,
        client: &dyn HostCommandClient,
        owner_user_id: &str,
        input: &RemoteFileOperationInput,
        operation: &RemoteFileOperation,
        process_input: SshProcessInput,
        process_output: SshProcessOutput,
    ) -> Result<SshProcessProgress, String> {
        validate_operation_id(&input.operation_id)?;
        let _mutation = self.mutation.lock().await;
        if input.verification_code.is_none() {
            self.file_executor.reset().await;
        }
        let material = self
            .saved_material(client, owner_user_id, &input.connection_id)
            .await?;
        let fingerprint = operation_fingerprint(&material, operation);
        self.file_executor
            .execute(
                format!("remote-file:{}", input.operation_id),
                fingerprint,
                material,
                operation.command.clone(),
                input.verification_code.clone(),
                TRANSFER_TIMEOUT,
                TRANSFER_PROCESS_LIFETIME,
                process_input,
                process_output,
            )
            .await
    }
}

#[derive(Clone)]
pub(super) struct RemoteFileOperation {
    pub(super) identity: String,
    pub(super) command: String,
}

#[tauri::command]
pub async fn pick_remote_upload_file(
    authentication: State<'_, crate::authentication::AuthenticationManager>,
    manager: State<'_, RemoteConnectionManager>,
    owner_user_id: String,
    presentation_id: String,
) -> Result<Option<PresentedRemoteLocalFileSelection>, String> {
    crate::host_lifecycle::validate_owner(&owner_user_id)?;
    validate_presentation_id(&presentation_id)?;
    authentication
        .access_token_for_owner(&owner_user_id)
        .await?;
    let selected = rfd::AsyncFileDialog::new()
        .set_title("选择要上传的文件")
        .pick_file()
        .await;
    authentication
        .access_token_for_owner(&owner_user_id)
        .await?;
    let Some(selected) = selected else {
        return Ok(None);
    };
    let requested = selected.path().to_path_buf();
    let (path, file_name, size) =
        tauri::async_runtime::spawn_blocking(move || prepare_upload_file(&requested))
            .await
            .map_err(|_| local_selection_error())??;
    manager
        .file_selections
        .stage(
            &owner_user_id,
            &presentation_id,
            LocalSelectionKind::Upload,
            path,
            file_name,
            Some(size),
        )
        .map(Some)
}

#[tauri::command]
pub async fn pick_remote_download_destination(
    authentication: State<'_, crate::authentication::AuthenticationManager>,
    manager: State<'_, RemoteConnectionManager>,
    owner_user_id: String,
    presentation_id: String,
    suggested_file_name: String,
) -> Result<Option<PresentedRemoteLocalFileSelection>, String> {
    crate::host_lifecycle::validate_owner(&owner_user_id)?;
    validate_presentation_id(&presentation_id)?;
    let suggested_file_name = validate_local_file_name(&suggested_file_name)?;
    authentication
        .access_token_for_owner(&owner_user_id)
        .await?;
    let selected = rfd::AsyncFileDialog::new()
        .set_title("保存远端文件")
        .set_file_name(&suggested_file_name)
        .save_file()
        .await;
    authentication
        .access_token_for_owner(&owner_user_id)
        .await?;
    let Some(selected) = selected else {
        return Ok(None);
    };
    let requested = selected.path().to_path_buf();
    let (path, file_name) =
        tauri::async_runtime::spawn_blocking(move || prepare_download_destination(&requested))
            .await
            .map_err(|_| local_selection_error())??;
    manager
        .file_selections
        .stage(
            &owner_user_id,
            &presentation_id,
            LocalSelectionKind::Download,
            path,
            file_name,
            None,
        )
        .map(Some)
}

#[tauri::command]
pub async fn discard_remote_file_selections(
    manager: State<'_, RemoteConnectionManager>,
    owner_user_id: String,
    presentation_id: String,
) -> Result<(), String> {
    crate::host_lifecycle::validate_owner(&owner_user_id)?;
    validate_presentation_id(&presentation_id)?;
    manager.file_executor.reset().await;
    manager
        .file_selections
        .discard(&owner_user_id, &presentation_id);
    Ok(())
}

#[tauri::command]
pub async fn list_remote_directory(
    host: State<'_, crate::host_lifecycle::HostManager>,
    authentication: State<'_, crate::authentication::AuthenticationManager>,
    manager: State<'_, RemoteConnectionManager>,
    owner_user_id: String,
    input: RemoteFileOperationInput,
    path: Option<String>,
) -> Result<PresentedRemoteDirectoryResult, String> {
    authentication
        .access_token_for_owner(&owner_user_id)
        .await?;
    match manager
        .execute_remote_file_listing(&*host, &owner_user_id, &input, path)
        .await?
    {
        SshProcessProgress::VerificationRequired(prompt) => {
            Ok(PresentedRemoteDirectoryResult::VerificationRequired { prompt })
        }
        SshProcessProgress::Completed(outcome) => Ok(PresentedRemoteDirectoryResult::Completed {
            listing: finish_listing(outcome)?,
        }),
    }
}

#[tauri::command]
pub async fn create_remote_directory(
    host: State<'_, crate::host_lifecycle::HostManager>,
    authentication: State<'_, crate::authentication::AuthenticationManager>,
    manager: State<'_, RemoteConnectionManager>,
    owner_user_id: String,
    input: RemoteFileOperationInput,
    parent_path: String,
    name: String,
) -> Result<PresentedRemoteFileMutationResponse, String> {
    authentication
        .access_token_for_owner(&owner_user_id)
        .await?;
    let parent_path = validate_remote_path(&parent_path)?;
    let name = validate_remote_name(&name)?;
    let mutation = format!("mkdir -- {}", shell_quote(&name));
    execute_mutation(
        &*host,
        &manager,
        &owner_user_id,
        input,
        "create_directory",
        &parent_path,
        &mutation,
    )
    .await
}

#[tauri::command]
pub async fn rename_remote_entry(
    host: State<'_, crate::host_lifecycle::HostManager>,
    authentication: State<'_, crate::authentication::AuthenticationManager>,
    manager: State<'_, RemoteConnectionManager>,
    owner_user_id: String,
    input: RemoteFileOperationInput,
    path: String,
    new_name: String,
) -> Result<PresentedRemoteFileMutationResponse, String> {
    authentication
        .access_token_for_owner(&owner_user_id)
        .await?;
    let path = validate_mutable_remote_path(&path)?;
    let new_name = validate_remote_name(&new_name)?;
    let (parent, name) = split_remote_path(&path)?;
    let mutation = format!("mv -- {} {}", shell_quote(&name), shell_quote(&new_name));
    execute_mutation(
        &*host,
        &manager,
        &owner_user_id,
        input,
        "rename",
        &parent,
        &mutation,
    )
    .await
}

#[tauri::command]
pub async fn delete_remote_entry(
    host: State<'_, crate::host_lifecycle::HostManager>,
    authentication: State<'_, crate::authentication::AuthenticationManager>,
    manager: State<'_, RemoteConnectionManager>,
    owner_user_id: String,
    input: RemoteFileOperationInput,
    path: String,
    recursively: bool,
) -> Result<PresentedRemoteFileMutationResponse, String> {
    authentication
        .access_token_for_owner(&owner_user_id)
        .await?;
    let path = validate_mutable_remote_path(&path)?;
    let (parent, name) = split_remote_path(&path)?;
    let mutation = if recursively {
        format!("rm -rf -- {}", shell_quote(&name))
    } else {
        format!("rm -- {}", shell_quote(&name))
    };
    execute_mutation(
        &*host,
        &manager,
        &owner_user_id,
        input,
        if recursively {
            "delete_recursive"
        } else {
            "delete"
        },
        &parent,
        &mutation,
    )
    .await
}

#[allow(clippy::too_many_arguments)]
#[tauri::command]
pub async fn upload_remote_file(
    host: State<'_, crate::host_lifecycle::HostManager>,
    authentication: State<'_, crate::authentication::AuthenticationManager>,
    manager: State<'_, RemoteConnectionManager>,
    owner_user_id: String,
    presentation_id: String,
    input: RemoteFileOperationInput,
    selection_id: String,
    remote_directory: String,
    overwrite: bool,
) -> Result<PresentedRemoteFileMutationResponse, String> {
    authentication
        .access_token_for_owner(&owner_user_id)
        .await?;
    let selection = manager.file_selections.resolve(
        &owner_user_id,
        &presentation_id,
        &selection_id,
        LocalSelectionKind::Upload,
    )?;
    let (local_path, size) = match revalidate_upload_file(&selection) {
        Ok(value) => value,
        Err(error) => {
            manager.file_executor.reset().await;
            return Err(error);
        }
    };
    let remote_directory = validate_remote_path(&remote_directory)?;
    let remote_name = validate_remote_name(&selection.file_name)?;
    let mutation = upload_script(&remote_name, size, overwrite);
    let operation = RemoteFileOperation {
        identity: format!(
            "upload\0{selection_id}\0{remote_directory}\0{remote_name}\0{size}\0{overwrite}"
        ),
        command: mutation_and_listing_script(&remote_directory, &mutation),
    };
    let progress = manager
        .execute_remote_file_transfer(
            &*host,
            &owner_user_id,
            &input,
            &operation,
            SshProcessInput::File {
                path: local_path,
                maximum_bytes: MAXIMUM_TRANSFER_BYTES,
                expected_bytes: size,
            },
            SshProcessOutput::Capture {
                maximum_bytes: MAXIMUM_DIRECTORY_OUTPUT_BYTES,
            },
        )
        .await?;
    match progress {
        SshProcessProgress::VerificationRequired(prompt) => {
            Ok(PresentedRemoteFileMutationResponse::VerificationRequired { prompt })
        }
        SshProcessProgress::Completed(outcome) => {
            let result = finish_mutation(outcome)?;
            if result.committed {
                manager.file_selections.consume(&selection_id);
            }
            Ok(PresentedRemoteFileMutationResponse::Completed { result })
        }
    }
}

#[allow(clippy::too_many_arguments)]
#[tauri::command]
pub async fn download_remote_file(
    host: State<'_, crate::host_lifecycle::HostManager>,
    authentication: State<'_, crate::authentication::AuthenticationManager>,
    manager: State<'_, RemoteConnectionManager>,
    owner_user_id: String,
    presentation_id: String,
    input: RemoteFileOperationInput,
    selection_id: String,
    remote_path: String,
    overwrite: bool,
) -> Result<PresentedRemoteDownloadResponse, String> {
    authentication
        .access_token_for_owner(&owner_user_id)
        .await?;
    let selection = manager.file_selections.resolve(
        &owner_user_id,
        &presentation_id,
        &selection_id,
        LocalSelectionKind::Download,
    )?;
    let destination = match revalidate_download_destination(&selection, overwrite) {
        Ok(value) => value,
        Err(error) => {
            manager.file_executor.reset().await;
            return Err(error);
        }
    };
    let remote_path = validate_mutable_remote_path(&remote_path)?;
    let temporary_path = download_temporary_path(&destination, &selection_id, &input.operation_id)?;
    let cleanup_parent = temporary_path
        .parent()
        .map(Path::to_path_buf)
        .ok_or_else(local_selection_error)?;
    let _ = tauri::async_runtime::spawn_blocking(move || {
        let cutoff = SystemTime::now()
            .checked_sub(STALE_DOWNLOAD_TEMPORARY_AGE)
            .unwrap_or(UNIX_EPOCH);
        cleanup_stale_download_temporaries(&cleanup_parent, cutoff)
    })
    .await;
    let operation = RemoteFileOperation {
        identity: format!("download\0{selection_id}\0{remote_path}\0{overwrite}"),
        command: download_script(&remote_path),
    };
    let progress = manager
        .execute_remote_file_transfer(
            &*host,
            &owner_user_id,
            &input,
            &operation,
            SshProcessInput::None,
            SshProcessOutput::File {
                path: temporary_path,
                maximum_bytes: MAXIMUM_TRANSFER_BYTES,
            },
        )
        .await?;
    match progress {
        SshProcessProgress::VerificationRequired(prompt) => {
            Ok(PresentedRemoteDownloadResponse::VerificationRequired { prompt })
        }
        SshProcessProgress::Completed(mut outcome) => {
            let size = finish_download(&mut outcome, &destination, overwrite)?;
            manager.file_selections.consume(&selection_id);
            Ok(PresentedRemoteDownloadResponse::Completed {
                file_name: selection.file_name,
                size,
            })
        }
    }
}
