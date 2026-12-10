import type {
  AgentProfileEditorCatalog,
  AgentProfileEditorData,
  AgentProfileMutationInput,
  AgentProfileSummary,
  AgentAvatarDraft,
  AgentAvatarHistoryAsset,
  AgentConversationActivitySnapshot,
  AgentProfileActivitySnapshot,
  AgentTeamSummary,
  AgentTeamDetail,
  AgentTeamConversationSnapshot,
  AgentTeamMemberActivitySnapshot,
  QueuedAgentTeamMessage,
  DispatchedAgentTeamDelivery,
  AgentTeamRunHistorySnapshot,
  AgentTeamTodo,
  AgentTeamTodoProgress,
  AgentTeamAsset,
  AgentTeamAssetReview,
  AgentTeamAssetRevision,
  AgentProjectDashboardSnapshot,
  SaveAgentTeamAssetInput,
  SaveAgentTeamTodoInput,
  CreateAgentTeamInput,
  UpdateAgentTeamMemberInput,
  PreparedAgentConversation,
  AgentStaffingProposal,
  AgentStaffingResolution,
} from "../domain/agentManagement";
import type {
  RequirementSurvey,
  RequirementSurveyAnswers,
} from "../../requirement-surveys/domain/requirementSurvey";
import type { ConversationSendAck } from "../../conversation-composer/domain/conversationComposer";
import type {
  AgentSkillDefinition,
  AgentSkillKind,
  AgentSkillMutationInput,
} from "../domain/agentSkillManagement";
import type { AgentArtifactPage, AgentArtifactPreview } from "../domain/agentArtifact";

import type { AgentMemoryReviewInput, AgentMemoryReviewObservation } from "../domain/agentMemoryReview";

