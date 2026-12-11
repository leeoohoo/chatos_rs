// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use tokio::try_join;

use crate::db::Db;
use crate::models::{
    MemoryEngineBacklogStats, MemoryEngineReconcileBacklogStats, MemoryEngineRollupBacklogStats,
    MemoryEngineSummaryBacklogStats,
};

const DEFAULT_STALE_JOB_TIMEOUT_SECS: i64 = 300;
const THREAD_REPAIR_STALE_JOB_TIMEOUT_SECS: i64 = 1800;

pub(crate) async fn outstanding_memory_dispatches<'e>(
    executor: impl sqlx::PgExecutor<'e>,
) -> Result<i64, sqlx::Error> {
    // A pending record or rollup input can be waiting for more context. Only
    // count dispatches that have been scheduled and can still be processed.
    sqlx::query_scalar(
        "SELECT (SELECT count(*) FROM engine_thread_summary_partitions \
           WHERE pending_record_count>0 AND summary_dispatch_version>summary_dispatch_consumed_version \
             AND summary_dispatch_dead_letter_version IS DISTINCT FROM summary_dispatch_version) \
         + (SELECT count(*) FROM engine_summaries \
           WHERE recall_eligible AND rollup_dispatch_version>rollup_dispatch_consumed_version \
             AND rollup_dispatch_dead_letter_version IS DISTINCT FROM rollup_dispatch_version)",
    )
    .fetch_one(executor)
    .await
}

pub async fn system_backlog_stats(db: &Db) -> Result<MemoryEngineBacklogStats, String> {
    let (summary, rollup, reconcile) = try_join!(
        summary_backlog_stats(db),
        rollup_backlog_stats(db),
        reconcile_backlog_stats(db),
    )?;
    Ok(MemoryEngineBacklogStats {
        summary,
        rollup,
        reconcile,
    })
}

async fn summary_backlog_stats(db: &Db) -> Result<MemoryEngineSummaryBacklogStats, String> {
    let (pending_threads, pending_records, pending_tokens) = sqlx::query_as::<_, (i64, i64, i64)>(
        "SELECT COUNT(*),COALESCE(SUM(pending_record_count),0)::BIGINT, \
             COALESCE(SUM(pending_summary_tokens),0)::BIGINT \
             FROM engine_thread_summary_partitions WHERE pending_record_count>0",
    )
    .fetch_one(db)
    .await
    .map_err(|error| error.to_string())?;
    Ok(MemoryEngineSummaryBacklogStats {
        pending_threads,
        pending_records,
        pending_tokens,
    })
}

async fn rollup_backlog_stats(db: &Db) -> Result<MemoryEngineRollupBacklogStats, String> {
    let (pending_summaries, pending_threads) = sqlx::query_as::<_, (i64, i64)>(
        "SELECT COUNT(*),COUNT(DISTINCT (tenant_id,source_id,thread_id)) \
         FROM engine_summaries WHERE summary_type='thread_incremental' \
         AND status='done' AND rollup_status='pending'",
    )
    .fetch_one(db)
    .await
    .map_err(|error| error.to_string())?;
    Ok(MemoryEngineRollupBacklogStats {
        pending_summaries,
        pending_threads,
    })
}

async fn reconcile_backlog_stats(db: &Db) -> Result<MemoryEngineReconcileBacklogStats, String> {
    let now = chrono::Utc::now();
    let default_stale_before = now - chrono::Duration::seconds(DEFAULT_STALE_JOB_TIMEOUT_SECS);
    let repair_stale_before = now - chrono::Duration::seconds(THREAD_REPAIR_STALE_JOB_TIMEOUT_SECS);
    let (candidate_threads, running_jobs, stale_running_jobs) = try_join!(
        sqlx::query_scalar::<_, i64>(
            "SELECT COUNT(*) FROM engine_thread_summary_partitions \
             WHERE summary_status='pending' AND pending_record_count>0"
        )
        .fetch_one(db),
        sqlx::query_scalar::<_, i64>("SELECT COUNT(*) FROM engine_job_runs WHERE status='running'")
            .fetch_one(db),
        sqlx::query_scalar::<_, i64>(
            "SELECT COUNT(*) FROM engine_job_runs WHERE status='running' AND \
             ((job_type='thread_repair' AND started_at<$1) OR \
              (job_type<>'thread_repair' AND started_at<$2))"
        )
        .bind(repair_stale_before)
        .bind(default_stale_before)
        .fetch_one(db),
    )
    .map_err(|error| error.to_string())?;
    Ok(MemoryEngineReconcileBacklogStats {
        candidate_threads,
        running_jobs,
        stale_running_jobs,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn pressure_counts_live_dispatches_and_ignores_idle_inputs() {
        let Some(db) = crate::repositories::postgres_contract_tests::pool().await else {
            return;
        };
        let mut tx = db.begin().await.unwrap();
        sqlx::raw_sql("CREATE TEMP TABLE engine_thread_summary_partitions (pending_record_count bigint, \
              summary_dispatch_version bigint, summary_dispatch_consumed_version bigint, \
              summary_dispatch_dead_letter_version bigint) ON COMMIT DROP; \
            CREATE TEMP TABLE engine_summaries (recall_eligible boolean, rollup_dispatch_version bigint, \
              rollup_dispatch_consumed_version bigint, rollup_dispatch_dead_letter_version bigint) ON COMMIT DROP; \
            INSERT INTO engine_thread_summary_partitions VALUES \
                (20,2,2,NULL),(20,4,3,4),(0,2,1,NULL),(20,2,1,NULL); \
            INSERT INTO engine_summaries VALUES \
                (true,2,2,NULL),(true,2,1,2),(false,2,1,NULL),(true,3,2,2);")
            .execute(&mut *tx)
            .await
            .unwrap();
        assert_eq!(outstanding_memory_dispatches(&mut *tx).await.unwrap(), 2);
        tx.rollback().await.unwrap();
    }
}
