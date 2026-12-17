use super::*;

impl MediaStudioManager {
    pub(super) fn protocol_response(
        &self,
        request: http::Request<Vec<u8>>,
    ) -> http::Response<Vec<u8>> {
        match self.protocol_body(request.uri().path()) {
            Ok((mime_type, body)) => media_preview_response(&request, &mime_type, body),
            Err(status) => http::Response::builder()
                .status(status)
                .header(http::header::CONTENT_TYPE, "text/plain; charset=utf-8")
                .header("Cache-Control", "no-store")
                .body(b"Media preview unavailable".to_vec())
                .expect("valid media preview error response"),
        }
    }

    pub(super) fn protocol_body(&self, path: &str) -> Result<(String, Vec<u8>), http::StatusCode> {
        let parts = path.trim_start_matches('/').split('/').collect::<Vec<_>>();
        if parts.len() != 3 && parts.len() != 4 {
            return Err(http::StatusCode::BAD_REQUEST);
        }
        let (owner_hash, authentication_generation) = {
            let session = self
                .preview_session
                .lock()
                .map_err(|_| http::StatusCode::SERVICE_UNAVAILABLE)?;
            let active = session.as_ref().ok_or(http::StatusCode::UNAUTHORIZED)?;
            if !valid_uuid(parts[0]) || active.token != parts[0] {
                return Err(http::StatusCode::UNAUTHORIZED);
            }
            (active.owner_hash.clone(), active.authentication_generation)
        };
        match parts.as_slice() {
            [_, record_id, content_token]
                if valid_uuid(record_id) && valid_content_token(content_token) =>
            {
                self.history
                    .read_history_asset(&owner_hash, record_id, content_token)
                    .or_else(|_| {
                        self.video_history
                            .read_asset(&owner_hash, record_id, content_token)
                    })
                    .map_err(|_| http::StatusCode::NOT_FOUND)
            }
            [_, "reference", presentation_id, token]
                if valid_uuid(presentation_id) && valid_uuid(token) =>
            {
                self.references
                    .preview_asset(
                        &owner_hash,
                        authentication_generation,
                        presentation_id,
                        token,
                    )
                    .map_err(|_| http::StatusCode::NOT_FOUND)
            }
            _ => Err(http::StatusCode::BAD_REQUEST),
        }
    }
}

