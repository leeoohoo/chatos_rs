use chatos_local_agent_domain::memory::{MemoryIdentity, ProgramMessage};

#[allow(clippy::too_many_arguments)]
async fn project_program_message_to_memory(
    connection: &mut SqliteConnection,
    owner_user_id: &str,
    source_run_id: &str,
    source_run_input: &Value,
    conversation_id: &str,
    turn_id: &str,
    message_id: &str,
    content: &Value,
    metadata: &Value,
    created_at_unix_ms: i64,
) -> Result<(), ClientStorageError> {
    let source_id = sqlx::query_scalar::<_, String>(
        "SELECT source_id FROM local_memory_projection_config WHERE owner_user_id = ?",
    )
    .bind(owner_user_id)
    .fetch_optional(&mut *connection)
    .await
    .db()?;
    let Some(source_id) = source_id else {
        return Ok(());
    };
    let identity = match MemoryIdentity::from_input(source_run_input) {
        Some(identity) => identity,
        None => {
            legacy_program_memory_identity(
                connection,
                owner_user_id,
                source_run_id,
                conversation_id,
            )
            .await?
        }
    };
    let created_at = DateTime::<Utc>::from_timestamp_millis(created_at_unix_ms)
        .ok_or_else(|| {
            ClientStorageError::InvalidState(
                "program conversation Memory projection timestamp is invalid".to_string(),
            )
        })?
        .to_rfc3339();
    let (thread_id, payload) = ProgramMessage {
        owner_user_id,
        source_run_id,
        source_run_input,
        conversation_id,
        turn_id,
        message_id,
        content,
        metadata,
    }
    .project(identity, &created_at);
    memory_outbox_store::enqueue_on(
        connection,
        message_id,
        owner_user_id,
        &source_id,
        &thread_id,
        &payload,
        created_at_unix_ms,
    )
    .await?;
    Ok(())
}

async fn legacy_program_memory_identity(
    connection: &mut SqliteConnection,
    owner_user_id: &str,
    source_run_id: &str,
    conversation_id: &str,
) -> Result<MemoryIdentity, ClientStorageError> {
    let row = sqlx::query(
        "SELECT run.profile_key, conversation.resource_kind, conversation.resource_id, \
         conversation.title FROM local_agent_runs run \
         JOIN local_conversations conversation \
           ON conversation.conversation_id = ? AND conversation.owner_user_id = ? \
         WHERE run.run_id = ? AND run.owner_user_id = ?",
    )
    .bind(conversation_id)
    .bind(owner_user_id)
    .bind(source_run_id)
    .bind(owner_user_id)
    .fetch_optional(&mut *connection)
    .await
    .db()?;
    let Some(row) = row else {
        return Err(ClientStorageError::InvalidState(
            "program conversation Memory projection requires agent_id".to_string(),
        ));
    };
    let profile: String = row.try_get("profile_key").db()?;
    let kind: Option<String> = row.try_get("resource_kind").db()?;
    MemoryIdentity::legacy(
        &profile,
        kind.as_deref(),
        row.try_get("resource_id").db()?,
        row.try_get("title").db()?,
    )
    .ok_or_else(|| {
        ClientStorageError::InvalidState(
            "program conversation Memory projection requires agent_id".to_string(),
        )
    })
}

fn unix_ms_rfc3339(value: i64) -> Value {
    DateTime::<Utc>::from_timestamp_millis(value)
        .map(|value| Value::String(value.to_rfc3339()))
        .unwrap_or(Value::Null)
}
