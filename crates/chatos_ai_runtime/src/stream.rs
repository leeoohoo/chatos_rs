// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use futures::{Stream, StreamExt};
use serde_json::Value;
use std::future::pending;
use std::time::Duration;
use tokio::time::Instant;
use tokio_util::sync::CancellationToken;

#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct SseStreamStats {
    pub parsed_event_count: usize,
    pub malformed_event_count: usize,
    pub buffered_tail_bytes: usize,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SseStreamError {
    pub message: String,
    pub stats: SseStreamStats,
}

pub(crate) enum SseStreamEndError<E> {
    Aborted,
    ProgressTimeout(Duration),
    Read(E),
}

#[derive(Default)]
struct SseEventBatch {
    events: Vec<Value>,
    malformed_event_count: usize,
}

#[derive(Default)]
struct Utf8ChunkDecoder {
    pending: Vec<u8>,
}

impl Utf8ChunkDecoder {
    fn push(&mut self, bytes: &[u8]) -> String {
        self.pending.extend_from_slice(bytes);
        let mut out = String::new();

        loop {
            match std::str::from_utf8(self.pending.as_slice()) {
                Ok(text) => {
                    out.push_str(text);
                    self.pending.clear();
                    break;
                }
                Err(err) => {
                    let valid_up_to = err.valid_up_to();
                    if valid_up_to > 0 {
                        let valid =
                            std::str::from_utf8(&self.pending[..valid_up_to]).unwrap_or_default();
                        out.push_str(valid);
                        self.pending.drain(..valid_up_to);
                        continue;
                    }

                    if let Some(error_len) = err.error_len() {
                        out.push('\u{FFFD}');
                        self.pending.drain(..error_len);
                        continue;
                    }

                    break;
                }
            }
        }

        out
    }

    fn finish(&mut self) -> String {
        if self.pending.is_empty() {
            return String::new();
        }
        String::from_utf8_lossy(&std::mem::take(&mut self.pending)).to_string()
    }
}

pub fn drain_sse_json_events(buffer: &mut String) -> Vec<Value> {
    drain_sse_json_event_batch(buffer).events
}

fn drain_sse_json_event_batch(buffer: &mut String) -> SseEventBatch {
    let mut batch = SseEventBatch::default();
    while let Some(idx) = buffer.find("\n\n") {
        let packet = buffer[..idx].to_string();
        *buffer = buffer[idx + 2..].to_string();
        let mut data_lines = Vec::new();
        for line in packet.lines() {
            let line = line.trim();
            if !line.starts_with("data:") {
                continue;
            }
            let data = line.trim_start_matches("data:").trim();
            if data == "[DONE]" {
                break;
            }
            if data.is_empty() {
                continue;
            }
            data_lines.push(data);
        }
        if data_lines.is_empty() {
            continue;
        }
        match serde_json::from_str::<Value>(data_lines.join("\n").as_str()) {
            Ok(value) => batch.events.push(value),
            Err(_) => batch.malformed_event_count += 1,
        }
    }
    batch
}

pub async fn consume_sse_stream<S, E, F>(
    stream: S,
    token: Option<CancellationToken>,
    on_event: F,
) -> Result<SseStreamStats, SseStreamError>
where
    S: Stream<Item = Result<bytes::Bytes, E>> + Unpin,
    E: ToString,
    F: FnMut(Value),
{
    consume_sse_stream_with_progress_timeout(stream, token, None, on_event).await
}

pub async fn consume_sse_stream_with_progress_timeout<S, E, F>(
    stream: S,
    token: Option<CancellationToken>,
    progress_timeout: Option<Duration>,
    on_event: F,
) -> Result<SseStreamStats, SseStreamError>
where
    S: Stream<Item = Result<bytes::Bytes, E>> + Unpin,
    E: ToString,
    F: FnMut(Value),
{
    consume_sse_stream_with_end_reason(stream, token, progress_timeout, on_event)
        .await
        .map_err(|(error, stats)| SseStreamError {
            message: error.into_message(|error| error.to_string()),
            stats,
        })
}

impl<E> SseStreamEndError<E> {
    pub(crate) fn into_message(self, read_error_message: impl FnOnce(E) -> String) -> String {
        match self {
            Self::Aborted => "aborted".to_string(),
            Self::ProgressTimeout(timeout) => format!(
                "AI transport error (kind=timeout): no valid SSE event progress for {} ms",
                timeout.as_millis()
            ),
            Self::Read(error) => read_error_message(error),
        }
    }
}

