use super::*;

pub(super) const MAXIMUM_CONTENT_READ_BYTES: usize = 2 * 1_024;
const MAXIMUM_MODEL_IMAGE_BYTES: usize = 2 * 1_024 * 1_024;
const MAXIMUM_SOURCE_PIXELS: u64 = 40_000_000;

pub(super) async fn execute_attachment_read(
    app: &AppHandle,
    owner_user_id: &str,
    claim: &LocalAgentToolClaim,
) -> Result<LocalAgentToolOutcome, String> {
    let arguments = claim
        .invocation
        .arguments
        .as_object()
        .ok_or_else(|| "The local attachment arguments are invalid.".to_string())?;
    let offset = integer_argument(arguments, "offset", 0)?;
    let limit = integer_argument(arguments, "limit", 16_384)?;
    if offset < 0 || !(1..=65_536).contains(&limit) {
        return Err("The local attachment arguments are invalid.".into());
    }
    let host = app.state::<HostManager>();
    let delivery = if claim.invocation.tool_name == READ_IMAGE_TOOL_NAME {
        "model"
    } else {
        arguments
            .get("delivery")
            .and_then(Value::as_str)
            .unwrap_or("content")
    };
    if !matches!(delivery, "model" | "content") {
        return Err(
            "This Windows attachment worker supports model or content delivery only.".into(),
        );
    }
    let attachment = if arguments.contains_key("attachment_id") {
        host.execute(HostCommand::ResolveToolAttachment(
            ResolveToolAttachmentCommand {
                owner_user_id: owner_user_id.to_owned(),
                invocation_id: claim.invocation.invocation_id.clone(),
                claim_token: claim.claim_token.clone(),
                expected_version: claim.invocation.version,
            },
        ))
        .await?
    } else {
        let authorized_local_ref = string_argument(arguments, "authorized_local_ref")?;
        let run = host
            .execute(HostCommand::GetRun(GetRunCommand {
                owner_user_id: owner_user_id.to_owned(),
                run_id: claim.invocation.run_id.clone(),
            }))
            .await?;
        let HostResult::Run { run } = run else {
            return Err("The local attachment Run context is invalid.".into());
        };
        let conversation_id = run.input["source_conversation_id"]
            .as_str()
            .or_else(|| run.input["conversation_id"].as_str())
            .filter(|value| !value.is_empty())
            .ok_or("The local attachment Run context is invalid.")?;
        let result = host
            .execute(HostCommand::GetConversationAttachment(
                GetConversationAttachmentCommand {
                    owner_user_id: owner_user_id.to_owned(),
                    conversation_id: conversation_id.to_owned(),
                    authorized_local_ref: authorized_local_ref.to_owned(),
                },
            ))
            .await?;
        if let HostResult::ConversationAttachment {
            attachment: Some(attachment),
        } = &result
        {
            if attachment.conversation_id != conversation_id {
                return Err("The attachment does not belong to the requested conversation.".into());
            }
        }
        result
    };
    let HostResult::ConversationAttachment { attachment } = attachment else {
        return Err("Local Agent Host returned an unexpected attachment result".into());
    };
    let attachment = attachment
        .ok_or_else(|| "The attachment is not authorized for this conversation.".to_string())?;
    if delivery == "content"
        && attachment
            .media_type
            .to_ascii_lowercase()
            .starts_with("image/")
    {
        return Err("Use read_image to inspect this image attachment.".into());
    }
    let vault = app.state::<AttachmentManager>();
    let bytes =
        vault.verified_record_bytes(owner_user_id, &attachment.conversation_id, &attachment)?;
    let output = if delivery == "model" {
        let image_url = model_image_url(&attachment, &bytes)?;
        let renewed = host
            .execute(HostCommand::RenewToolClaim(RenewToolClaimCommand {
                owner_user_id: owner_user_id.to_owned(),
                invocation_id: claim.invocation.invocation_id.clone(),
                claim_token: claim.claim_token.clone(),
                expected_version: claim.invocation.version,
                lease_duration_ms: 75_000,
            }))
            .await?;
        if !matches!(renewed, HostResult::ToolClaimRenewed { renewed: true }) {
            return Err("The image-reading tool claim expired.".into());
        }
        let result = host
            .execute(HostCommand::InterpretAttachmentImage(
                InterpretAttachmentImageCommand {
                    owner_user_id: owner_user_id.to_owned(),
                    invocation_id: claim.invocation.invocation_id.clone(),
                    claim_token: claim.claim_token.clone(),
                    expected_version: claim.invocation.version,
                    image_url,
                },
            ))
            .await?;
        let HostResult::AttachmentImageInterpretation { description } = result else {
            return Err("The Local Agent Host returned an invalid image description.".into());
        };
        json!({
            "text": description,
            "display_name": attachment.display_name,
            "sha256_verified": true,
        })
    } else {
        content_output(&attachment, &bytes, offset as usize, limit as usize)?
    };
    Ok(LocalAgentToolOutcome::Succeeded { output })
}

