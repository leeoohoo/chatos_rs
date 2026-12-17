import { z } from "zod";
export { agentProfessionLabels } from "./agentProfiles";
import {
  agentTeamSummarySchema,
  agentTeamDetailSchema,
  agentTeamConversationSnapshotSchema,
  queuedAgentTeamMessageSchema,
  dispatchedAgentTeamDeliverySchema,
  agentTeamRunSummarySchema,
  agentTeamRunHistorySnapshotSchema,
} from "./agentTeams";
import {
  agentTeamTodoSchema,
  agentTeamTodoProgressSchema,
  agentTeamAssetCategorySchema,
  agentTeamAssetSchema,
  agentTeamAssetUpdateSuggestionSchema,
  agentTeamAssetReviewSchema,
  agentTeamAssetRevisionSchema,
  agentProjectMilestoneSchema,
  agentProjectIssueSchema,
  agentProjectDashboardSchema,
  agentProjectDashboardSnapshotSchema,
} from "./agentTeamWork";
export {
  agentProfessionKeySchema,
  agentThinkingLevelSchema,
  agentProfileSummarySchema,
  agentProfileListSchema,
  type AgentProfileSummary,
  agentModelOptionSchema,
  agentProfessionOptionSchema,
  agentProfileEditorCatalogSchema,
  agentProfileEditorDataSchema,
  agentAvatarDraftSchema,
  type AgentAvatarAction,
  type AgentAvatarHistoryAsset,
  type AgentProfileMutationInput,
  type AgentProfileEditorCatalog,
  type AgentProfileEditorData,
  type AgentAvatarDraft,
} from "./agentProfiles";
export {
  agentTeamSummarySchema,
  agentTeamListSchema,
  agentTeamMemberSummarySchema,
  agentTeamDetailSchema,
  agentStaffingProposalSchema,
  agentStaffingProposalListSchema,
  agentStaffingResolutionSchema,
  type AgentStaffingProposal,
  type AgentStaffingResolution,
  agentTeamMessageSchema,
  agentTeamDeliverySchema,
  agentTeamConversationSnapshotSchema,
  queuedAgentTeamMessageSchema,
  dispatchedAgentTeamDeliverySchema,
  agentTeamRunSummarySchema,
  agentTeamRunHistorySnapshotSchema,
} from "./agentTeams";
export {
  agentTeamTodoExecutionContractSchema,
  agentTeamTodoExecutionPlanSchema,
  agentTeamTodoSchema,
  agentTeamTodoListSchema,
  agentTeamTodoProgressSchema,
  agentTeamTodoProgressListSchema,
  agentTeamAssetCategorySchema,
  agentTeamAssetSchema,
  agentTeamAssetListSchema,
  agentTeamAssetUpdateSuggestionSchema,
  agentTeamAssetReviewSchema,
  agentTeamAssetReviewListSchema,
  agentTeamAssetRevisionSchema,
  agentTeamAssetRevisionListSchema,
  agentProjectMilestoneSchema,
  agentProjectIssueSchema,
  agentProjectDashboardSchema,
  agentProjectDashboardSnapshotSchema,
  agentProjectManagerBriefMaximumLength,
  isLegacyAgentProjectManagerBrief,
} from "./agentTeamWork";

export const preparedAgentConversationSchema = z
  .object({
    roomId: z.string().uuid(),
    agentId: z.string().trim().min(1).max(512),
    conversationId: z.string().regex(/^agent-direct-v2-[0-9a-f-]{36}$/u),
    title: z.string().trim().min(1).max(120),
    createdAtUnixMs: z.number().int().nonnegative(),
    updatedAtUnixMs: z.number().int().nonnegative(),
  })
  .strict()
  .superRefine((conversation, context) => {
    if (conversation.updatedAtUnixMs < conversation.createdAtUnixMs) {
      context.addIssue({
        code: "custom",
        message: "Agent 私聊更新时间不能早于创建时间。",
        path: ["updatedAtUnixMs"],
      });
    }
    if (conversation.conversationId !== `agent-direct-v2-${conversation.roomId}`) {
      context.addIssue({
        code: "custom",
        message: "Agent 私聊身份不一致。",
        path: ["conversationId"],
      });
    }
  });

export type PreparedAgentConversation = z.infer<typeof preparedAgentConversationSchema>;

