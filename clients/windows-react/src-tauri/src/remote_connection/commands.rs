use super::*;

#[tauri::command]
pub async fn create_remote_connection(
    host: State<'_, HostManager>,
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, RemoteConnectionManager>,
    owner_user_id: String,
    presentation_id: String,
    input: RemoteConnectionInput,
) -> Result<PresentedRemoteConnection, String> {
    authentication
        .access_token_for_owner(&owner_user_id)
        .await?;
    credential_files::validate_presentation_id(&presentation_id)?;
    manager
        .create(&*host, &owner_user_id, Some(&presentation_id), input)
        .await
}

#[tauri::command]
pub async fn update_remote_connection(
    host: State<'_, HostManager>,
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, RemoteConnectionManager>,
    owner_user_id: String,
    connection_id: String,
    expected_version: u64,
    presentation_id: String,
    input: RemoteConnectionInput,
) -> Result<PresentedRemoteConnection, String> {
    authentication
        .access_token_for_owner(&owner_user_id)
        .await?;
    credential_files::validate_presentation_id(&presentation_id)?;
    manager
        .update(
            &*host,
            &owner_user_id,
            &connection_id,
            expected_version,
            Some(&presentation_id),
            input,
        )
        .await
}

#[tauri::command]
pub async fn delete_remote_connection(
    host: State<'_, HostManager>,
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, RemoteConnectionManager>,
    owner_user_id: String,
    connection_id: String,
    expected_version: u64,
) -> Result<String, String> {
    authentication
        .access_token_for_owner(&owner_user_id)
        .await?;
    manager
        .delete(&*host, &owner_user_id, &connection_id, expected_version)
        .await
}

#[tauri::command]
pub async fn test_remote_connection_draft(
    host: State<'_, HostManager>,
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, RemoteConnectionManager>,
    owner_user_id: String,
    input: RemoteConnectionInput,
    presentation_id: String,
    credential_reference_id: Option<String>,
    verification_code: Option<String>,
) -> Result<PresentedRemoteConnectionTestResult, String> {
    authentication
        .access_token_for_owner(&owner_user_id)
        .await?;
    credential_files::validate_presentation_id(&presentation_id)?;
    manager
        .test_draft(
            &*host,
            &owner_user_id,
            input,
            Some(&presentation_id),
            credential_reference_id,
            verification_code,
        )
        .await
}

#[tauri::command]
pub async fn test_saved_remote_connection(
    host: State<'_, HostManager>,
    authentication: State<'_, AuthenticationManager>,
    manager: State<'_, RemoteConnectionManager>,
    owner_user_id: String,
    connection_id: String,
    verification_code: Option<String>,
) -> Result<PresentedRemoteConnectionTestResult, String> {
    authentication
        .access_token_for_owner(&owner_user_id)
        .await?;
    manager
        .test_saved(&*host, &owner_user_id, &connection_id, verification_code)
        .await
}

pub fn run_ssh_askpass_helper_if_requested() -> bool {
    ssh::run_askpass_helper_if_requested()
}

pub(super) async fn get_record(
    client: &dyn HostCommandClient,
    owner_user_id: &str,
    connection_id: &str,
) -> Result<Option<LocalRemoteConnection>, String> {
    validate_identity(owner_user_id, connection_id)?;
    let result = client
        .execute(HostCommand::GetRemoteConnection(
            GetRemoteConnectionCommand {
                owner_user_id: owner_user_id.to_owned(),
                connection_id: connection_id.to_owned(),
            },
        ))
        .await?;
    let HostResult::RemoteConnection { connection } = result else {
        return Err(metadata_response_error());
    };
    if let Some(record) = connection.as_ref() {
        validate_record(record, owner_user_id)?;
        if record.connection_id != connection_id {
            return Err(metadata_response_error());
        }
    }
    Ok(connection)
}

pub(super) fn spec_from_record(
    record: LocalRemoteConnection,
    referenced_jump: Option<&LocalRemoteConnection>,
) -> Result<LocalRemoteConnectionSpec, String> {
    let (jump_host, jump_port, jump_username) = referenced_jump
        .map(|jump| {
            (
                Some(jump.host.clone()),
                Some(jump.port),
                Some(jump.username.clone()),
            )
        })
        .unwrap_or((record.jump_host, record.jump_port, record.jump_username));
    let spec = LocalRemoteConnectionSpec {
        name: Some(record.name),
        host: record.host,
        port: record.port,
        username: record.username,
        authentication_type: record.authentication_type,
        default_remote_path: record.default_remote_path,
        host_key_policy: record.host_key_policy,
        local_connector_device_id: record.local_connector_device_id,
        local_connector_workspace_id: record.local_connector_workspace_id,
        jump_enabled: record.jump_enabled,
        jump_connection_id: record.jump_connection_id,
        jump_host,
        jump_port,
        jump_username,
    };
    spec.validate()
        .map_err(|_| "远端连接信息无效。".to_owned())?;
    Ok(spec)
}