pub(super) fn content_output(
    attachment: &chatos_local_agent_protocol::LocalConversationAttachmentRecord,
    bytes: &[u8],
    offset: usize,
    limit: usize,
) -> Result<Value, String> {
    if offset > bytes.len() {
        return Err("The local attachment offset is invalid.".into());
    }
    let count = limit
        .min(MAXIMUM_CONTENT_READ_BYTES)
        .min(bytes.len() - offset);
    let end = offset + count;
    let slice = &bytes[offset..end];
    let (encoding, content) = match std::str::from_utf8(slice) {
        Ok(text) => ("utf-8", text.to_owned()),
        Err(_) => ("base64", BASE64.encode(slice)),
    };
    Ok(json!({
        "display_name": attachment.display_name,
        "media_type": attachment.media_type,
        "byte_size": attachment.byte_size,
        "sha256": attachment.sha256,
        "sha256_verified": true,
        "offset": offset,
        "next_offset": (end < bytes.len()).then_some(end),
        "encoding": encoding,
        "content": content,
        "delivery": "content"
    }))
}

pub(super) fn model_image_url(
    attachment: &chatos_local_agent_protocol::LocalConversationAttachmentRecord,
    bytes: &[u8],
) -> Result<String, String> {
    if !attachment
        .media_type
        .to_ascii_lowercase()
        .starts_with("image/")
    {
        return Err("This attachment is not an image. Use content delivery for text.".into());
    }
    let (model_mime, model_bytes) = normalize_verified_image(&attachment.media_type, bytes)?;
    Ok(format!(
        "data:{model_mime};base64,{}",
        BASE64.encode(model_bytes)
    ))
}

pub(crate) fn normalize_verified_image(
    _declared_media_type: &str,
    bytes: &[u8],
) -> Result<(String, Vec<u8>), String> {
    let reader = ImageReader::new(Cursor::new(bytes))
        .with_guessed_format()
        .map_err(|_| "The verified attachment could not be decoded as an image.".to_string())?;
    let format = reader.format();
    let mut decoder = reader
        .into_decoder()
        .map_err(|_| "The verified attachment could not be decoded as an image.".to_string())?;
    let orientation = decoder
        .orientation()
        .map_err(|_| "The verified attachment image metadata is invalid.".to_string())?;
    let mut image = DynamicImage::from_decoder(decoder)
        .map_err(|_| "The verified attachment could not be decoded as an image.".to_string())?;
    let (width, height) = image.dimensions();
    if width == 0
        || height == 0
        || u64::from(width).saturating_mul(u64::from(height)) > MAXIMUM_SOURCE_PIXELS
    {
        return Err("The verified image exceeds the safe pixel limit.".into());
    }
    let original_mime = format.and_then(model_media_type);
    let preserve_original = orientation == Orientation::NoTransforms
        && bytes.len() <= MAXIMUM_MODEL_IMAGE_BYTES
        && width <= 4_096
        && height <= 4_096;
    if let Some(mime) = original_mime.filter(|_| preserve_original) {
        return Ok((mime.to_owned(), bytes.to_vec()));
    }
    image.apply_orientation(orientation);
    normalize_model_image(&image).map(|(bytes, mime)| (mime, bytes))
}

fn model_media_type(format: ImageFormat) -> Option<&'static str> {
    match format {
        ImageFormat::Png => Some("image/png"),
        ImageFormat::Jpeg => Some("image/jpeg"),
        ImageFormat::WebP => Some("image/webp"),
        _ => None,
    }
}

fn normalize_model_image(image: &image::DynamicImage) -> Result<(Vec<u8>, String), String> {
    for maximum in [4_096, 3_072, 2_048, 1_536] {
        let thumbnail = image.thumbnail(maximum, maximum).to_rgb8();
        for quality in [88, 72] {
            let mut encoded = Vec::new();
            JpegEncoder::new_with_quality(&mut encoded, quality)
                .encode_image(&thumbnail)
                .map_err(|_| "The verified image could not be normalized.".to_string())?;
            if encoded.len() <= MAXIMUM_MODEL_IMAGE_BYTES {
                return Ok((encoded, "image/jpeg".into()));
            }
        }
    }
    Err("The image could not fit the model transport budget.".into())
}

fn string_argument<'a>(arguments: &'a Map<String, Value>, field: &str) -> Result<&'a str, String> {
    arguments
        .get(field)
        .and_then(Value::as_str)
        .filter(|value| !value.is_empty())
        .ok_or_else(|| format!("The local attachment field is invalid: {field}."))
}

fn integer_argument(
    arguments: &Map<String, Value>,
    field: &str,
    default: i64,
) -> Result<i64, String> {
    match arguments.get(field) {
        None => Ok(default),
        Some(value) => value
            .as_i64()
            .ok_or_else(|| format!("The local attachment field is invalid: {field}.")),
    }
}

pub(super) fn safe_error(error: String) -> String {
    let lowered = error.to_ascii_lowercase();
    if [
        "authorization",
        "api_key",
        "apikey",
        "access_token",
        "password",
    ]
    .iter()
    .any(|needle| lowered.contains(needle))
    {
        "Local attachment access failed; sensitive details were hidden.".into()
    } else {
        error.chars().take(1_000).collect()
    }
}