export const agentConversationActivityItemSchema = z
  .object({
    deliveryId: z.string().trim().min(1).max(512),
    roomId: z.string().uuid(),
    agentId: z.string().trim().min(1).max(512),
    turnId: z.string().trim().min(1).max(512),
    runId: z.string().trim().min(1).max(512),
    deliveryStatus: z.enum(["pending", "running", "completed", "failed", "cancelled"]),
    runStatus: z.enum(["ready", "running", "succeeded", "failed", "cancelled"]),
    responseMessageId: z.string().trim().min(1).max(512).nullable(),
    createdAtUnixMs: z.number().int().nonnegative(),
    updatedAtUnixMs: z.number().int().nonnegative(),
  })
  .strict()
  .superRefine((item, context) => {
    if (item.updatedAtUnixMs < item.createdAtUnixMs) {
      context.addIssue({
        code: "custom",
        message: "Agent Run 更新时间不能早于创建时间。",
        path: ["updatedAtUnixMs"],
      });
    }
    const expectedRunStatus = {
      pending: "ready",
      running: "running",
      completed: "succeeded",
      failed: "failed",
      cancelled: "cancelled",
    }[item.deliveryStatus];
    if (item.runStatus !== expectedRunStatus) {
      context.addIssue({
        code: "custom",
        message: "Agent Delivery 与 Run 状态不一致。",
        path: ["runStatus"],
      });
    }
  });

export const agentConversationActivitySnapshotSchema = z
  .object({
    roomId: z.string().uuid(),
    agentId: z.string().trim().min(1).max(512),
    conversationId: z.string().regex(/^agent-direct-v2-[0-9a-f-]{36}$/u),
    conversationVersion: z.number().int().positive(),
    hasActiveDelivery: z.boolean(),
    items: z.array(agentConversationActivityItemSchema).max(100),
  })
  .strict()
  .superRefine((snapshot, context) => {
    if (snapshot.conversationId !== `agent-direct-v2-${snapshot.roomId}`) {
      context.addIssue({
        code: "custom",
        message: "Agent 运行动态会话身份不一致。",
        path: ["conversationId"],
      });
    }
    const identifiers = new Set<string>();
    snapshot.items.forEach((item, index) => {
      if (item.roomId !== snapshot.roomId || item.agentId !== snapshot.agentId) {
        context.addIssue({
          code: "custom",
          message: "Agent 运行动态成员身份不一致。",
          path: ["items", index],
        });
      }
      for (const identity of [item.deliveryId, item.turnId, item.runId]) {
        if (identifiers.has(identity)) {
          context.addIssue({
            code: "custom",
            message: "Agent 运行动态标识不能重复。",
            path: ["items", index],
          });
        }
        identifiers.add(identity);
      }
    });
    const hasActiveDelivery = snapshot.items.some(
      ({ deliveryStatus }) => deliveryStatus === "pending" || deliveryStatus === "running",
    );
    if (snapshot.hasActiveDelivery !== hasActiveDelivery) {
      context.addIssue({
        code: "custom",
        message: "Agent 活跃 Delivery 状态不一致。",
        path: ["hasActiveDelivery"],
      });
    }
  });

export type AgentConversationActivitySnapshot = z.infer<typeof agentConversationActivitySnapshotSchema>;

export const agentTeamMemberActivitySnapshotSchema = z
  .object({
    roomId: z.string().uuid(),
    agentId: z.string().trim().min(1).max(512),
    conversationId: z.string().trim().min(1).max(1_100),
    conversationVersion: z.number().int().nonnegative(),
    hasActiveDelivery: z.boolean(),
    items: z.array(agentConversationActivityItemSchema).max(100),
  })
  .strict()
  .superRefine((snapshot, context) => {
    if (snapshot.conversationId !== `agent-team-v2-${snapshot.roomId}-${snapshot.agentId}`) {
      context.addIssue({
        code: "custom",
        message: "团队 Agent 运行动态会话身份不一致。",
        path: ["conversationId"],
      });
    }
    const identifiers = new Set<string>();
    snapshot.items.forEach((item, index) => {
      if (item.roomId !== snapshot.roomId || item.agentId !== snapshot.agentId) {
        context.addIssue({
          code: "custom",
          message: "团队 Agent 运行动态成员身份不一致。",
          path: ["items", index],
        });
      }
      for (const identity of [item.deliveryId, item.turnId, item.runId]) {
        if (identifiers.has(identity)) {
          context.addIssue({
            code: "custom",
            message: "团队 Agent 运行动态标识不能重复。",
            path: ["items", index],
          });
        }
        identifiers.add(identity);
      }
    });
    const hasActiveDelivery = snapshot.items.some(
      ({ deliveryStatus }) => deliveryStatus === "pending" || deliveryStatus === "running",
    );
    if (snapshot.hasActiveDelivery !== hasActiveDelivery) {
      context.addIssue({
        code: "custom",
        message: "团队 Agent 活跃 Delivery 状态不一致。",
        path: ["hasActiveDelivery"],
      });
    }
  });