pub(crate) async fn consume_sse_stream_with_end_reason<S, E, F>(
    mut stream: S,
    token: Option<CancellationToken>,
    progress_timeout: Option<Duration>,
    mut on_event: F,
) -> Result<SseStreamStats, (SseStreamEndError<E>, SseStreamStats)>
where
    S: Stream<Item = Result<bytes::Bytes, E>> + Unpin,
    F: FnMut(Value),
{
    let mut buffer = String::new();
    let mut decoder = Utf8ChunkDecoder::default();
    let mut stats = SseStreamStats::default();
    let mut progress_deadline = progress_timeout.map(|timeout| Instant::now() + timeout);

    loop {
        tokio::select! {
            _ = async {
                if let Some(token) = token.as_ref() {
                    token.cancelled().await;
                } else {
                    pending::<()>().await;
                }
            } => {
                stats.buffered_tail_bytes = buffer.len() + decoder.pending.len();
                return Err((SseStreamEndError::Aborted, stats));
            },
            _ = async {
                if let Some(deadline) = progress_deadline {
                    tokio::time::sleep_until(deadline).await;
                } else {
                    pending::<()>().await;
                }
            } => {
                stats.buffered_tail_bytes = buffer.len() + decoder.pending.len();
                return Err((SseStreamEndError::ProgressTimeout(progress_timeout.unwrap_or_default()), stats));
            },
            next = stream.next() => {
                match next {
                    Some(Ok(bytes)) => {
                        let parsed_event_count = stats.parsed_event_count;
                        process_stream_bytes(
                            bytes,
                            &mut decoder,
                            &mut buffer,
                            &mut stats,
                            &mut on_event,
                        );
                        if stats.parsed_event_count > parsed_event_count {
                            progress_deadline = progress_timeout
                                .map(|timeout| Instant::now() + timeout);
                        }
                    }
                    Some(Err(err)) => {
                        stats.buffered_tail_bytes = buffer.len() + decoder.pending.len();
                        return Err((SseStreamEndError::Read(err), stats));
                    }
                    None => break,
                }
            }
        }
    }

    let tail_text = decoder.finish();
    if !tail_text.is_empty() {
        buffer.push_str(&tail_text);
    }
    normalize_sse_line_endings(&mut buffer);
    let tail_stats = flush_stream_tail_events(&mut buffer, &mut on_event);
    stats.parsed_event_count += tail_stats.parsed_event_count;
    stats.malformed_event_count += tail_stats.malformed_event_count;
    stats.buffered_tail_bytes = buffer.len();
    Ok(stats)
}

fn process_stream_bytes<F>(
    bytes: bytes::Bytes,
    decoder: &mut Utf8ChunkDecoder,
    buffer: &mut String,
    stats: &mut SseStreamStats,
    on_event: &mut F,
) where
    F: FnMut(Value),
{
    let text = decoder.push(bytes.as_ref());
    buffer.push_str(&text);
    normalize_sse_line_endings(buffer);
    let batch = drain_sse_json_event_batch(buffer);
    stats.malformed_event_count += batch.malformed_event_count;
    for event in batch.events {
        stats.parsed_event_count += 1;
        on_event(event);
    }
}

fn normalize_sse_line_endings(buffer: &mut String) {
    if buffer.contains("\r\n") {
        *buffer = buffer.replace("\r\n", "\n");
    }
}

fn flush_stream_tail_events<F>(buffer: &mut String, on_event: &mut F) -> SseStreamStats
where
    F: FnMut(Value),
{
    let mut stats = SseStreamStats::default();
    if buffer.trim().is_empty() {
        return stats;
    }

    if buffer
        .lines()
        .any(|line| line.trim_start().starts_with("data:"))
    {
        if !buffer.ends_with("\n\n") {
            buffer.push_str("\n\n");
        }
        let batch = drain_sse_json_event_batch(buffer);
        stats.malformed_event_count += batch.malformed_event_count;
        for event in batch.events {
            stats.parsed_event_count += 1;
            on_event(event);
        }
    }

    let tail = buffer.trim();
    if tail.is_empty() {
        return stats;
    }

    match serde_json::from_str::<Value>(tail) {
        Ok(value) => {
            stats.parsed_event_count += emit_json_value(value, on_event);
            buffer.clear();
        }
        Err(_) => stats.malformed_event_count += 1,
    }
    stats.buffered_tail_bytes = buffer.len();
    stats
}

fn emit_json_value<F>(value: Value, on_event: &mut F) -> usize
where
    F: FnMut(Value),
{
    if let Some(array) = value.as_array() {
        let mut emitted = 0usize;
        for item in array {
            if item.is_object() {
                on_event(item.clone());
                emitted += 1;
            }
        }
        return emitted;
    }

    if value.is_object() {
        on_event(value);
        return 1;
    }
    0
}

#[cfg(test)]
mod tests {
    use bytes::Bytes;
    use futures::{stream, StreamExt};
    use serde_json::json;
    use std::time::{Duration, Instant};

    use super::{
        consume_sse_stream, consume_sse_stream_with_progress_timeout, drain_sse_json_events,
    };

    #[test]
    fn drain_sse_json_events_ignores_done_and_invalid_payloads() {
        let mut buffer = concat!(
            "data: {\"type\":\"delta\",\"text\":\"hi\"}\n\n",
            "data: [DONE]\n\n",
            "data: {bad json}\n\n",
            "data: {\"type\":\"usage\",\"value\":1}\n\n",
            "data: {\"tail\":true}"
        )
        .to_string();

        let events = drain_sse_json_events(&mut buffer);

        assert_eq!(events.len(), 2);
        assert_eq!(events[0], json!({"type":"delta","text":"hi"}));
        assert_eq!(events[1], json!({"type":"usage","value":1}));
        assert_eq!(buffer, "data: {\"tail\":true}");
    }

