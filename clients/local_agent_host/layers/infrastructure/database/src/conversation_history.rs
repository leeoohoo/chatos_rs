// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::{
    conversation_store::{
        decode_attachment, decode_message, decode_turn, fetch_conversation_record_for_owner,
    },
    ClientStorageError, SqliteClientStorage, SqliteResultExt,
};
use chatos_local_agent_protocol::{
    LocalConversationAttachmentRecord, LocalConversationHistoryPage,
    LocalConversationMessageRecord, LocalConversationTurnRecord,
    LOCAL_CONVERSATION_MAX_HISTORY_PAGE_SIZE,
};
use sqlx::{QueryBuilder, Sqlite, SqliteConnection};

pub(super) async fn get_conversation_history(
    storage: &SqliteClientStorage,
    owner_user_id: &str,
    conversation_id: &str,
    before_ordinal: Option<u64>,
    limit: u32,
) -> Result<LocalConversationHistoryPage, ClientStorageError> {
    if limit == 0 || limit > LOCAL_CONVERSATION_MAX_HISTORY_PAGE_SIZE {
        return Err(ClientStorageError::InvalidState(format!(
            "conversation history limit must be between 1 and \
             {LOCAL_CONVERSATION_MAX_HISTORY_PAGE_SIZE}"
        )));
    }
    let before_ordinal = before_ordinal
        .map(|value| {
            i64::try_from(value).map_err(|_| {
                ClientStorageError::InvalidState("history cursor exceeds i64".to_string())
            })
        })
        .transpose()?;
    if before_ordinal == Some(0) {
        return Err(ClientStorageError::InvalidState(
            "history cursor must be greater than zero".to_string(),
        ));
    }
    let mut connection = storage.pool.begin().await.db()?;
    let conversation =
        fetch_conversation_record_for_owner(&mut connection, owner_user_id, conversation_id)
            .await?
            .ok_or_else(|| ClientStorageError::NotFound(conversation_id.to_string()))?;
    // Anchor each Turn on its original user message. Late Task deliveries can
    // have ordinals beyond several newer Turns and must never move the cursor.
    // The limit is a message budget, with the last Turn returned in full.
    let anchors = sqlx::query_as::<_, (String, i64, i64)>(
        "SELECT m.turn_id, m.ordinal, \
           (SELECT COUNT(*) FROM local_conversation_messages child WHERE child.turn_id = m.turn_id) \
         FROM local_conversation_messages m \
         WHERE m.conversation_id = ? AND m.ordinal <= ? \
           AND EXISTS (SELECT 1 FROM local_conversation_turns t \
                       WHERE t.user_message_id = m.message_id AND t.turn_id = m.turn_id) \
         ORDER BY m.ordinal DESC LIMIT ?",
    )
    .bind(conversation_id)
    .bind(before_ordinal.map_or(i64::MAX, |ordinal| ordinal - 1))
    .bind(i64::from(limit) + 1)
    .fetch_all(&mut *connection)
    .await
    .db()?;
    let mut remaining = i64::from(limit);
    let mut turn_ids = Vec::new();
    let mut oldest = None;
    let mut next_before_cursor = None;
    for (turn_id, ordinal, count) in anchors {
        if remaining <= 0 {
            next_before_cursor = oldest;
            break;
        }
        remaining -= count;
        oldest = Some(ordinal);
        turn_ids.push(turn_id);
    }
    let messages = fetch_messages_for_turns(&mut connection, conversation_id, &turn_ids).await?;
    let (turns, attachments) = if turn_ids.is_empty() {
        (Vec::new(), Vec::new())
    } else {
        (
            fetch_turns(&mut connection, conversation_id, &turn_ids).await?,
            fetch_attachments(&mut connection, conversation_id, &turn_ids).await?,
        )
    };
    connection.commit().await.db()?;
    Ok(LocalConversationHistoryPage {
        pending_turn_ids: None,
        unavailable_turn_ids: Vec::new(),
        task_graph_turn_ids: None,
        active_task_turn_ids: None,
        conversation,
        turns,
        messages,
        attachments,
        visible_replies: None,
        next_before_cursor: next_before_cursor.map(|value| value.to_string()),
    })
}

