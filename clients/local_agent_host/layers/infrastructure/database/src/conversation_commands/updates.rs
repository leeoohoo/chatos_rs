async fn increment_conversation_version(
    connection: &mut PgConnection,
    conversation_id: &str,
    expected_version: u64,
    now_unix_ms: i64,
) -> Result<(), ClientStorageError> {
    let expected_version = i64::try_from(expected_version).map_err(|_| {
        ClientStorageError::InvalidState("conversation version exceeds i64".to_string())
    })?;
    let updated = sqlx::query(
        "UPDATE local_conversations SET version = version + 1, updated_at_unix_ms = $1 \
         WHERE conversation_id = $2 AND version = $3",
    )
    .bind(now_unix_ms)
    .bind(conversation_id)
    .bind(expected_version)
    .execute(&mut *connection)
    .await
    .db()?;
    if updated.rows_affected() != 1 {
        return Err(ClientStorageError::Conflict(format!(
            "conversation changed while updating Turn: {conversation_id}"
        )));
    }
    Ok(())
}

pub(super) async fn build_update(
    connection: &mut PgConnection,
    conversation_id: &str,
    turn_id: &str,
    message_id: Option<&str>,
    run: LocalAgentRunRecord,
) -> Result<LocalConversationTurnUpdate, ClientStorageError> {
    // Read only rows belonging to this mutation while holding the writer.
    let conversation =
        fetch_conversation_record_for_owner(connection, &run.owner_user_id, conversation_id)
            .await?
            .ok_or_else(|| ClientStorageError::NotFound(conversation_id.to_string()))?;
    let turn = sqlx::query(
        "SELECT turn_id, conversation_id, user_message_id, run_id, status, \
         created_at_unix_ms, updated_at_unix_ms FROM local_conversation_turns \
         WHERE turn_id = $1 AND conversation_id = $2",
    )
    .bind(turn_id)
    .bind(conversation_id)
    .fetch_optional(&mut *connection)
    .await
    .db()?
    .map(decode_turn)
    .transpose()?
    .ok_or_else(|| ClientStorageError::NotFound(turn_id.to_string()))?;
    let (message, attachments) = if let Some(id) = message_id {
        let message = sqlx::query(
            "SELECT message_id, conversation_id, turn_id, ordinal, role, content_json, \
             metadata_json, created_at_unix_ms FROM local_conversation_messages \
             WHERE message_id = $1 AND turn_id = $2 AND conversation_id = $3",
        )
        .bind(id)
        .bind(turn_id)
        .bind(conversation_id)
        .fetch_optional(&mut *connection)
        .await
        .db()?
        .map(decode_message)
        .transpose()?
        .ok_or_else(|| ClientStorageError::NotFound(id.to_string()))?;
        let attachments = sqlx::query(
            "SELECT attachment_id, conversation_id, turn_id, message_id, ordinal, display_name, \
             media_type, byte_size, sha256, authorized_local_ref, metadata_json, created_at_unix_ms \
             FROM local_conversation_message_attachments WHERE message_id = $1 \
             AND turn_id = $2 AND conversation_id = $3 ORDER BY ordinal",
        )
        .bind(id)
        .bind(turn_id)
        .bind(conversation_id)
        .fetch_all(&mut *connection)
        .await.db()?
        .into_iter()
        .map(decode_attachment)
        .collect::<Result<Vec<_>, _>>()?;
        (Some(message), attachments)
    } else {
        (None, Vec::new())
    };
    Ok(LocalConversationTurnUpdate {
        conversation,
        turn,
        message,
        attachments,
        run,
    })
}
