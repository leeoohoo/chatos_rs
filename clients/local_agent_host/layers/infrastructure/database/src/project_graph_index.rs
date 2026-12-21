// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

// Only materialize the sort key. Status counts and task details come from
// the selected graphs in the same read transaction. One graph may contain
// tasks belonging to different projects.
pub(super) const SCHEMA_V64: &[&str] = &[
    "CREATE TABLE IF NOT EXISTS local_project_graph_activity (
        graph_id TEXT NOT NULL REFERENCES local_task_graphs(graph_id) ON DELETE CASCADE,
        project_id TEXT NOT NULL, owner_user_id TEXT NOT NULL, updated_at_unix_ms INTEGER NOT NULL,
        PRIMARY KEY(graph_id, project_id)
    ) WITHOUT ROWID",
    "CREATE INDEX IF NOT EXISTS local_project_graph_page ON local_project_graph_activity(
        owner_user_id, project_id, updated_at_unix_ms DESC, graph_id DESC
    )",
    "CREATE VIEW IF NOT EXISTS local_project_graph_rollup(graph_id, project_id, owner_user_id, updated_at_unix_ms) AS
     SELECT t.graph_id, json_extract(t.input_json,'$.project_id'), g.owner_user_id, MAX(t.updated_at_unix_ms)
     FROM local_tasks t JOIN local_task_graphs g ON t.graph_id=g.graph_id
     WHERE CASE WHEN json_valid(t.input_json) THEN json_type(t.input_json,'$.project_id')='text' END
     GROUP BY t.graph_id,json_extract(t.input_json,'$.project_id')",
    "DELETE FROM local_project_graph_activity",
    "INSERT INTO local_project_graph_activity SELECT * FROM local_project_graph_rollup",
    "CREATE TRIGGER IF NOT EXISTS project_graph_owner AFTER UPDATE OF owner_user_id ON local_task_graphs
     WHEN OLD.owner_user_id<>NEW.owner_user_id BEGIN
       UPDATE local_project_graph_activity SET owner_user_id=NEW.owner_user_id WHERE graph_id=NEW.graph_id;
     END",
    "CREATE TRIGGER IF NOT EXISTS project_graph_added AFTER INSERT ON local_tasks
     WHEN CASE WHEN json_valid(NEW.input_json) THEN json_type(NEW.input_json,'$.project_id')='text' END
     BEGIN
       INSERT INTO local_project_graph_activity
       SELECT NEW.graph_id, json_extract(NEW.input_json,'$.project_id'), owner_user_id, NEW.updated_at_unix_ms
       FROM local_task_graphs WHERE graph_id=NEW.graph_id
       ON CONFLICT(graph_id,project_id) DO UPDATE SET updated_at_unix_ms=excluded.updated_at_unix_ms
       WHERE excluded.updated_at_unix_ms > updated_at_unix_ms;
     END",
    // Recompute only the affected graph when the clock moves backwards,
    // a task moves project, or a task disappears.
    "CREATE TRIGGER IF NOT EXISTS project_graph_removed AFTER DELETE ON local_tasks
     WHEN CASE WHEN json_valid(OLD.input_json) THEN json_type(OLD.input_json,'$.project_id')='text' END
     BEGIN
       DELETE FROM local_project_graph_activity
       WHERE graph_id=OLD.graph_id AND project_id=json_extract(OLD.input_json,'$.project_id');
       INSERT INTO local_project_graph_activity
       SELECT * FROM local_project_graph_rollup
       WHERE graph_id=OLD.graph_id AND project_id=json_extract(OLD.input_json,'$.project_id');
     END",
    "CREATE TRIGGER IF NOT EXISTS project_graph_changed
     AFTER UPDATE OF graph_id,input_json,updated_at_unix_ms ON local_tasks
     WHEN OLD.graph_id<>NEW.graph_id OR OLD.input_json<>NEW.input_json
          OR OLD.updated_at_unix_ms<>NEW.updated_at_unix_ms
     BEGIN
       DELETE FROM local_project_graph_activity
       WHERE graph_id=OLD.graph_id AND (OLD.graph_id<>NEW.graph_id OR OLD.input_json<>NEW.input_json
           OR NEW.updated_at_unix_ms<OLD.updated_at_unix_ms);
       INSERT INTO local_project_graph_activity
       SELECT * FROM local_project_graph_rollup
       WHERE graph_id=OLD.graph_id
         AND (OLD.graph_id<>NEW.graph_id OR OLD.input_json<>NEW.input_json
              OR NEW.updated_at_unix_ms<OLD.updated_at_unix_ms);
       INSERT INTO local_project_graph_activity
       SELECT NEW.graph_id, json_extract(NEW.input_json,'$.project_id'), owner_user_id, NEW.updated_at_unix_ms
       FROM local_task_graphs WHERE graph_id=NEW.graph_id
         AND CASE WHEN json_valid(NEW.input_json) THEN json_type(NEW.input_json,'$.project_id')='text' END
       ON CONFLICT(graph_id,project_id) DO UPDATE SET updated_at_unix_ms=excluded.updated_at_unix_ms
       WHERE excluded.updated_at_unix_ms > updated_at_unix_ms;
     END",
];

#[cfg(test)]
mod tests {
    use crate::{task_query_store::list_graphs, SqliteClientStorage};
    use chatos_local_agent_protocol::{LocalTaskGraphListScope, LocalTaskGraphPage};

