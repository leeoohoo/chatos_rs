// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

pub(super) const RUN_SELECT: &str =
    "SELECT run_id, owner_user_id, owner_entity_type, owner_entity_id, profile_key, \
     model_config_ref, model_config_revision, capability_policy_revision, input_json, status, \
     iteration, model_attempt, max_iterations, version, claim_token, claim_until_unix_ms, \
     next_attempt_at_unix_ms, pending_tool_batch_json, terminal_outcome_json, \
     checkpoint_json, continuation_input_json, created_at_unix_ms, updated_at_unix_ms \
     FROM local_agent_runs WHERE run_id = $1";

/// Compose only trusted filter fragments. Data is always bound by SQLx.
/// The page templates use one marker per bind, in clause order.
pub(super) fn number_parameters(template: &str) -> String {
    let mut parts = template.split('?');
    let mut sql = parts.next().unwrap_or_default().to_owned();
    for (index, suffix) in parts.enumerate() {
        sql.push('$');
        sql.push_str(&(index + 1).to_string());
        sql.push_str(suffix);
    }
    sql
}
