// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

use crate::{
    LocalAgentArtifact, LocalAgentArtifactPage, LocalAgentEventRecord, LocalAgentRunClaim,
    LocalAgentRunPage, LocalAgentRunRecord, LocalAgentToolApprovalResult, LocalAgentToolClaim,
    LocalAgentToolCommitResult, LocalAgentToolInvocationRecord, LocalCapabilityPolicySnapshot,
    LocalConversationAttachmentRecord, LocalConversationDetail, LocalConversationHistoryPage,
    LocalConversationPage, LocalConversationRuntimeSettings, LocalConversationTurnStart,
    LocalConversationTurnUpdate, LocalMemorySyncStatus, LocalMessageTaskGraph,
    LocalModelConfigSnapshot, LocalNotepadImage, LocalNotepadNote, LocalNotepadNoteDetail,
    LocalPluginHookBundleRecord, LocalPluginHookInvocationPage, LocalPluginInstallationPage,
    LocalPluginInstallationRecord, LocalRemoteConnection, LocalRequirementSurvey,
    LocalRequirementSurveyResolution, LocalSkillBundleSnapshot, LocalTaskGraph, LocalTaskGraphPage,
    LOCAL_AGENT_PROTOCOL_VERSION,
};
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct HostResponseEnvelope {
    pub protocol_version: u32,
    pub command_id: String,
    pub ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub result: Option<HostResult>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<HostError>,
}

impl HostResponseEnvelope {
    pub fn success(command_id: String, result: HostResult) -> Self {
        Self {
            protocol_version: LOCAL_AGENT_PROTOCOL_VERSION,
            command_id,
            ok: true,
            result: Some(result),
            error: None,
        }
    }

