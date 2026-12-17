// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;

pub(super) async fn open_read_only(path: &Path) -> SqliteConnection {
    SqliteConnection::connect_with(
        &SqliteConnectOptions::new()
            .filename(path)
            .read_only(true)
            .foreign_keys(true),
    )
    .await
    .unwrap()
}

pub(super) async fn assert_source(path: &Path, expected_version: i64) {
    let mut connection = open_read_only(path).await;
    let integrity: String = sqlx::query_scalar("PRAGMA integrity_check")
        .fetch_one(&mut connection)
        .await
        .unwrap();
    assert_eq!(integrity, "ok");
    let foreign_keys = sqlx::query("PRAGMA foreign_key_check")
        .fetch_all(&mut connection)
        .await
        .unwrap();
    assert!(foreign_keys.is_empty());
    let version: i64 = sqlx::query_scalar("SELECT MAX(version) FROM client_schema_migrations")
        .fetch_one(&mut connection)
        .await
        .unwrap();
    assert_eq!(version, expected_version);
    let versions: Vec<i64> =
        sqlx::query_scalar("SELECT version FROM client_schema_migrations ORDER BY version")
            .fetch_all(&mut connection)
            .await
            .unwrap();
    assert_eq!(
        versions,
        (1..=expected_version).collect::<Vec<_>>(),
        "no premature/skipped version markers"
    );
    for (table, expected) in [
        ("local_agent_runs", 1),
        ("local_agent_events", 1),
        ("local_agent_command_receipts", 3),
    ] {
        let count: i64 =
            sqlx::query_scalar(sqlx::AssertSqlSafe(format!("SELECT COUNT(*) FROM {table}")))
                .fetch_one(&mut connection)
                .await
                .unwrap();
        assert_eq!(count, expected, "{table}");
    }
    for (table, expected, introduced) in [
        ("local_agent_command_tombstones", 3, 35),
        ("local_agent_receipt_sizes", 3, 36),
        ("local_agent_receipt_cache_usage", 1, 36),
        ("local_agent_receipt_results", 2, 37),
    ] {
        let exists: bool = sqlx::query_scalar(
            "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name=?)",
        )
        .bind(table)
        .fetch_one(&mut connection)
        .await
        .unwrap();
        assert_eq!(
            exists,
            expected_version >= introduced,
            "partial schema: {table}"
        );
        if exists {
            let count: i64 =
                sqlx::query_scalar(sqlx::AssertSqlSafe(format!("SELECT COUNT(*) FROM {table}")))
                    .fetch_one(&mut connection)
                    .await
                    .unwrap();
            assert_eq!(count, expected, "partial rows: {table}");
        }
    }
    if expected_version >= 35 {
        let mismatches: i64 = sqlx::query_scalar(
            "SELECT COUNT(*) FROM local_agent_command_receipts r \
             LEFT JOIN local_agent_command_tombstones t ON t.command_id = r.command_id \
             WHERE t.command_id IS NULL OR t.request_fingerprint != r.request_fingerprint \
               OR t.completed_at_unix_ms != r.created_at_unix_ms",
        )
        .fetch_one(&mut connection)
        .await
        .unwrap();
        assert_eq!(
            mismatches, 0,
            "all committed identities must match receipts"
        );
    }
    if expected_version >= 36 {
        let (bytes, count, budget): (i64, i64, i64) = sqlx::query_as(
            "SELECT response_bytes, response_count, budget_bytes \
             FROM local_agent_receipt_cache_usage WHERE singleton = 1",
        )
        .fetch_one(&mut connection)
        .await
        .unwrap();
        assert_eq!(bytes as usize, expected_response_bytes());
        assert_eq!(count, 3);
        assert_eq!(budget, 128 * 1024 * 1024);
        let sum: i64 =
            sqlx::query_scalar("SELECT SUM(response_bytes) FROM local_agent_receipt_sizes")
                .fetch_one(&mut connection)
                .await
                .unwrap();
        assert_eq!(sum, bytes, "committed accounting must match size metadata");
    }
    for (id, letter) in [("a-large", 'x'), ("z-large", 'y')] {
        let fingerprint: String = sqlx::query_scalar(
            "SELECT request_fingerprint FROM local_agent_command_receipts WHERE command_id=?",
        )
        .bind(id)
        .fetch_one(&mut connection)
        .await
        .unwrap();
        let expected = legacy_fingerprint(id);
        assert_eq!(
            fingerprint,
            if expected_version >= 35 {
                super::super::receipt_fingerprint::compact_legacy(&expected)
            } else {
                expected
            }
        );
        let json: String = if expected_version >= 37 {
            sqlx::query_scalar("SELECT b.response_json FROM local_agent_command_receipts r JOIN local_agent_receipt_results b ON b.result_digest=r.result_digest WHERE r.command_id=?")
                .bind(id).fetch_one(&mut connection).await.unwrap()
        } else {
            sqlx::query_scalar(
                "SELECT response_json FROM local_agent_command_receipts WHERE command_id=?",
            )
            .bind(id)
            .fetch_one(&mut connection)
            .await
            .unwrap()
        };
        assert_eq!(json, legacy_response(letter));
    }
    connection.close().await.unwrap();
}