pub(super) fn media_preview_response(
    request: &http::Request<Vec<u8>>,
    mime_type: &str,
    body: Vec<u8>,
) -> http::Response<Vec<u8>> {
    let total_length = body.len() as u64;
    let base_headers = |builder: http::response::Builder| {
        builder
            .header(http::header::ACCEPT_RANGES, "bytes")
            // Media previews are served from `chatos-media.localhost`, while the
            // application document runs on `tauri.localhost`.  WebView2 treats
            // range-backed media requests as cross-origin, so expose the
            // protocol's CORS contract explicitly instead of relying on the
            // custom-scheme defaults.
            .header("Access-Control-Allow-Origin", "*")
            .header("Access-Control-Allow-Methods", "GET, HEAD, OPTIONS")
            .header("Access-Control-Allow-Headers", "Range, Content-Type")
            .header("Access-Control-Expose-Headers", "Content-Range")
            .header("X-Content-Type-Options", "nosniff")
            .header("Cache-Control", "no-store")
    };
    if request.method() == http::Method::OPTIONS {
        return base_headers(
            http::Response::builder()
                .status(http::StatusCode::NO_CONTENT)
                .header(http::header::CONTENT_LENGTH, 0),
        )
        .body(Vec::new())
        .expect("valid media options response");
    }
    if request.method() == http::Method::HEAD {
        return base_headers(
            http::Response::builder()
                .status(http::StatusCode::OK)
                .header(http::header::CONTENT_TYPE, mime_type)
                .header(http::header::CONTENT_LENGTH, total_length),
        )
        .body(Vec::new())
        .expect("valid media head response");
    }
    let range_header = request
        .headers()
        .get(http::header::RANGE)
        .and_then(|value| value.to_str().ok());
    let ranges = match range_header {
        Some(value) => match parse_byte_ranges(value, total_length) {
            Ok(ranges) => Some(ranges),
            Err(()) => {
                return base_headers(
                    http::Response::builder()
                        .status(http::StatusCode::RANGE_NOT_SATISFIABLE)
                        .header(
                            http::header::CONTENT_RANGE,
                            format!("bytes */{total_length}"),
                        )
                        .header(http::header::CONTENT_LENGTH, 0),
                )
                .header("Cache-Control", "no-store")
                .body(Vec::new())
                .expect("valid media range error response");
            }
        },
        None => None,
    };

    let Some(ranges) = ranges else {
        return base_headers(
            http::Response::builder()
                .status(http::StatusCode::OK)
                .header(http::header::CONTENT_TYPE, mime_type)
                .header(http::header::CONTENT_LENGTH, body.len()),
        )
        .body(body)
        .expect("valid media preview response");
    };
    if ranges.len() == 1 {
        let (start, end) = ranges[0];
        let body = body[start as usize..=end as usize].to_vec();
        return base_headers(
            http::Response::builder()
                .status(http::StatusCode::PARTIAL_CONTENT)
                .header(http::header::CONTENT_TYPE, mime_type)
                .header(http::header::CONTENT_LENGTH, body.len())
                .header(
                    http::header::CONTENT_RANGE,
                    format!("bytes {start}-{end}/{total_length}"),
                ),
        )
        .body(body)
        .expect("valid media range response");
    }

    let boundary = "chatos-media-range";
    let mut multipart = Vec::new();
    for (start, end) in ranges {
        multipart.extend_from_slice(format!("\r\n--{boundary}\r\n").as_bytes());
        multipart.extend_from_slice(format!("Content-Type: {mime_type}\r\n").as_bytes());
        multipart.extend_from_slice(
            format!("Content-Range: bytes {start}-{end}/{total_length}\r\n\r\n").as_bytes(),
        );
        multipart.extend_from_slice(&body[start as usize..=end as usize]);
    }
    multipart.extend_from_slice(format!("\r\n--{boundary}--\r\n").as_bytes());
    base_headers(
        http::Response::builder()
            .status(http::StatusCode::PARTIAL_CONTENT)
            .header(
                http::header::CONTENT_TYPE,
                format!("multipart/byteranges; boundary={boundary}"),
            )
            .header(http::header::CONTENT_LENGTH, multipart.len()),
    )
    .body(multipart)
    .expect("valid multipart media range response")
}

pub(super) fn parse_byte_ranges(value: &str, total_length: u64) -> Result<Vec<(u64, u64)>, ()> {
    if total_length == 0 {
        return Err(());
    }
    let value = value.trim();
    let Some(value) = value.strip_prefix("bytes=").map(str::trim) else {
        return Err(());
    };
    let values = value.split(',').map(str::trim).collect::<Vec<_>>();
    if values.is_empty() || values.len() > 16 || values.iter().any(|value| value.is_empty()) {
        return Err(());
    }
    values
        .into_iter()
        .map(|value| {
            let Some((start, end)) = value.split_once('-') else {
                return Err(());
            };
            let start = start.trim();
            let end = end.trim();
            let (start, end) = if start.is_empty() {
                let suffix_length = end.parse::<u64>().map_err(|_| ())?;
                if suffix_length == 0 {
                    return Err(());
                }
                (
                    total_length.saturating_sub(suffix_length),
                    total_length.saturating_sub(1),
                )
            } else {
                let start = start.parse::<u64>().map_err(|_| ())?;
                let end = if end.is_empty() {
                    total_length.saturating_sub(1)
                } else {
                    end.parse::<u64>()
                        .map_err(|_| ())?
                        .min(total_length.saturating_sub(1))
                };
                (start, end)
            };
            if start > end || start >= total_length {
                return Err(());
            }
            let end = start.saturating_add((end - start).min(1024 * 1024 - 1));
            Ok((start, end))
        })
        .collect()
}
