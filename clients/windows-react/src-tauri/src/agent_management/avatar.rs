use super::*;

pub(super) fn resolve_avatar_mutation(
    media_studio: &MediaStudioManager,
    owner_user_id: &str,
    authentication_generation: u64,
    input: &AgentAvatarMutationInput,
) -> Result<ResolvedAgentAvatar, String> {
    match input {
        AgentAvatarMutationInput::Preserve => Ok(ResolvedAgentAvatar::Preserve),
        AgentAvatarMutationInput::Remove => Ok(ResolvedAgentAvatar::Remove),
        AgentAvatarMutationInput::Staged {
            presentation_id,
            reference_id,
        } => {
            let bytes = media_studio.read_agent_avatar_reference(
                owner_user_id,
                authentication_generation,
                presentation_id,
                reference_id,
            )?;
            normalize_avatar(bytes).map(ResolvedAgentAvatar::Replace)
        }
        AgentAvatarMutationInput::History {
            record_id,
            content_token,
        } => normalize_avatar(media_studio.read_story_history_image(
            owner_user_id,
            record_id,
            content_token,
        )?)
        .map(ResolvedAgentAvatar::Replace),
    }
}

pub(super) fn normalize_avatar(bytes: Vec<u8>) -> Result<Vec<u8>, String> {
    let format = image::guess_format(&bytes).map_err(|_| invalid_avatar())?;
    if !matches!(
        format,
        image::ImageFormat::Png | image::ImageFormat::Jpeg | image::ImageFormat::WebP
    ) {
        return Err(invalid_avatar());
    }
    let decoded =
        image::load_from_memory_with_format(&bytes, format).map_err(|_| invalid_avatar())?;
    let side = decoded.width().min(decoded.height());
    if side == 0 {
        return Err(invalid_avatar());
    }
    let cropped = decoded.crop_imm(
        (decoded.width() - side) / 2,
        (decoded.height() - side) / 2,
        side,
        side,
    );
    let normalized = cropped.resize_exact(256, 256, image::imageops::FilterType::Lanczos3);
    let mut output = Cursor::new(Vec::new());
    normalized
        .write_to(&mut output, image::ImageFormat::Png)
        .map_err(|_| invalid_avatar())?;
    let output = output.into_inner();
    if output.is_empty() || output.len() > MAXIMUM_AVATAR_BYTES as usize {
        return Err(invalid_avatar());
    }
    Ok(output)
}

pub(super) fn validate_avatar_png(bytes: &[u8]) -> Result<(), String> {
    if bytes.is_empty() || bytes.len() > MAXIMUM_AVATAR_BYTES as usize {
        return Err(invalid_avatar());
    }
    let format = image::guess_format(bytes).map_err(|_| invalid_avatar())?;
    if format != image::ImageFormat::Png {
        return Err(invalid_avatar());
    }
    let (width, height) = image::ImageReader::with_format(Cursor::new(bytes), format)
        .into_dimensions()
        .map_err(|_| invalid_avatar())?;
    if width != 256 || height != 256 {
        return Err(invalid_avatar());
    }
    Ok(())
}

pub(super) fn resolved_avatar_parameters(avatar: ResolvedAgentAvatar) -> (i64, Option<Vec<u8>>) {
    match avatar {
        ResolvedAgentAvatar::Preserve => (0, None),
        ResolvedAgentAvatar::Remove => (1, None),
        ResolvedAgentAvatar::Replace(bytes) => (1, Some(bytes)),
    }
}

pub(super) fn invalid_avatar() -> String {
    "头像不是有效图片或处理后超过 512 KB。".into()
}

pub(super) fn agent_avatar_preview_url(
    session_token: &str,
    agent_id: &str,
    revision: i64,
) -> String {
    if cfg!(target_os = "windows") {
        format!("http://chatos-agent.localhost/{session_token}/{agent_id}/{revision}")
    } else {
        format!("chatos-agent://localhost/{session_token}/{agent_id}/{revision}")
    }
}

pub(crate) fn agent_avatar_protocol(
    store: AgentProfileStore,
    request: http::Request<Vec<u8>>,
) -> http::Response<Vec<u8>> {
    store.protocol_response(request)
}

pub(super) fn parse_identifiers(json: String) -> crate::postgres::Result<Vec<String>> {
    let values: Vec<String> = serde_json::from_str(&json).map_err(|_| invalid_row())?;
    if values.len() > 100 {
        return Err(invalid_row());
    }
    let mut unique = std::collections::HashSet::new();
    for value in &values {
        validate_identifier(value)?;
        if !unique.insert(value) {
            return Err(invalid_row());
        }
    }
    Ok(values)
}

pub(super) fn integer_bool(value: i64) -> crate::postgres::Result<bool> {
    match value {
        0 => Ok(false),
        1 => Ok(true),
        _ => Err(invalid_row()),
    }
}

pub(super) fn validate_identifier(value: &str) -> crate::postgres::Result<()> {
    if value.is_empty()
        || value.chars().count() > 512
        || value.trim() != value
        || value.chars().any(char::is_control)
    {
        return Err(invalid_row());
    }
    Ok(())
}

pub(super) fn validate_agent_identifier(value: &str) -> crate::postgres::Result<()> {
    validate_identifier(value)?;
    if value.chars().any(|character| {
        !(character.is_ascii_alphanumeric() || matches!(character, '-' | '_' | '.'))
    }) {
        return Err(invalid_row());
    }
    Ok(())
}

pub(super) fn validate_text(
    value: &str,
    maximum: usize,
    optional: bool,
) -> crate::postgres::Result<()> {
    if (!optional && value.is_empty())
        || value.chars().count() > maximum
        || value.trim() != value
        || value.contains('\0')
    {
        return Err(invalid_row());
    }
    Ok(())
}