    async fn seed(db: &SqliteClientStorage) {
        sqlx::raw_sql(
            r#"
            INSERT INTO local_task_graphs VALUES
              ('a','user','conversation_turn','t1',1),
              ('b','user','conversation_turn','t2',1),
              ('c','other','conversation_turn','t3',1);
            WITH data(id,graph,input,ts,state) AS (VALUES
              ('1','a','{"project_id":"p"}',8,'succeeded'),
              ('2','a','{"project_id":"p"}',5,'ready'),
              ('3','a','{"project_id":"q"}',100,'ready'),
              ('4','b','{"project_id":"p"}',8,'ready'),
              ('5','c','{"project_id":"p"}',90,'ready'),
              ('6','a','{',120,'ready'),
              ('7','b','{}',130,'ready'))
            INSERT INTO local_tasks(task_id,graph_id,title,profile_key,model_config_ref,
                model_config_revision,capability_policy_revision,input_json,max_iterations,
                status,version,created_at_unix_ms,updated_at_unix_ms)
            SELECT id,graph,'task','task_execution','m','v','policy',input,5,state,1,1,ts FROM data;
        "#,
        )
        .execute(&db.pool)
        .await
        .unwrap();
    }

    async fn page(
        db: &SqliteClientStorage,
        project: &str,
        cursor: Option<(i64, &str)>,
    ) -> LocalTaskGraphPage {
        let (ts, id) = cursor.unzip();
        list_graphs(
            db,
            "user",
            LocalTaskGraphListScope::All,
            Some(project),
            None,
            None,
            ts,
            id,
            1,
        )
        .await
        .unwrap()
    }

    #[tokio::test]
    async fn upgrade_and_live_inserts_page_by_project_owner_and_tied_timestamp() {
        let db = SqliteClientStorage::connect_memory().await.unwrap();
        seed(&db).await;
        for upgrade in [false, true] {
            if upgrade {
                sqlx::raw_sql(
                    "DELETE FROM client_schema_migrations WHERE version=64;
                    DROP TRIGGER project_graph_added; DROP TRIGGER project_graph_removed;
                    DROP TRIGGER project_graph_changed; DROP TRIGGER project_graph_owner;
                    DROP VIEW local_project_graph_rollup; DROP TABLE local_project_graph_activity;",
                )
                .execute(&db.pool)
                .await
                .unwrap();
                db.migrate().await.unwrap();
            }
            let first = page(&db, "p", None).await;
            assert_eq!(first.graphs[0].graph_id, "b");
            assert_eq!(first.next_before_updated_at_unix_ms, Some(8));
            assert_eq!(first.next_before_graph_id.as_deref(), Some("b"));
            let next = page(&db, "p", Some((8, "b"))).await;
            let graph = &next.graphs[0];
            assert_eq!(graph.graph_id, "a");
            assert_eq!(
                (
                    graph.task_count,
                    graph.succeeded_task_count,
                    graph.updated_at_unix_ms
                ),
                (2, 1, 8)
            );
            assert_eq!(next.delivery_tasks.unwrap().len(), 2);
            assert!(next.next_before_graph_id.is_none());
            assert_eq!(page(&db, "q", None).await.graphs[0].updated_at_unix_ms, 100);
        }
    }

    #[tokio::test]
    async fn project_activity_tracks_rollbacks_moves_and_removals() {
        let db = SqliteClientStorage::connect_memory().await.unwrap();
        seed(&db).await;
        let mut tx = db.pool.begin().await.unwrap();
        sqlx::query("UPDATE local_tasks SET updated_at_unix_ms=12 WHERE task_id='1'")
            .execute(&mut *tx)
            .await
            .unwrap();
        tx.rollback().await.unwrap();
        assert_eq!(page(&db, "p", None).await.graphs[0].graph_id, "b");
        sqlx::query("UPDATE local_tasks SET updated_at_unix_ms=12 WHERE task_id='1'")
            .execute(&db.pool)
            .await
            .unwrap();
        assert_eq!(page(&db, "p", None).await.graphs[0].graph_id, "a");
        sqlx::query("UPDATE local_tasks SET updated_at_unix_ms=2 WHERE task_id='1'")
            .execute(&db.pool)
            .await
            .unwrap();
        assert_eq!(page(&db, "p", None).await.graphs[0].graph_id, "b");
        assert_eq!(
            page(&db, "p", Some((8, "b"))).await.graphs[0].updated_at_unix_ms,
            5
        );
        sqlx::query(
            "UPDATE local_tasks SET input_json=json_object('project_id','p') WHERE task_id='3'",
        )
        .execute(&db.pool)
        .await
        .unwrap();
        assert!(page(&db, "q", None).await.graphs.is_empty());
        assert_eq!(page(&db, "p", None).await.graphs[0].updated_at_unix_ms, 100);
        sqlx::query("DELETE FROM local_tasks WHERE task_id='3'")
            .execute(&db.pool)
            .await
            .unwrap();
        assert_eq!(page(&db, "p", None).await.graphs[0].graph_id, "b");
        sqlx::query("UPDATE local_task_graphs SET owner_user_id='other' WHERE graph_id='b'")
            .execute(&db.pool)
            .await
            .unwrap();
        assert_eq!(page(&db, "p", None).await.graphs[0].graph_id, "a");
        sqlx::query("DELETE FROM local_task_graphs WHERE graph_id='a'")
            .execute(&db.pool)
            .await
            .unwrap();
        assert!(page(&db, "p", None).await.graphs.is_empty());
    }
}
