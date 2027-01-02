// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use crate::HostCommand;

impl HostCommand {
    /// Returns the authenticated account scope carried by every stateful IPC
    /// command. The standalone Host compares it with the account selected at
    /// process launch before dispatching into the application runtime.
    pub fn owner_user_id(&self) -> Option<&str> {
        match self {
            Self::Health | Self::SetSchedulerPressure(_) | Self::SetSchedulerAdmission(_) => None,
            Self::DeviceTransfer(command) => Some(&command.tenant_id),
            Self::DeviceAgentMemory(command) => Some(&command.tenant_id),
            Self::GetMemorySyncStatus(command) => Some(&command.tenant_id),
            Self::PutModelConfigSnapshot(command) => Some(&command.snapshot.owner_user_id),
            Self::GetModelConfigSnapshot(command) => Some(&command.owner_user_id),
            Self::ListLatestModelConfigSnapshots(command) => Some(&command.owner_user_id),
            Self::PutCapabilityPolicySnapshot(command) => Some(&command.snapshot.owner_user_id),
            Self::GetCapabilityPolicySnapshot(command) => Some(&command.owner_user_id),
            Self::GetLatestCapabilityPolicySnapshot(command) => Some(&command.owner_user_id),
            Self::GetRunSkillActivations(command) => Some(&command.owner_user_id),
            Self::GetRunCapabilityDisclosures(command) => Some(&command.owner_user_id),
            Self::GetRunSkillBundle(command) => Some(&command.owner_user_id),
            Self::CreateRun(command) => Some(&command.owner_user_id),
            Self::GetRun(command) => Some(&command.owner_user_id),
            Self::DirectRoomPause(command) => Some(&command.owner_user_id),
            Self::ListRuns(command) => Some(&command.owner_user_id),
            Self::ClaimNextRun(command) => Some(&command.owner_user_id),
            Self::CommitStep(command) => Some(&command.owner_user_id),
            Self::ClaimNextTool(command) => Some(&command.owner_user_id),
            Self::RenewToolClaim(command) => Some(&command.owner_user_id),
            Self::InterpretAttachmentImage(command) => Some(&command.owner_user_id),
            Self::ResolveToolAttachment(command) => Some(&command.owner_user_id),
            Self::CommitTool(command) => Some(&command.owner_user_id),
            Self::ListPendingToolApprovals(command) => Some(&command.owner_user_id),
            Self::DecideToolApproval(command) => Some(&command.owner_user_id),
            Self::ResumeRun(command) => Some(&command.owner_user_id),
            Self::CancelRun(command) => Some(&command.owner_user_id),
            Self::GetEventCursor(command) => Some(&command.owner_user_id),
            Self::ListEvents(command) => Some(&command.owner_user_id),
            Self::WaitEvents(command) => Some(&command.owner_user_id),
            Self::CreateTaskGraph(command) | Self::CreateDirectProjectTaskGraph(command) => {
                Some(&command.owner_user_id)
            }
            Self::ListTaskGraphs(command) => Some(&command.owner_user_id),
            Self::GetTaskGraph(command) => Some(&command.owner_user_id),
            Self::LocateTaskMessage(command) => Some(&command.owner_user_id),
            Self::BatchDirectActivity(command) => Some(&command.owner_user_id),
            Self::GetDeliveryTarget(command) => Some(&command.owner_user_id),
            Self::RequestTaskChange(command) => Some(&command.target.owner_user_id),
            Self::ListProjectDeliveries(command) => Some(&command.owner_user_id),
            Self::ListTaskReviews(command) => Some(&command.owner_user_id),
            Self::ReviewTaskDelivery(command) => Some(&command.owner_user_id),
            Self::GetTaskGraphForTask(command) => Some(&command.owner_user_id),
            Self::GetMessageTaskGraph(command) => Some(&command.owner_user_id),
            Self::GetTaskRuns(command) => Some(&command.owner_user_id),
            Self::GetTaskRunEvidence(command) => Some(&command.owner_user_id),
            Self::GetLegacyTerminalLaunches(command) => Some(&command.owner_user_id),
            Self::CancelTask(command) => Some(&command.owner_user_id),
            Self::ResolveTaskFollowup(command) => Some(&command.owner_user_id),
            Self::GuideTask(command) => Some(&command.owner_user_id),
            Self::RetryTask(command) => Some(&command.owner_user_id),
            Self::RestartTask(command) => Some(&command.owner_user_id),
            Self::StartTaskWithoutTerminal(command) => Some(&command.owner_user_id),
            Self::PutPluginInstallation(command) => Some(&command.installation.owner_user_id),
            Self::GetPluginInstallation(command) => Some(&command.owner_user_id),
            Self::ListPluginInstallations(command) => Some(&command.owner_user_id),
            Self::RemovePluginInstallation(command) => Some(&command.owner_user_id),
            Self::PutPluginHookBundle(command) => Some(&command.bundle.owner_user_id),
            Self::ListPluginHookBundles(command) => Some(&command.owner_user_id),
            Self::ListPluginHookBundleRecords(command) => Some(&command.owner_user_id),
            Self::ListPluginHookInvocations(command) => Some(&command.owner_user_id),
            Self::SetActivePluginHookBundles(command) => Some(&command.owner_user_id),
            Self::ResolveAgentTeamHookContext(command) => Some(&command.owner_user_id),
            Self::CreateConversation(command) => Some(&command.owner_user_id),
            Self::GetConversation(command) => Some(&command.owner_user_id),
            Self::GetConversationSnapshot(command) => Some(&command.owner_user_id),
            Self::GetConversationContext(command) => Some(&command.owner_user_id),
            Self::GetConversationAttachment(command) => Some(&command.owner_user_id),
            Self::GetConversationHistory(command) => Some(&command.owner_user_id),
            Self::ListConversations(command) => Some(&command.owner_user_id),
            Self::GetConversationRuntimeSettings(command) => Some(&command.owner_user_id),
            Self::PutConversationRuntimeSettings(command) => Some(&command.owner_user_id),
            Self::StartConversationTurn(command) => Some(&command.owner_user_id),
            Self::GuideConversationTurn(command) => Some(&command.owner_user_id),
            Self::ResumeConversationTurn(command) => Some(&command.owner_user_id),
            Self::CancelConversationTurn(command) => Some(&command.owner_user_id),
            Self::InitializeNotepad(command) => Some(&command.owner_user_id),
            Self::ListNotepadFolders(command) => Some(&command.owner_user_id),
            Self::CreateNotepadFolder(command) => Some(&command.owner_user_id),
            Self::RenameNotepadFolder(command) => Some(&command.owner_user_id),
            Self::DeleteNotepadFolder(command) => Some(&command.owner_user_id),
            Self::ListNotepadNotes(command) => Some(&command.owner_user_id),
            Self::CreateNotepadNote(command) => Some(&command.owner_user_id),
            Self::GetNotepadNote(command) => Some(&command.owner_user_id),
            Self::UpdateNotepadNote(command) => Some(&command.owner_user_id),
            Self::DeleteNotepadNote(command) => Some(&command.owner_user_id),
            Self::PutNotepadImage(command) => Some(&command.owner_user_id),
            Self::ListRemoteConnections(command) => Some(&command.owner_user_id),
            Self::GetRemoteConnection(command) => Some(&command.owner_user_id),
            Self::CreateRemoteConnection(command) => Some(&command.owner_user_id),
            Self::UpdateRemoteConnection(command) => Some(&command.owner_user_id),
            Self::DeleteRemoteConnection(command) => Some(&command.owner_user_id),
            Self::CreateArtifact(command) => Some(&command.owner_user_id),
            Self::ListArtifacts(command) => Some(&command.owner_user_id),
            Self::GetArtifactData(command) => Some(&command.owner_user_id),
            Self::GetArtifactFile(command) => Some(&command.owner_user_id),
            Self::DeleteArtifact(command) => Some(&command.owner_user_id),
            Self::CreateRequirementSurvey(command) => Some(&command.owner_user_id),
            Self::ListRequirementItems(command) => Some(&command.owner_user_id),
            Self::ReviseRequirementPlan(command) => Some(&command.owner_user_id),
            Self::ListRequirementSurveys(command) => Some(&command.owner_user_id),
            Self::GetRequirementSurvey(command) => Some(&command.owner_user_id),
            Self::RemoveRequirementSurvey(command) => Some(&command.owner_user_id),
            Self::ResolveRequirementSurvey(command) => Some(&command.owner_user_id),
            Self::GetRequirementPlan(command) => Some(&command.owner_user_id),
            Self::SaveRequirementPlan(command) => Some(&command.owner_user_id),
            Self::ConfirmRequirementPlan(command) => Some(&command.owner_user_id),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{CommitStepCommand, CreateRunCommand, LocalAgentStepOutcome};
    use serde_json::Value;

    #[test]
    fn every_stateful_command_exposes_its_account_scope() {
        assert_eq!(HostCommand::Health.owner_user_id(), None);
        assert_eq!(
            HostCommand::SetSchedulerPressure(crate::SetSchedulerPressureCommand {
                pressure_level: crate::LocalAgentResourcePressureLevel::Critical,
                target_concurrent_work_items: 1,
            })
            .owner_user_id(),
            None
        );
        assert_eq!(
            HostCommand::SetSchedulerAdmission(crate::SetSchedulerAdmissionCommand {
                accepting_new_work: false,
            })
            .owner_user_id(),
            None
        );
        let create = HostCommand::CreateRun(CreateRunCommand {
            run_id: "run-1".to_string(),
            owner_user_id: "user-1".to_string(),
            owner_entity_type: "test".to_string(),
            owner_entity_id: "entity-1".to_string(),
            profile_key: "main_chat".to_string(),
            model_config_ref: "default".to_string(),
            model_config_revision: "revision-1".to_string(),
            capability_policy_revision: "policy-1".to_string(),
            input: Value::Null,
            max_iterations: 4,
        });
        assert_eq!(create.owner_user_id(), Some("user-1"));
        let commit = HostCommand::CommitStep(CommitStepCommand {
            owner_user_id: "user-2".to_string(),
            run_id: "run-2".to_string(),
            claim_token: "claim-2".to_string(),
            expected_version: 2,
            outcome: LocalAgentStepOutcome::Succeed {
                output: Value::Null,
            },
        });
        assert_eq!(commit.owner_user_id(), Some("user-2"));
    }
}
