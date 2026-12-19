//! Upgrade only the columns owned by the store being opened. The shared database
//! can already have a macOS migration history, which Windows must not advance.
use rusqlite::{Connection, TransactionBehavior};

#[cfg(test)]
pub(crate) const V11: &str = include_str!(
    "../../../../macos/Tests/ChatOSConnectorTests/Fixtures/AgentGroupChatSchemaV11.sql"
);

pub(crate) fn profiles(db: &mut Connection) -> rusqlite::Result<()> {
    migrate(db, &[
        ("local_agent_profiles", "thinking_level", "TEXT"),
        ("local_agent_profiles", "heartbeat_enabled", "INTEGER NOT NULL DEFAULT 0 CHECK(heartbeat_enabled IN (0, 1))"),
        ("local_agent_profiles", "heartbeat_interval_seconds", "INTEGER NOT NULL DEFAULT 900 CHECK(heartbeat_interval_seconds BETWEEN 60 AND 86400)"),
        ("local_agent_profiles", "heartbeat_prompt", "TEXT NOT NULL DEFAULT ''"),
        ("local_agent_profiles", "last_heartbeat_at_unix_ms", "INTEGER"),
        ("local_agent_profiles", "next_heartbeat_at_unix_ms", "INTEGER"),
        ("local_agent_profiles", "avatar_data", "BLOB"),
    ])
}

pub(crate) fn conversations(db: &mut Connection) -> rusqlite::Result<()> {
    migrate(db, &[
        // A default recipient is not an explicit project manager assignment.
        ("project_agent_rooms", "project_manager_agent_id", "TEXT"),
        // Old metadata carries no digest. Leave it unverified instead of trusting a local file.
        ("project_agent_message_attachments", "sha256", "TEXT"),
        ("project_agent_message_attachments", "sync_status", "TEXT NOT NULL DEFAULT 'local_only' CHECK(sync_status IN ('local_only', 'queued', 'uploading', 'synced', 'failed'))"),
        ("project_agent_message_attachments", "source_document_ref", "TEXT"),
    ])
}

type Column = (&'static str, &'static str, &'static str);

fn missing(db: &Connection, columns: &[Column]) -> rusqlite::Result<Vec<Column>> {
    let mut has_column = db.prepare(
        "SELECT EXISTS (SELECT 1 FROM pragma_table_info(?1) WHERE name = ?2 COLLATE NOCASE)",
    )?;
    let mut result = Vec::new();
    for &(table, name, definition) in columns {
        if !has_column.query_row([table, name], |row| row.get::<_, bool>(0))? {
            result.push((table, name, definition));
        }
    }
    Ok(result)
}

fn migrate(db: &mut Connection, columns: &[Column]) -> rusqlite::Result<()> {
    if missing(db, columns)?.is_empty() {
        return Ok(());
    }
    // Recheck after taking the write lock in case another opener just upgraded the file.
    let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
    for (table, name, definition) in missing(&tx, columns)? {
        tx.execute(
            &format!("ALTER TABLE {table} ADD COLUMN {name} {definition}"),
            [],
        )?;
    }
    tx.commit()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preserves_existing_columns_during_partial_upgrade() {
        let mut db = Connection::open_in_memory().unwrap();
        db.execute_batch(V11).unwrap();
        db.execute_batch(
            "ALTER TABLE local_agent_profiles ADD COLUMN heartbeat_enabled INTEGER NOT NULL DEFAULT 0;
             ALTER TABLE local_agent_profiles ADD COLUMN avatar_data BLOB;
             UPDATE local_agent_profiles SET heartbeat_enabled = 1, avatar_data = X'CAFE';"
        ).unwrap();
        profiles(&mut db).unwrap();
        profiles(&mut db).unwrap();
        let values: (bool, String, i64) = db.query_row(
            "SELECT heartbeat_enabled, hex(avatar_data), heartbeat_interval_seconds FROM local_agent_profiles",
            [], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?))
        ).unwrap();
        assert_eq!(values, (true, "CAFE".into(), 900));
    }

    #[test]
    fn failure_on_second_table_rolls_back_first_alter() {
        let mut db = Connection::open_in_memory().unwrap();
        db.execute_batch("CREATE TABLE project_agent_rooms (id TEXT PRIMARY KEY);")
            .unwrap();
        assert!(conversations(&mut db).is_err());
        let columns: i64 = db
            .query_row(
                "SELECT count(*) FROM pragma_table_info('project_agent_rooms')",
                [],
                |row| row.get(0),
            )
            .unwrap();
        assert_eq!(columns, 1);
    }
}