export interface AgentManagementPort {
  reviewMemory?(input: AgentMemoryReviewInput): Promise<AgentMemoryReviewObservation[] | null>;
  listProfiles(ownerUserId: string): Promise<AgentProfileSummary[]>;
  loadEditorCatalog(ownerUserId: string): Promise<AgentProfileEditorCatalog>;
  loadProfileEditor(ownerUserId: string, agentId: string): Promise<AgentProfileEditorData>;
  saveProfile(ownerUserId: string, input: AgentProfileMutationInput): Promise<AgentProfileSummary>;
  pickAvatar(ownerUserId: string, presentationId: string): Promise<AgentAvatarDraft | null>;
  loadAvatarHistory(ownerUserId: string): Promise<AgentAvatarHistoryAsset[]>;
  discardAvatarReferences(ownerUserId: string, presentationId: string, referenceIds: string[]): Promise<void>;
  discardAvatarPresentation(ownerUserId: string, presentationId: string): Promise<void>;
  listArtifacts?(
    ownerUserId: string,
    limit: number,
    cursor: string | null,
  ): Promise<AgentArtifactPage>;
  previewArtifact?(
    ownerUserId: string,
    artifactId: string,
    expectedSize: number,
    expectedSha256: string,
  ): Promise<AgentArtifactPreview>;
  saveArtifact?(
    ownerUserId: string,
    artifactId: string,
    name: string,
    expectedSize: number,
    expectedSha256: string,
  ): Promise<boolean>;
  loadSkillCatalog?(ownerUserId: string): Promise<AgentSkillDefinition[]>;
  saveSkillOverride?(ownerUserId: string, input: AgentSkillMutationInput): Promise<AgentSkillDefinition>;
  resetSkillOverride?(ownerUserId: string, kind: AgentSkillKind, key: string): Promise<AgentSkillDefinition>;
  prepareConversation?(ownerUserId: string, agentId: string): Promise<PreparedAgentConversation>;
  loadConversationActivity?(
    ownerUserId: string,
    roomId: string,
  ): Promise<AgentConversationActivitySnapshot>;
  loadProfileActivity?(
    ownerUserId: string,
    agentId: string,
  ): Promise<AgentProfileActivitySnapshot>;
  listTeams?(ownerUserId: string): Promise<AgentTeamSummary[]>;
  createTeam?(ownerUserId: string, input: CreateAgentTeamInput): Promise<AgentTeamSummary>;
  loadTeam?(ownerUserId: string, teamId: string): Promise<AgentTeamDetail>;
  inviteAgentToTeam?(ownerUserId: string, teamId: string, agentId: string): Promise<AgentTeamDetail>;
  updateTeamMember?(
    ownerUserId: string,
    teamId: string,
    agentId: string,
    input: UpdateAgentTeamMemberInput,
  ): Promise<AgentTeamDetail>;
  setTeamDefaultAgent?(ownerUserId: string, teamId: string, agentId: string): Promise<AgentTeamDetail>;
  setTeamProjectManager?(ownerUserId: string, teamId: string, agentId: string): Promise<AgentTeamDetail>;
  removeAgentFromTeam?(ownerUserId: string, teamId: string, agentId: string): Promise<AgentTeamDetail>;
  listStaffingProposals?(ownerUserId: string, sourceRoomId: string): Promise<AgentStaffingProposal[]>;
  resolveStaffingProposal?(
    ownerUserId: string,
    sourceRoomId: string,
    proposalId: string,
    kind: AgentStaffingProposal["kind"],
    approved: boolean,
  ): Promise<AgentStaffingResolution>;
  loadTeamConversation?(
    ownerUserId: string,
    teamId: string,
    beforeMessageId?: string | null,
    limit?: number,
  ): Promise<AgentTeamConversationSnapshot>;
  queueTeamMessage?(
    ownerUserId: string,
    teamId: string,
    content: string,
    mentionedAgentIds: string[],
    attachmentIds: string[],
  ): Promise<QueuedAgentTeamMessage>;
  dispatchNextTeamDelivery?(
    ownerUserId: string,
    teamId: string,
  ): Promise<DispatchedAgentTeamDelivery | null>;
  loadTeamMemberActivity?(
    ownerUserId: string,
    teamId: string,
    agentId: string,
  ): Promise<AgentTeamMemberActivitySnapshot>;
  loadTeamRuns?(ownerUserId: string, teamId: string): Promise<AgentTeamRunHistorySnapshot>;
  cancelTeamRun?(ownerUserId: string, teamId: string, runId: string): Promise<void>;
  loadTeamDashboard?(ownerUserId: string, teamId: string): Promise<AgentProjectDashboardSnapshot>;
  retryTeamRun?(
    ownerUserId: string,
    teamId: string,
    runId: string,
  ): Promise<AgentTeamTodo>;
  listTeamTodos?(ownerUserId: string, teamId: string, includeTerminal: boolean): Promise<AgentTeamTodo[]>;
  listTeamTodoProgress?(
    ownerUserId: string,
    teamId: string,
    todoId: string,
    limit?: number,
  ): Promise<AgentTeamTodoProgress[]>;
  createTeamTodo?(
    ownerUserId: string,
    teamId: string,
    input: SaveAgentTeamTodoInput,
  ): Promise<AgentTeamTodo>;
  updateTeamTodo?(
    ownerUserId: string,
    teamId: string,
    input: SaveAgentTeamTodoInput,
  ): Promise<AgentTeamTodo>;
  reorderTeamTodos?(ownerUserId: string, teamId: string, todoIds: string[]): Promise<AgentTeamTodo[]>;
  cancelTeamTodo?(
    ownerUserId: string,
    teamId: string,
    todoId: string,
    expectedUpdatedAtUnixMs: number,
  ): Promise<AgentTeamTodo>;
  listTeamAssets?(ownerUserId: string, teamId: string): Promise<AgentTeamAsset[]>;
  listTeamAssetReviews?(ownerUserId: string, teamId: string): Promise<AgentTeamAssetReview[]>;
  saveTeamAsset?(
    ownerUserId: string,
    teamId: string,
    input: SaveAgentTeamAssetInput,
  ): Promise<AgentTeamAsset>;
  archiveTeamAsset?(
    ownerUserId: string,
    teamId: string,
    assetId: string,
    expectedRevision: number,
  ): Promise<AgentTeamAsset>;
  listTeamAssetRevisions?(
    ownerUserId: string,
    teamId: string,
    assetId: string,
  ): Promise<AgentTeamAssetRevision[]>;
  listProjectRequirementSurveys?(
    ownerUserId: string,
    projectId: string,
  ): Promise<RequirementSurvey[]>;
  resolveProjectRequirementSurvey?(
    ownerUserId: string,
    projectId: string,
    surveyId: string,
    expectedVersion: number,
    answers: RequirementSurveyAnswers,
  ): Promise<RequirementSurvey>;
  sendConversationDraft?(input: {
    ownerUserId: string;
    roomId: string;
    guidanceTurnId: string | null;
    submission: { content: string; attachmentIds: string[] };
  }): Promise<ConversationSendAck>;
}
