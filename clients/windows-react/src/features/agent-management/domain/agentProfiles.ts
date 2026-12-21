import { z } from "zod";

export const agentThinkingLevelSchema = z.enum([
  "auto",
  "none",
  "minimal",
  "low",
  "medium",
  "high",
  "xhigh",
  "max",
]);

export const agentProfileSummarySchema = z
  .object({
    id: z.string().trim().min(1).max(512),
    name: z.string().trim().min(1).max(120),
    description: z.string().trim().max(2_000),
    modelConfigId: z.string().trim().min(1).max(512),
    thinkingLevel: agentThinkingLevelSchema.nullable(),
    heartbeatEnabled: z.boolean(),
    heartbeatIntervalSeconds: z.number().int().min(60).max(86_400),
    lastHeartbeatAtUnixMs: z.number().int().nonnegative().nullable(),
    nextHeartbeatAtUnixMs: z.number().int().nonnegative().nullable(),
    canManageStaff: z.boolean(),
    canAccessLocalProjects: z.boolean(),
    hasAvatar: z.boolean(),
    avatarPreviewUrl: z
      .string()
      .max(2_048)
      .refine((value) => {
        try {
          const url = new URL(value);
          const native = url.protocol === "chatos-agent:" && url.hostname === "localhost";
          const windows = url.protocol === "http:" && url.hostname === "chatos-agent.localhost" && url.port === "";
          const parts = url.pathname.split("/").filter(Boolean);
          return (
            (native || windows) &&
            url.username === "" &&
            url.password === "" &&
            url.search === "" &&
            url.hash === "" &&
            parts.length === 3 &&
            /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/u.test(parts[0] ?? "") &&
            /^[A-Za-z0-9._-]{1,512}$/u.test(parts[1] ?? "") &&
            /^(?:0|[1-9][0-9]*)$/u.test(parts[2] ?? "")
          );
        } catch {
          return false;
        }
      })
      .nullable(),
    createdAtUnixMs: z.number().int().nonnegative(),
    updatedAtUnixMs: z.number().int().nonnegative(),
  })
  .strict()
  .superRefine((profile, context) => {
    if (profile.updatedAtUnixMs < profile.createdAtUnixMs) {
      context.addIssue({
        code: "custom",
        message: "Agent 更新时间不能早于创建时间。",
        path: ["updatedAtUnixMs"],
      });
    }
    if (profile.hasAvatar !== (profile.avatarPreviewUrl != null)) {
      context.addIssue({
        code: "custom",
        message: "Agent 头像状态与安全预览不一致。",
        path: ["avatarPreviewUrl"],
      });
    }
  });

export const agentProfileListSchema = z
  .array(agentProfileSummarySchema)
  .max(10_000)
  .superRefine((profiles, context) => {
    const identifiers = new Set<string>();
    profiles.forEach((profile, index) => {
      if (identifiers.has(profile.id)) {
        context.addIssue({
          code: "custom",
          message: "Agent 标识不能重复。",
          path: [index, "id"],
        });
      }
      identifiers.add(profile.id);
    });
  });

export type AgentProfileSummary = z.infer<typeof agentProfileSummarySchema>;

export const agentModelOptionSchema = z
  .object({
    id: z.string().trim().min(1).max(512),
    displayName: z.string().trim().min(1).max(500),
    modelName: z.string().trim().min(1).max(500),
    provider: z.string().trim().min(1).max(200),
    defaultThinkingLevel: agentThinkingLevelSchema.nullable(),
    supportsReasoning: z.boolean(),
    thinkingLevels: z.array(agentThinkingLevelSchema).max(8),
  })
  .strict();

export const agentProfileEditorCatalogSchema = z
  .object({
    models: z.array(agentModelOptionSchema).max(1_000),
    defaultRolePrompt: z.string().trim().min(1).max(32_000),
  })
  .strict();

export const agentProfileEditorDataSchema = z
  .object({
    profile: agentProfileSummarySchema,
    rolePrompt: z.string().trim().min(1).max(32_000),
    heartbeatPrompt: z.string().trim().max(8_000),
  })
  .strict();

export const agentAvatarDraftSchema = z
  .object({
    id: z.string().regex(/^reference_[0-9a-f]{32}$/u),
    name: z.string().trim().min(1).max(1_024),
    mimeType: z.enum(["image/png", "image/jpeg", "image/webp"]),
    byteSize: z
      .number()
      .int()
      .positive()
      .max(20 * 1_024 * 1_024),
    previewUrl: z
      .string()
      .max(2_048)
      .refine((value) => {
        try {
          const url = new URL(value);
          const native = url.protocol === "chatos-media:" && url.hostname === "localhost";
          const windows = url.protocol === "http:" && url.hostname === "chatos-media.localhost" && url.port === "";
          return (
            (native || windows) &&
            url.username === "" &&
            url.password === "" &&
            url.search === "" &&
            url.hash === ""
          );
        } catch {
          return false;
        }
      })
      .nullable(),
  })
  .strict();

export type AgentAvatarAction =
  | { kind: "preserve" }
  | { kind: "remove" }
  | { kind: "staged"; presentationId: string; referenceId: string }
  | { kind: "history"; recordId: string; contentToken: string };

export interface AgentAvatarHistoryAsset {
  recordId: string;
  contentToken: string;
  previewUrl: string;
  createdAtUnixMs: number;
}

export interface AgentProfileMutationInput {
  agentId: string | null;
  expectedUpdatedAtUnixMs: number | null;
  name: string;
  description: string;
  rolePrompt: string;
  modelConfigId: string;
  thinkingLevel: z.infer<typeof agentThinkingLevelSchema> | null;
  canManageStaff: boolean;
  canAccessLocalProjects: boolean;
  heartbeatEnabled: boolean;
  heartbeatIntervalSeconds: number;
  heartbeatPrompt: string;
  avatar: AgentAvatarAction;
}

export type AgentProfileEditorCatalog = z.infer<typeof agentProfileEditorCatalogSchema>;
export type AgentProfileEditorData = z.infer<typeof agentProfileEditorDataSchema>;
export type AgentAvatarDraft = z.infer<typeof agentAvatarDraftSchema>;