    #[tokio::test]
    async fn consume_sse_stream_parses_trailing_plain_json_response() {
        let chunks = vec![Ok::<Bytes, String>(Bytes::from(
            "{\"output_text\":\"summary text\",\"status\":\"completed\"}",
        ))];

        let mut events = Vec::new();
        consume_sse_stream(stream::iter(chunks), None, |event| {
            events.push(event);
        })
        .await
        .expect("stream parsing should succeed");

        assert_eq!(events.len(), 1);
        assert_eq!(
            events[0],
            json!({
                "output_text": "summary text",
                "status": "completed"
            })
        );
    }

    #[tokio::test]
    async fn consume_sse_stream_preserves_utf8_split_across_chunks() {
        let packet = "data: {\"type\":\"delta\",\"text\":\"我是\"}\n\n";
        let bytes = packet.as_bytes();
        let split_char = "是".as_bytes();
        let split_at = bytes
            .windows(split_char.len())
            .position(|window| window == split_char)
            .expect("test packet should contain split character");
        let chunks = vec![
            Ok::<Bytes, String>(Bytes::copy_from_slice(&bytes[..split_at + 1])),
            Ok::<Bytes, String>(Bytes::copy_from_slice(&bytes[split_at + 1..split_at + 2])),
            Ok::<Bytes, String>(Bytes::copy_from_slice(&bytes[split_at + 2..])),
        ];

        let mut events = Vec::new();
        consume_sse_stream(stream::iter(chunks), None, |event| {
            events.push(event);
        })
        .await
        .expect("stream parsing should succeed");

        assert_eq!(events.len(), 1);
        assert_eq!(events[0], json!({"type":"delta","text":"我是"}));
    }

    #[tokio::test]
    async fn consume_sse_stream_counts_malformed_packets() {
        let chunks = vec![Ok::<Bytes, String>(Bytes::from(concat!(
            "data: {bad json}\n\n",
            "data: {\"type\":\"usage\",\"value\":1}\n\n"
        )))];

        let mut events = Vec::new();
        let stats = consume_sse_stream(stream::iter(chunks), None, |event| {
            events.push(event);
        })
        .await
        .expect("stream consumption should finish with diagnostics");

        assert_eq!(stats.parsed_event_count, 1);
        assert_eq!(stats.malformed_event_count, 1);
        assert_eq!(events, vec![json!({"type":"usage","value":1})]);
    }

    #[tokio::test]
    async fn consume_sse_stream_accepts_crlf_and_multiline_data_packets() {
        let chunks = vec![
            Ok::<Bytes, String>(Bytes::from("data: {\"type\":\"delta\",\r")),
            Ok::<Bytes, String>(Bytes::from("\n data: \"text\":\"hello\"}\r\n\r\n")),
        ];

        let mut events = Vec::new();
        let stats = consume_sse_stream(stream::iter(chunks), None, |event| {
            events.push(event);
        })
        .await
        .expect("CRLF SSE packet should parse");

        assert_eq!(stats.parsed_event_count, 1);
        assert_eq!(stats.malformed_event_count, 0);
        assert_eq!(events, vec![json!({"type":"delta","text":"hello"})]);
    }

    #[tokio::test]
    async fn json_content_containing_data_urls_is_not_an_sse_frame() {
        let value = json!({"content":"data:image/png;base64,YQ=="});
        let mut events = Vec::new();
        consume_sse_stream(
            stream::iter([Ok::<Bytes, String>(Bytes::from(value.to_string()))]),
            None,
            |event| events.push(event),
        )
        .await
        .unwrap();
        assert_eq!(events, vec![value]);
    }

    #[tokio::test]
    async fn valid_event_progress_timeout_is_not_reset_by_sse_heartbeats() {
        let chunks = stream::unfold(0usize, |index| async move {
            tokio::time::sleep(Duration::from_millis(10)).await;
            let chunk = if index == 0 {
                "data: {\"type\":\"delta\",\"text\":\"started\"}\n\n"
            } else {
                ": keepalive\n\n"
            };
            Some((Ok::<Bytes, String>(Bytes::from(chunk)), index + 1))
        })
        .boxed();
        let started_at = Instant::now();

        let error = consume_sse_stream_with_progress_timeout(
            chunks,
            None,
            Some(Duration::from_millis(50)),
            |_| {},
        )
        .await
        .expect_err("heartbeats must not keep a stalled model response alive");

        assert_eq!(error.stats.parsed_event_count, 1);
        assert!(error.message.contains("kind=timeout"));
        assert!(error.message.contains("no valid SSE event progress"));
        assert!(started_at.elapsed() < Duration::from_millis(500));
    }
}
