// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

pub(crate) mod common;
mod dispatch;
mod queries;
mod status;
mod subject_dispatch;
#[cfg(test)]
mod test_support;
mod writes;

use chrono::{DateTime, Utc};

#[derive(Debug, Clone, Default)]
pub struct ListSummariesQuery<'a> {
    pub thread_id: &'a str,
    pub tenant_id: Option<&'a str>,
    pub source_id: Option<&'a str>,
    pub project_id: Option<&'a str>,
    pub project_id_missing: bool,
    pub summary_type: Option<&'a str>,
    pub status: Option<&'a str>,
    pub level: Option<i64>,
    pub after_level: Option<i64>,
    pub after_created_at: Option<&'a str>,
    pub after_id: Option<&'a str>,
    pub limit: i64,
    pub offset: i64,
}

#[derive(Debug)]
pub struct SummaryListCursor<'a> {
    pub level: i64,
    pub created_at: DateTime<Utc>,
    pub id: &'a str,
}

impl<'a> ListSummariesQuery<'a> {
    pub fn cursor(&self) -> Result<Option<SummaryListCursor<'a>>, String> {
        match (self.after_level, self.after_created_at, self.after_id) {
            (None, None, None) => Ok(None),
            (Some(level), Some(created_at), Some(id)) => {
                if level < 0 {
                    return Err("after_level must be non-negative".to_string());
                }
                let created_at = DateTime::parse_from_rfc3339(created_at.trim())
                    .map(|value| value.with_timezone(&Utc))
                    .map_err(|_| "after_created_at must use RFC3339".to_string())?;
                let id = id.trim();
                if id.is_empty() {
                    return Err("after_id must be non-empty".to_string());
                }
                Ok(Some(SummaryListCursor {
                    level,
                    created_at,
                    id,
                }))
            }
            _ => Err(
                "after_level, after_created_at and after_id must be provided together".to_string(),
            ),
        }
    }
}

pub use dispatch::{
    claim_pending_rollup_dispatches, defer_rollup_dispatch, get_pending_rollup_dispatch,
    get_rollup_dispatch_state, mark_rollup_dispatch_consumed, mark_rollup_dispatch_failed,
    rearm_rollup_dispatch_if_eligible, recover_stale_rollup_dispatches,
    replay_dead_lettered_rollup_dispatch, replay_dead_lettered_rollup_dispatch_in_tx,
    RollupDispatchOutbox,
};
pub use subject_dispatch::{
    claim_pending_subject_memory_source_dispatches, defer_subject_memory_source_dispatch,
    get_pending_subject_memory_source_dispatch, get_subject_memory_source_dispatch_state,
    mark_subject_memory_source_dispatch_consumed, mark_subject_memory_source_dispatch_failed,
    recover_stale_subject_memory_source_dispatches,
    replay_dead_lettered_subject_memory_source_dispatch, SubjectMemorySourceDispatchOutbox,
};

#[cfg(test)]
pub use queries::list_latest_thread_summary_frontier;
#[allow(unused_imports)]
pub use queries::{
    get_summary_by_id, list_pending_summaries_by_level_and_partition, list_pending_summary_levels,
    list_pending_summary_partition_keys_by_level, list_summaries_by_ids,
    list_summaries_by_ids_in_source, list_summaries_by_thread_label,
    list_summaries_by_thread_label_for_subject_memory_scope, list_thread_summaries,
    list_threads_with_pending_rollups,
};
#[allow(unused_imports)]
pub use status::mark_summaries_subject_memory_summarized;
#[cfg(test)]
pub use status::{mark_summaries_rolled_up, mark_summaries_subject_memory_summarized_for_scope};
#[cfg(test)]
pub(crate) use test_support::{insert_test_summary, insert_test_thread_summary};
#[allow(unused_imports)]
pub use writes::{delete_thread_summary, delete_thread_summary_in_tx};

#[allow(unused_imports)]
pub(crate) use queries::context_frontier;
#[cfg(test)]
pub use queries::list_latest_thread_summaries_at_level_for_project;

#[cfg(test)]
mod tests {
    use super::ListSummariesQuery;

    #[test]
    fn summary_cursor_requires_a_complete_valid_tuple() {
        let partial = ListSummariesQuery {
            after_level: Some(1),
            ..ListSummariesQuery::default()
        };
        assert_eq!(
            partial.cursor().unwrap_err(),
            "after_level, after_created_at and after_id must be provided together"
        );

        let malformed = ListSummariesQuery {
            after_level: Some(1),
            after_created_at: Some("not-a-time"),
            after_id: Some("summary-1"),
            ..ListSummariesQuery::default()
        };
        assert_eq!(
            malformed.cursor().unwrap_err(),
            "after_created_at must use RFC3339"
        );
    }
}
