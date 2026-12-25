// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use super::*;
use chatos_local_agent_protocol::{HostResponseEnvelope, HostResult};
use serde_json::json;

fn project(outcome: Option<&Value>) -> LocalTaskRunEvidence {
    let source: Value = serde_json::from_str(include_str!(
        "../../../../../contracts/local-agent/v53/fixtures/task-run-evidence-source.json"
    ))
    .unwrap();
    let completed: Vec<LocalAgentEventRecord> =
        serde_json::from_value(source["completed"].clone()).unwrap();
    let requested: Vec<LocalAgentEventRecord> =
        serde_json::from_value(source["requested"].clone()).unwrap();
    let disclosures: Vec<LocalRunCapabilityDisclosure> =
        serde_json::from_value(source["disclosures"].clone()).unwrap();
    let mut evidence = TaskEvidence::new("run-task-2", &source["input"], &disclosures);
    evidence.observe(&completed[..1]);
    evidence.observe(&completed[1..]);
    let mut foreign = completed[1].clone();
    foreign.run_id = "another".into();
    evidence.observe(&[foreign]);
    evidence.observe(&requested);
    evidence.finish("task-2", outcome, None)
}

#[test]
fn matches_swift_across_pages_preserving_inspections_and_pending_calls() {
    let expected: HostResponseEnvelope = serde_json::from_str(include_str!(
        "../../../../../contracts/local-agent/v53/fixtures/task-run-evidence-success.json"
    ))
    .unwrap();
    let Some(HostResult::TaskRunEvidence { evidence }) = expected.result else {
        panic!("evidence")
    };
    let actual = project(None);
    assert_eq!(actual, evidence);
    assert!(!serde_json::to_string(&actual)
        .unwrap()
        .contains("not-for-ui"));
}

#[test]
fn historical_checks_are_displayed_without_requiring_evidence() {
    let mut outcome = json!({"task_acceptance":{
        "result_status":"failed","reason":"Unable to build",
        "acceptance_checks":[{"criterion_index":0,"status":"failed","evidence":"Missing module"}]
    }});
    let result = project(Some(&outcome));
    assert_eq!(result.acceptance.passed, 0);
    assert_eq!(result.acceptance.applicable, 2);
    assert_eq!(result.acceptance.checks[0].evidence, "Missing module");
    assert_eq!(result.acceptance.checks[2].status, "in_progress");
    outcome["task_acceptance"]["acceptance_checks"][0]["evidence"] = json!(" ");
    assert_eq!(
        project(Some(&outcome)).acceptance.checks[0].status,
        "failed"
    );
}

#[test]
fn outcome_tool_can_update_progress_but_cannot_rewrite_the_timeline() {
    let input = json!({"acceptance_criteria":["Verify", "Final"]});
    let mut evidence = TaskEvidence::new("run", &input, &[]);
    evidence.observe(&[LocalAgentEventRecord {
        cursor: 10, event_id: "id".into(), event_type: "tool_batch_completed".into(),
        run_id:"run".into(), created_at_unix_ms: 1,
        payload: json!({"invocations":[{"tool_name":REPORT,"status":"succeeded","arguments":{
            "operation":"append", "content":"private outcome", "acceptance_checks":[
                {"criterion_index":0.0,"status":"passed"}, {"criterion_index":0.5,"status":"blocked"},
                {"criterion_index":1,"status":"unknown"}
            ]
        }}]})
    }]);
    let result = evidence.finish("task", None, None);
    assert!(result.process_entries.is_empty());
    assert_eq!(result.acceptance.passed, 1);
    assert_eq!(result.acceptance.checks[1].status, "pending");
}
