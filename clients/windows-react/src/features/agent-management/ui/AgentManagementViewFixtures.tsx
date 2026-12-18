import { render } from "@testing-library/react";
import { vi } from "vitest";
import {
  agentProfessionLabels,
  type AgentProfileEditorCatalog,
  type AgentProfileActivitySnapshot,
  type AgentProfileSummary,
} from "../domain/agentManagement";
import type { AgentManagementPort } from "../ports/AgentManagementPort";
import { AgentManagementView } from "./AgentManagementView";

export function renderView(port = stubPort()) {
  return render(<AgentManagementView ownerUserId="owner-1" port={port} />);
}

export function activityItem(
  agentId: string,
  runId: string,
  deliveryStatus: "running" | "completed",
): AgentProfileActivitySnapshot["items"][number] {
  return {
    deliveryId: `delivery-${runId}`,
    roomId: agentId === "agent-1" ? "11111111-1111-4111-8111-111111111111" : "22222222-2222-4222-8222-222222222222",
    agentId,
    turnId: `turn-${runId}`,
    runId,
    deliveryStatus,
    runStatus: deliveryStatus === "running" ? "running" : "succeeded",
    responseMessageId: deliveryStatus === "running" ? null : `message-${runId}`,
    createdAtUnixMs: 10,
    updatedAtUnixMs: 20,
  };
}

export function deferred<T>() {
  let resolve!: (value: T) => void;
  const promise = new Promise<T>((accept) => {
    resolve = accept;
  });
  return { promise, resolve };
}

export function skillProjection(kind: "profession" | "projectType", key: string) {
  const resources = [
    "workflow",
    "deliverables",
    "quality",
    "collaboration",
    "worked-examples-and-counterexamples",
  ].map((name) => ({
    relativePath: `references/${name}.md`,
    title: name,
    summary: `${name} summary`,
    markdown: "body",
    sizeBytes: 4,
  }));
  return {
    skillRef: `AS-${kind === "projectType" ? "project_type" : "profession"}-${key}-aaaaaaaaaaaa`,
    skillRefEn: `AS-${kind === "projectType" ? "project_type" : "profession"}-${key}-bbbbbbbbbbbb`,
    instructionsSha256: "a".repeat(64),
    instructionsSha256En: "b".repeat(64),
    resources,
    resourcesEn: resources,
  };
}

export function stubPort(overrides: Partial<AgentManagementPort> = {}): AgentManagementPort {
  return {
    listProfiles: vi.fn(async () => [profile()]),
    loadEditorCatalog: vi.fn(async () => catalog()),
    loadProfileEditor: vi.fn(async () => ({
      profile: profile(),
      rolePrompt: "私有角色 Prompt",
      heartbeatPrompt: "检查阻塞和待推进工作",
    })),
    saveProfile: vi.fn(async (_ownerUserId, input) => ({
      ...profile(),
      id: input.agentId ?? "agent-created",
      name: input.name,
      description: input.description,
      modelConfigId: input.modelConfigId,
      thinkingLevel: input.thinkingLevel,
      professionKey: input.professionKey,
      heartbeatEnabled: input.heartbeatEnabled,
      heartbeatIntervalSeconds: input.heartbeatIntervalSeconds,
      canManageStaff: input.canManageStaff,
      canAccessLocalProjects: input.canAccessLocalProjects,
      updatedAtUnixMs: 30,
    })),
    pickAvatar: vi.fn(async () => null),
    loadAvatarHistory: vi.fn(async () => []),
    discardAvatarReferences: vi.fn(async () => undefined),
    discardAvatarPresentation: vi.fn(async () => undefined),
    ...overrides,
  };
}

export function catalog(): AgentProfileEditorCatalog {
  return {
    models: [
      {
        id: "model-1",
        displayName: "主要模型",
        modelName: "gpt-test",
        provider: "openai",
        defaultThinkingLevel: "high",
        supportsReasoning: true,
        thinkingLevels: ["auto", "high"],
      },
    ],
    professions: Object.entries(agentProfessionLabels).map(([key, label]) => ({
      key,
      label,
      description: `${label}职责`,
      categoryKey: "general",
      categoryLabel: "通用",
    })) as AgentProfileEditorCatalog["professions"],
    defaultRolePrompt: "默认角色 Prompt",
  };
}

export function profile(): AgentProfileSummary {
  return {
    id: "agent-1",
    name: "界面设计师",
    description: "负责产品界面与视觉规范",
    modelConfigId: "model-1",
    thinkingLevel: "high",
    professionKey: "ui_designer",
    heartbeatEnabled: true,
    heartbeatIntervalSeconds: 900,
    lastHeartbeatAtUnixMs: 100,
    nextHeartbeatAtUnixMs: 200,
    canManageStaff: false,
    canAccessLocalProjects: true,
    hasAvatar: false,
    createdAtUnixMs: 10,
    updatedAtUnixMs: 20,
    avatarPreviewUrl: null,
  };
}
