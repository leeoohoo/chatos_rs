// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use chatos_local_agent_protocol::{
    HostCommand, HostRequestEnvelope, HostResponseEnvelope, HostResult,
};

#[test]
fn windows_sidecar_uses_the_shared_delivery_contract() {
    let request: HostRequestEnvelope = serde_json::from_str(include_str!(
        "../../../contracts/local-agent/v54/fixtures/request-task-change.json"
    ))
    .unwrap();
    request.validate().unwrap();
    let HostCommand::RequestTaskChange(command) = request.command else {
        panic!()
    };
    let response: HostResponseEnvelope = serde_json::from_str(include_str!(
        "../../../contracts/local-agent/v54/fixtures/task-change-success.json"
    ))
    .unwrap();
    assert_eq!(request.command_id, response.command_id);
    let Some(HostResult::TaskChange { receipt }) = response.result else {
        panic!()
    };
    assert_eq!(command.target.task_id, receipt.task_id);
    assert_eq!(command.target.operation_id, receipt.operation_id);
    let conflict: HostResponseEnvelope = serde_json::from_str(include_str!(
        "../../../contracts/local-agent/v54/fixtures/task-change-conflict.json"
    ))
    .unwrap();
    assert!(!conflict.ok);
    assert!(!conflict.error.unwrap().retryable);
}
