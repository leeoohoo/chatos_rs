import { z } from "zod";
import { agentProfessionKeySchema, agentThinkingLevelSchema } from "./agentProfiles";

export const agentTeamSummarySchema = z
  .object({
    id: z.string().uuid(),
    projectId: z.string().trim().min(1).max(512),
    name: z.string().trim().min(1).max(160),
    goal: z.string().trim().max(8_000),
    defaultAgentId: z.string().trim().min(1).max(512).nullable(),
    projectManagerAgentId: z.string().trim().min(1).max(512).nullable(),
    memberCount: z.number().int().min(0).max(10_000),
    createdAtUnixMs: z.number().int().nonnegative(),
    updatedAtUnixMs: z.number().int().nonnegative(),
  })
  .strict()
  .superRefine((team, context) => {
    if (team.updatedAtUnixMs < team.createdAtUnixMs) {
      context.addIssue({
        code: "custom",
        message: "Agent 团队更新时间不能早于创建时间。",
        path: ["updatedAtUnixMs"],
      });
    }
  });

export const agentTeamListSchema = z
  .array(agentTeamSummarySchema)
  .max(1_000)
  .superRefine((teams, context) => {
    const teamIds = new Set<string>();
    const projectIds = new Set<string>();
    teams.forEach((team, index) => {
      if (teamIds.has(team.id) || projectIds.has(team.projectId)) {
        context.addIssue({
          code: "custom",
          message: "同一项目只能有一个活动 Agent 团队。",
          path: [index],
        });
      }
      teamIds.add(team.id);
      projectIds.add(team.projectId);
    });
  });

export const agentTeamMemberSummarySchema = z
  .object({
    agentId: z.string().trim().min(1).max(512),
    role: z.string().trim().min(1).max(160),
    responsibility: z.string().trim().max(8_000),
    joinedAtUnixMs: z.number().int().nonnegative(),
  })
  .strict();

export const agentTeamDetailSchema = z
  .object({
    team: agentTeamSummarySchema,
    members: z.array(agentTeamMemberSummarySchema).max(1_000),
  })
  .strict()
  .superRefine((detail, context) => {
    const agentIds = new Set<string>();
    detail.members.forEach((member, index) => {
      if (agentIds.has(member.agentId)) {
        context.addIssue({
          code: "custom",
          message: "Agent 团队成员不能重复。",
          path: ["members", index, "agentId"],
        });
      }
      agentIds.add(member.agentId);
    });
    if (detail.team.memberCount !== detail.members.length) {
      context.addIssue({
        code: "custom",
        message: "Agent 团队成员数量不一致。",
        path: ["team", "memberCount"],
      });
    }
    for (const [field, agentId] of [
      ["defaultAgentId", detail.team.defaultAgentId],
      ["projectManagerAgentId", detail.team.projectManagerAgentId],
    ] as const) {
      if (agentId != null && !agentIds.has(agentId)) {
        context.addIssue({
          code: "custom",
          message: "Agent 团队负责人必须是活动成员。",
          path: ["team", field],
        });
      }
    }
  });

export const agentStaffingProposalSchema = z
  .object({
    id: z.string().trim().min(1).max(512),
    kind: z.enum(["agentCreation", "existingAgentMembership", "agentRemoval"]),
    sourceRoomId: z.string().uuid(),
    proposerAgentId: z.string().trim().min(1).max(512),
    status: z.literal("pending"),
    name: z.string().trim().min(1).max(120).nullable(),
    role: z.string().trim().min(1).max(160).nullable(),
    responsibility: z.string().trim().max(8_000).nullable(),
    rolePrompt: z.string().trim().min(1).max(32_000).nullable(),
    thinkingLevel: agentThinkingLevelSchema.nullable(),
    professionKey: agentProfessionKeySchema.nullable(),
    rationale: z.string().trim().max(4_000).nullable(),
    targetTeamId: z.string().uuid().nullable(),
    targetAgentId: z.string().trim().min(1).max(512).nullable(),
    reason: z.string().trim().min(1).max(4_000).nullable(),
    handoffPlan: z.string().trim().max(8_000).nullable(),
    createdAtUnixMs: z.number().int().nonnegative(),
  })
  .strict()
  .superRefine((proposal, context) => {
    const valid =
      proposal.kind === "agentCreation"
        ? proposal.name != null &&
          proposal.role != null &&
          proposal.rolePrompt != null &&
          proposal.professionKey != null &&
          proposal.targetTeamId == null &&
          proposal.targetAgentId == null &&
          proposal.reason == null
        : proposal.kind === "existingAgentMembership"
          ? proposal.targetTeamId != null &&
            proposal.targetAgentId != null &&
            proposal.role != null &&
            proposal.name == null &&
            proposal.reason == null
          : proposal.targetTeamId === proposal.sourceRoomId &&
            proposal.targetAgentId != null &&
            proposal.reason != null &&
            proposal.name == null &&
            proposal.role == null;
    if (!valid) {
      context.addIssue({ code: "custom", message: "Agent 人员提案字段不一致。" });
    }
  });