    pub fn failure(command_id: String, error: HostError) -> Self {
        Self {
            protocol_version: LOCAL_AGENT_PROTOCOL_VERSION,
            command_id,
            ok: false,
            result: None,
            error: Some(error),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum HostResult {
    Health {
        service: String,
        storage_ready: bool,
        recovered_claims: u64,
        max_frame_bytes: usize,
        max_message_bytes: usize,
        #[serde(skip_serializing_if = "Option::is_none")]
        scheduler: Option<LocalAgentHostSchedulerSnapshot>,
    },
    DirectRoomPause {
        paused: bool,
        draining: bool,
    },
    SchedulerPressureUpdated {
        pressure_level: crate::LocalAgentResourcePressureLevel,
        target_concurrent_work_items: usize,
        effective_maximum_concurrent_work_items: usize,
    },
    SchedulerAdmissionUpdated {
        accepting_new_work: bool,
    },
    DeviceTransfer {
        result: crate::DeviceTransferResult,
    },
    DeviceAgentMemory {
        thread_id: String,
        context: Option<serde_json::Value>,
    },
    TaskMessageLocation {
        location: crate::TaskMessageLocation,
    },
    TaskReviews {
        page: crate::TaskReviewPage,
    },
    DirectActivities {
        items: Vec<crate::DirectActivity>,
    },
    DeliveryTarget {
        target: crate::DeliverySnapshot,
    },
    TaskChange {
        receipt: crate::DeliverySnapshot,
    },
    ProjectDeliveries {
        page: crate::ProjectDeliveryPage,
    },
    TaskDeliveryReviewed {
        review: crate::TaskReview,
    },
    MemorySyncStatus {
        status: LocalMemorySyncStatus,
    },
    ModelConfigSnapshot {
        snapshot: LocalModelConfigSnapshot,
    },
    ModelConfigSnapshots {
        snapshots: Vec<LocalModelConfigSnapshot>,
    },
    CapabilityPolicySnapshot {
        snapshot: LocalCapabilityPolicySnapshot,
    },
    RunSkillActivations {
        run_id: String,
        skill_refs: Vec<String>,
    },
    RunCapabilityDisclosures {
        run_id: String,
        disclosures: Vec<crate::LocalRunCapabilityDisclosure>,
    },
    RunSkillBundle {
        run_id: String,
        bundle: Option<LocalSkillBundleSnapshot>,
    },
    Run {
        run: LocalAgentRunRecord,
    },
    Runs {
        page: LocalAgentRunPage,
    },
    Claim {
        claim: Option<LocalAgentRunClaim>,
    },
    ToolClaim {
        claim: Option<LocalAgentToolClaim>,
    },
    ToolClaimRenewed {
        renewed: bool,
    },
    ToolCommit {
        result: Box<LocalAgentToolCommitResult>,
    },
    PendingToolApprovals {
        invocations: Vec<LocalAgentToolInvocationRecord>,
    },
    ToolApproval {
        result: Box<LocalAgentToolApprovalResult>,
    },
    Events {
        events: Vec<LocalAgentEventRecord>,
        next_cursor: i64,
    },
    EventCursor {
        cursor: i64,
    },
    TaskGraph {
        graph: LocalTaskGraph,
    },
    TaskGraphs {
        page: LocalTaskGraphPage,
    },
    MessageTaskGraph {
        graph: LocalMessageTaskGraph,
    },
    MessageTaskGraphSummary {
        summary: crate::LocalMessageTaskGraphSummary,
    },
    TaskRunEvidence {
        evidence: crate::LocalTaskRunEvidence,
    },
    LegacyTerminalLaunches {
        run_id: String,
        launches: Vec<crate::LegacyTerminalLaunch>,
    },
    TaskRuns {
        task_id: String,
        runs: Vec<LocalAgentRunRecord>,
    },
    TaskFollowupReview {
        review: serde_json::Value,
    },
    PluginInstallation {
        installation: LocalPluginInstallationRecord,
    },
    PluginInstallations {
        page: LocalPluginInstallationPage,
    },
    PluginHookBundle {
        bundle: LocalPluginHookBundleRecord,
    },
    PluginHookBundles {
        bundles: Vec<LocalPluginHookBundleRecord>,
    },
    PluginHookInvocations {
        page: LocalPluginHookInvocationPage,
    },
    ActivePluginHookBundlesUpdated {
        active_bundle_ids: Vec<String>,
    },
    AgentTeamHookContext {
        contexts: Vec<String>,
    },
    ConversationSnapshot {
        snapshot: crate::LocalConversationSnapshot,
    },
    Conversation {
        conversation: LocalConversationDetail,
    },
    ConversationAttachment {
        attachment: Option<LocalConversationAttachmentRecord>,
    },
    AttachmentImageInterpretation {
        description: String,
    },
    Conversations {
        page: LocalConversationPage,
    },
    ConversationHistory {
        page: Box<LocalConversationHistoryPage>,
    },
    ConversationRuntimeSettings {
        settings: LocalConversationRuntimeSettings,
    },
    ConversationTurnStarted {
        result: Box<LocalConversationTurnStart>,
    },
    ConversationTurnUpdated {
        result: Box<LocalConversationTurnUpdate>,
    },
    NotepadInitialized {
        note_count: u64,
    },
    NotepadFolders {
        folders: Vec<String>,
    },
    NotepadFolderMutation {
        folder: String,
        affected_notes: u64,
    },
    NotepadNotes {
        notes: Vec<LocalNotepadNote>,
    },
    NotepadNote {
        detail: LocalNotepadNoteDetail,
    },
    NotepadNoteDeleted {
        note_id: String,
    },
    NotepadImage {
        image: LocalNotepadImage,
    },
    RemoteConnections {
        connections: Vec<LocalRemoteConnection>,
    },
    RemoteConnection {
        connection: Option<LocalRemoteConnection>,
    },
    RemoteConnectionDeleted {
        connection_id: String,
    },
    Artifact {
        artifact: LocalAgentArtifact,
    },
    Artifacts {
        page: LocalAgentArtifactPage,
    },
    ArtifactData {
        artifact_id: String,
        data_base64: String,
    },
    ArtifactFile {
        file: crate::LocalAgentArtifactFile,
    },
    ArtifactDeleted {
        artifact_id: String,
    },
    RequirementSurvey {
        survey: LocalRequirementSurvey,
    },
    RequirementItems {
        page: crate::RequirementItemPage,
    },
    RequirementRevisionRequested {
        receipt: serde_json::Value,
    },
    RequirementSurveys {
        surveys: Vec<LocalRequirementSurvey>,
    },
    RequirementSurveyRemoved {
        survey_id: String,
    },
    RequirementSurveyResolved {
        resolution: Box<LocalRequirementSurveyResolution>,
    },
    RequirementPlan {
        plan: Option<crate::LocalRequirementPlan>,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct LocalAgentHostSchedulerSnapshot {
    pub maximum_concurrent_work_items: usize,
    pub target_concurrent_work_items: usize,
    pub effective_maximum_concurrent_work_items: usize,
    pub pressure_level: crate::LocalAgentResourcePressureLevel,
    pub active_work_items: usize,
    pub idle_workers: usize,
    pub queued_ready_work_items: u64,
    #[serde(default = "scheduler_accepting_new_work_default")]
    pub accepting_new_work: bool,
    #[serde(default)]
    pub active_memory_sync_items: usize,
    #[serde(default)]
    pub memory_worker_errors: u64,
    #[serde(default)]
    pub admission_in_flight_work_items: usize,
}

fn scheduler_accepting_new_work_default() -> bool {
    true
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct HostError {
    pub code: String,
    pub message: String,
    pub retryable: bool,
}

impl HostError {
    pub fn new(code: impl Into<String>, message: impl Into<String>, retryable: bool) -> Self {
        Self {
            code: code.into(),
            message: message.into(),
            retryable,
        }
    }
}