export type AgentTeamMemberActivitySnapshot = z.infer<typeof agentTeamMemberActivitySnapshotSchema>;

export const agentProfileActivitySnapshotSchema = z
  .object({
    agentId: z.string().trim().min(1).max(512),
    hasActiveDelivery: z.boolean(),
    items: z.array(agentConversationActivityItemSchema).max(100),
  })
  .strict()
  .superRefine((snapshot, context) => {
    const identifiers = new Set<string>();
    snapshot.items.forEach((item, index) => {
      if (item.agentId !== snapshot.agentId) {
        context.addIssue({
          code: "custom",
          message: "Agent 运行动态成员身份不一致。",
          path: ["items", index, "agentId"],
        });
      }
      for (const identity of [item.deliveryId, item.turnId, item.runId]) {
        if (identifiers.has(identity)) {
          context.addIssue({
            code: "custom",
            message: "Agent 运行动态标识不能重复。",
            path: ["items", index],
          });
        }
        identifiers.add(identity);
      }
    });
    const hasActiveDelivery = snapshot.items.some(
      ({ deliveryStatus }) => deliveryStatus === "pending" || deliveryStatus === "running",
    );
    if (snapshot.hasActiveDelivery !== hasActiveDelivery) {
      context.addIssue({
        code: "custom",
        message: "Agent 活跃 Delivery 状态不一致。",
        path: ["hasActiveDelivery"],
      });
    }
  });

export type AgentProfileActivitySnapshot = z.infer<typeof agentProfileActivitySnapshotSchema>;

export interface CreateAgentTeamInput {
  projectId: string;
  name: string;
  goal: string;
}

export interface UpdateAgentTeamMemberInput {
  role: string;
  responsibility: string;
}

export interface SaveAgentTeamAssetInput {
  assetId: string | null;
  category: z.infer<typeof agentTeamAssetCategorySchema>;
  title: string;
  markdown: string;
  expectedRevision: number | null;
}

export interface SaveAgentTeamTodoInput {
  todoId: string | null;
  agentId: string;
  title: string;
  detail: string;
  priority: number;
  dependencyIds: string[];
  expectedUpdatedAtUnixMs: number | null;
}

export type AgentTeamSummary = z.infer<typeof agentTeamSummarySchema>;
export type AgentTeamDetail = z.infer<typeof agentTeamDetailSchema>;
export type AgentTeamConversationSnapshot = z.infer<typeof agentTeamConversationSnapshotSchema>;
export type QueuedAgentTeamMessage = z.infer<typeof queuedAgentTeamMessageSchema>;
export type DispatchedAgentTeamDelivery = z.infer<typeof dispatchedAgentTeamDeliverySchema>;
export type AgentTeamRunSummary = z.infer<typeof agentTeamRunSummarySchema>;
export type AgentTeamRunHistorySnapshot = z.infer<typeof agentTeamRunHistorySnapshotSchema>;
export type AgentTeamTodo = z.infer<typeof agentTeamTodoSchema>;
export type AgentTeamTodoProgress = z.infer<typeof agentTeamTodoProgressSchema>;
export type AgentTeamAssetCategory = z.infer<typeof agentTeamAssetCategorySchema>;
export type AgentTeamAsset = z.infer<typeof agentTeamAssetSchema>;
export type AgentTeamAssetUpdateSuggestion = z.infer<typeof agentTeamAssetUpdateSuggestionSchema>;
export type AgentTeamAssetReview = z.infer<typeof agentTeamAssetReviewSchema>;
export type AgentTeamAssetRevision = z.infer<typeof agentTeamAssetRevisionSchema>;
export type AgentProjectMilestone = z.infer<typeof agentProjectMilestoneSchema>;
export type AgentProjectIssue = z.infer<typeof agentProjectIssueSchema>;
export type AgentProjectDashboard = z.infer<typeof agentProjectDashboardSchema>;
export type AgentProjectDashboardSnapshot = z.infer<typeof agentProjectDashboardSnapshotSchema>;

export function heartbeatIntervalLabel(seconds: number) {
  if (seconds === 60) return "每分钟";
  if (seconds === 300) return "每 5 分钟";
  if (seconds === 900) return "每 15 分钟";
  if (seconds === 1_800) return "每 30 分钟";
  if (seconds === 3_600) return "每小时";
  return `每 ${Math.floor(seconds / 60)} 分钟`;
}