export const agentStaffingProposalListSchema = z
  .array(agentStaffingProposalSchema)
  .max(3_000)
  .superRefine((proposals, context) => {
    const identifiers = new Set<string>();
    proposals.forEach((proposal, index) => {
      if (identifiers.has(proposal.id)) {
        context.addIssue({ code: "custom", message: "Agent 人员提案不能重复。", path: [index, "id"] });
      }
      identifiers.add(proposal.id);
    });
  });

export const agentStaffingResolutionSchema = z
  .object({
    proposalId: z.string().trim().min(1).max(512),
    kind: z.enum(["agentCreation", "existingAgentMembership", "agentRemoval"]),
    status: z.enum(["approved", "rejected"]),
    sourceRoomId: z.string().uuid(),
    affectedTeamId: z.string().uuid().nullable(),
    createdAgentId: z.string().trim().min(1).max(512).nullable(),
  })
  .strict()
  .superRefine((resolution, context) => {
    if (
      resolution.status === "rejected" &&
      (resolution.affectedTeamId != null || resolution.createdAgentId != null)
    ) {
      context.addIssue({ code: "custom", message: "被拒绝提案不能产生人员变更。" });
      return;
    }
    if (resolution.status !== "approved") return;
    const valid =
      resolution.kind === "agentCreation"
        ? resolution.createdAgentId != null
        : resolution.createdAgentId == null && resolution.affectedTeamId != null;
    if (!valid) {
      context.addIssue({ code: "custom", message: "Agent 人员提案审批结果不一致。" });
    }
  });

export type AgentStaffingProposal = z.infer<typeof agentStaffingProposalSchema>;
export type AgentStaffingResolution = z.infer<typeof agentStaffingResolutionSchema>;

export const agentTeamMessageSchema = z
  .object({
    id: z.string().trim().min(1).max(512),
    senderKind: z.enum(["human", "agent", "system"]),
    senderId: z.string().trim().min(1).max(512),
    content: z.string().max(1_000_000),
    mentionedAgentIds: z.array(z.string().trim().min(1).max(512)).max(100),
    attachments: z
      .array(
        z
          .object({
            id: z.string().trim().min(1).max(512),
            name: z.string().trim().min(1).max(255),
            mimeType: z.string().trim().min(1).max(200),
            size: z
              .number()
              .int()
              .positive()
              .max(20 * 1_024 * 1_024),
            kind: z.enum(["image", "file", "audio"]),
          })
          .strict(),
      )
      .max(20),
    createdAtUnixMs: z.number().int().nonnegative(),
  })
  .strict()
  .superRefine((message, context) => {
    if (new Set(message.mentionedAgentIds).size !== message.mentionedAgentIds.length) {
      context.addIssue({ code: "custom", message: "团队消息中的 @Agent 不能重复。", path: ["mentionedAgentIds"] });
    }
    const attachmentIds = new Set<string>();
    message.attachments.forEach((attachment, index) => {
      if (attachmentIds.has(attachment.id)) {
        context.addIssue({
          code: "custom",
          message: "团队消息附件不能重复。",
          path: ["attachments", index, "id"],
        });
      }
      attachmentIds.add(attachment.id);
    });
  });

export const agentTeamDeliverySchema = z
  .object({
    id: z.string().trim().min(1).max(512),
    messageId: z.string().trim().min(1).max(512),
    targetAgentId: z.string().trim().min(1).max(512),
    triggerKind: z.enum(["mention", "default_agent", "agent_mention", "heartbeat", "todo", "todo_status"]),
    status: z.enum(["pending", "running", "completed", "failed", "cancelled"]),
    responseMessageId: z.string().trim().min(1).max(512).nullable(),
    lastError: z.string().max(2_000).nullable(),
    createdAtUnixMs: z.number().int().nonnegative(),
    completedAtUnixMs: z.number().int().nonnegative().nullable(),
  })
  .strict();