pub(super) async fn get_conversation_turns(
    storage: &SqliteClientStorage,
    owner_user_id: &str,
    conversation_id: &str,
    turn_ids: &[String],
) -> Result<LocalConversationHistoryPage, ClientStorageError> {
    let mut connection = storage.pool.begin().await.db()?;
    let conversation =
        fetch_conversation_record_for_owner(&mut connection, owner_user_id, conversation_id)
            .await?
            .ok_or_else(|| ClientStorageError::NotFound(conversation_id.to_string()))?;
    let turns = fetch_turns(&mut connection, conversation_id, turn_ids).await?;
    let messages = fetch_messages_for_turns(&mut connection, conversation_id, turn_ids).await?;
    let attachments = fetch_attachments(&mut connection, conversation_id, turn_ids).await?;
    connection.commit().await.db()?;
    Ok(LocalConversationHistoryPage {
        pending_turn_ids: None,
        unavailable_turn_ids: Vec::new(),
        task_graph_turn_ids: None,
        active_task_turn_ids: None,
        conversation,
        turns,
        messages,
        attachments,
        visible_replies: None,
        next_before_cursor: None,
    })
}

async fn fetch_messages_for_turns(
    connection: &mut SqliteConnection,
    conversation_id: &str,
    turn_ids: &[String],
) -> Result<Vec<LocalConversationMessageRecord>, ClientStorageError> {
    if turn_ids.is_empty() {
        return Ok(Vec::new());
    }
    let mut query = QueryBuilder::<Sqlite>::new(
        "SELECT message_id, conversation_id, turn_id, ordinal, role, content_json, \
         metadata_json, created_at_unix_ms FROM local_conversation_messages \
         INDEXED BY local_conversation_messages_turn WHERE conversation_id = ",
    );
    query.push_bind(conversation_id).push(" AND turn_id IN (");
    {
        let mut separated = query.separated(", ");
        for turn_id in turn_ids {
            separated.push_bind(turn_id);
        }
    }
    query.push(") ORDER BY ordinal");
    query
        .build()
        .fetch_all(&mut *connection)
        .await
        .db()?
        .into_iter()
        .map(decode_message)
        .collect()
}

async fn fetch_turns(
    connection: &mut SqliteConnection,
    conversation_id: &str,
    turn_ids: &[String],
) -> Result<Vec<LocalConversationTurnRecord>, ClientStorageError> {
    if turn_ids.is_empty() {
        return Ok(Vec::new());
    }
    let mut query = QueryBuilder::<Sqlite>::new(
        "SELECT turn_id, conversation_id, user_message_id, run_id, status, \
         created_at_unix_ms, updated_at_unix_ms FROM local_conversation_turns \
         WHERE conversation_id = ",
    );
    query.push_bind(conversation_id).push(" AND turn_id IN (");
    {
        let mut separated = query.separated(", ");
        for turn_id in turn_ids {
            separated.push_bind(turn_id);
        }
    }
    query.push(") ORDER BY created_at_unix_ms, turn_id");
    query
        .build()
        .fetch_all(&mut *connection)
        .await
        .db()?
        .into_iter()
        .map(decode_turn)
        .collect()
}

async fn fetch_attachments(
    connection: &mut SqliteConnection,
    conversation_id: &str,
    turn_ids: &[String],
) -> Result<Vec<LocalConversationAttachmentRecord>, ClientStorageError> {
    if turn_ids.is_empty() {
        return Ok(Vec::new());
    }
    let mut query = attachment_query(conversation_id, turn_ids);
    query
        .build()
        .fetch_all(&mut *connection)
        .await
        .db()?
        .into_iter()
        .map(decode_attachment)
        .collect()
}

// Start at the requested Turns, then seek attachments by message. Filtering
// only on attachment conversation/Turn would scan all attachments in v60.
fn attachment_query(conversation_id: &str, turn_ids: &[String]) -> QueryBuilder<Sqlite> {
    let mut query = QueryBuilder::<Sqlite>::new(
        "SELECT a.attachment_id, a.conversation_id, a.turn_id, a.message_id, a.ordinal, \
         a.display_name, a.media_type, a.byte_size, a.sha256, a.authorized_local_ref, \
         a.metadata_json, a.created_at_unix_ms FROM local_conversation_messages m \
         INDEXED BY local_conversation_messages_turn \
         JOIN local_conversation_message_attachments a ON a.message_id = m.message_id \
           AND a.turn_id = m.turn_id AND a.conversation_id = m.conversation_id \
         WHERE m.conversation_id = ",
    );
    query.push_bind(conversation_id).push(" AND m.turn_id IN (");
    let mut separated = query.separated(", ");
    for turn_id in turn_ids {
        separated.push_bind(turn_id);
    }
    query.push(") ORDER BY m.ordinal, a.ordinal");
    query
}

#[cfg(test)]
mod tests;