export const agentTeamConversationSnapshotSchema = z
  .object({
    teamId: z.string().uuid(),
    messages: z.array(agentTeamMessageSchema).max(200),
    deliveries: z.array(agentTeamDeliverySchema).max(500),
    hasOlder: z.boolean().optional(),
  })
  .strict()
  .superRefine((snapshot, context) => {
    const messageIds = new Set<string>();
    snapshot.messages.forEach((message, index) => {
      if (messageIds.has(message.id)) {
        context.addIssue({ code: "custom", message: "团队消息不能重复。", path: ["messages", index, "id"] });
      }
      messageIds.add(message.id);
    });
    const deliveryIds = new Set<string>();
    snapshot.deliveries.forEach((delivery, index) => {
      if (deliveryIds.has(delivery.id)) {
        context.addIssue({
          code: "custom",
          message: "团队 Delivery 不能重复。",
          path: ["deliveries", index, "id"],
        });
      }
      deliveryIds.add(delivery.id);
    });
  });

export const queuedAgentTeamMessageSchema = z
  .object({
    messageId: z.string().trim().min(1).max(512),
    teamId: z.string().uuid(),
    createdAtUnixMs: z.number().int().nonnegative(),
    deliveries: z
      .array(
        z
          .object({
            deliveryId: z.string().trim().min(1).max(512),
            targetAgentId: z.string().trim().min(1).max(512),
            triggerKind: z.enum(["mention", "default_agent"]),
          })
          .strict(),
      )
      .max(100),
  })
  .strict();

export const dispatchedAgentTeamDeliverySchema = z
  .object({
    deliveryId: z.string().trim().min(1).max(512),
    teamId: z.string().uuid(),
    agentId: z.string().trim().min(1).max(512),
    turnId: z.string().trim().min(1).max(512),
    runId: z.string().trim().min(1).max(512),
  })
  .strict();

export const agentTeamRunSummarySchema = z
  .object({
    deliveryId: z.string().trim().min(1).max(512),
    messageId: z.string().trim().min(1).max(512),
    agentId: z.string().trim().min(1).max(512),
    lane: z.enum(["manager", "executor"]),
    triggerKind: z.enum(["mention", "default_agent", "agent_mention", "heartbeat", "todo", "todo_status"]),
    deliveryStatus: z.enum(["pending", "running", "completed", "failed", "cancelled"]),
    runStatus: z.enum(["ready", "running", "succeeded", "failed", "cancelled"]),
    turnId: z.string().trim().min(1).max(512),
    runId: z.string().trim().min(1).max(512),
    responseMessageId: z.string().trim().min(1).max(512).nullable(),
    lastError: z.string().max(2_000).nullable(),
    createdAtUnixMs: z.number().int().nonnegative(),
    updatedAtUnixMs: z.number().int().nonnegative(),
  })
  .strict()
  .superRefine((run, context) => {
    const expectedRunStatus = {
      pending: "ready",
      running: "running",
      completed: "succeeded",
      failed: "failed",
      cancelled: "cancelled",
    }[run.deliveryStatus];
    if (run.runStatus !== expectedRunStatus) {
      context.addIssue({ code: "custom", message: "团队 Delivery 与 Run 状态不一致。", path: ["runStatus"] });
    }
    if ((run.lane === "executor") !== (run.triggerKind === "todo")) {
      context.addIssue({ code: "custom", message: "团队 Run 执行通道与触发来源不一致。", path: ["lane"] });
    }
    if (run.updatedAtUnixMs < run.createdAtUnixMs) {
      context.addIssue({
        code: "custom",
        message: "团队 Run 更新时间不能早于创建时间。",
        path: ["updatedAtUnixMs"],
      });
    }
  });

export const agentTeamRunHistorySnapshotSchema = z
  .object({
    teamId: z.string().uuid(),
    messageCount: z.number().int().nonnegative(),
    pendingDeliveryCount: z.number().int().nonnegative(),
    runningDeliveryCount: z.number().int().nonnegative(),
    completedDeliveryCount: z.number().int().nonnegative(),
    failedDeliveryCount: z.number().int().nonnegative(),
    cancelledDeliveryCount: z.number().int().nonnegative(),
    runs: z.array(agentTeamRunSummarySchema).max(500),
  })
  .strict()
  .superRefine((snapshot, context) => {
    const identities = new Set<string>();
    snapshot.runs.forEach((run, index) => {
      for (const identity of [run.deliveryId, run.turnId, run.runId]) {
        if (identities.has(identity)) {
          context.addIssue({ code: "custom", message: "团队 Run 标识不能重复。", path: ["runs", index] });
        }
        identities.add(identity);
      }
    });
    const deliveryCount =
      snapshot.pendingDeliveryCount +
      snapshot.runningDeliveryCount +
      snapshot.completedDeliveryCount +
      snapshot.failedDeliveryCount +
      snapshot.cancelledDeliveryCount;
    if (deliveryCount < snapshot.runs.length) {
      context.addIssue({ code: "custom", message: "团队 Delivery 汇总少于已记录 Run。", path: ["runs"] });
    }
  });
