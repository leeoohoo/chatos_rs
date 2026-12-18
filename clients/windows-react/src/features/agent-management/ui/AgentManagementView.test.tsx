import { cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { useAgentManagementStore } from "../application/agentManagementStore";
import { useAgentSkillManagementStore } from "../application/agentSkillManagementStore";
import { useAgentTeamConversationStore } from "../application/agentTeamConversationStore";
import { useAgentTeamRunStore } from "../application/agentTeamRunStore";
import { useAgentTeamStore } from "../application/agentTeamStore";
import { useAgentTeamTodoStore } from "../application/agentTeamTodoStore";
import { AgentManagementView, TeamSystemMessage } from "./AgentManagementView";

import { renderView, stubPort, profile } from "./AgentManagementViewFixtures";
vi.mock("../../conversation-history/ui/ConversationHistoryView", () => ({
  ConversationHistoryView: ({ agentBound, assistantName }: { agentBound?: boolean; assistantName: string }) => (
    <div data-testid="agent-conversation-history" data-agent-bound={String(agentBound)} data-assistant-name={assistantName} />
  ),
}));

describe("AgentManagementView", () => {
  beforeEach(() => useAgentManagementStore.getState().reset());
  beforeEach(() => useAgentSkillManagementStore.getState().reset());
  beforeEach(() => useAgentTeamStore.getState().reset());
  beforeEach(() => useAgentTeamConversationStore.getState().reset());
  beforeEach(() => useAgentTeamRunStore.getState().reset());
  beforeEach(() => useAgentTeamTodoStore.getState().reset());
  afterEach(cleanup);

  it("renders multiline system work contracts as bounded Markdown", () => {
    const { container } = render(
      <TeamSystemMessage content={"独立 Todo 工作契约\n\n# 验证共享资产\n\n## 范围\n\n- 只做真实回归"} />,
    );

    expect(screen.getByRole("heading", { name: "验证共享资产", level: 1 })).toBeVisible();
    expect(screen.getByRole("heading", { name: "范围", level: 2 })).toBeVisible();
    expect(screen.getByText("只做真实回归")).toBeVisible();
    expect(container.querySelector(".agent-team-message--system")).toHaveClass("is-rich");
    expect(screen.queryByText("# 验证共享资产")).not.toBeInTheDocument();
  });

  it("renders macOS profile card facts and enables profile editing", async () => {
    renderView();
    expect(await screen.findByText("界面设计师")).toBeVisible();
    expect(screen.getByText("UI 设计师")).toBeVisible();
    expect(await screen.findByText("主要模型")).toBeVisible();
    expect(screen.getByText("每 15 分钟")).toBeVisible();
    expect(screen.getByText("项目与团队")).toBeVisible();
    expect(screen.getByRole("button", { name: "＋ 创建 Agent" })).toBeEnabled();
    expect(screen.getByRole("button", { name: "编辑" })).toBeEnabled();
    expect(screen.getByRole("button", { name: "私聊" })).toBeDisabled();
  });

  it("renders a custom avatar only through the controlled Agent protocol", async () => {
    const avatarProfile = {
      ...profile(),
      hasAvatar: true,
      avatarPreviewUrl: "chatos-agent://localhost/11111111-1111-4111-8111-111111111111/agent-1/20",
    };
    renderView(stubPort({ listProfiles: vi.fn(async () => [avatarProfile]) }));
    await screen.findByText("界面设计师");
    const image = document.querySelector<HTMLImageElement>(".agent-card__avatar");
    expect(image?.src).toBe(avatarProfile.avatarPreviewUrl);
  });

  it("loads, previews, and saves Local Agent Host documents", async () => {
    const artifact = {
      artifactId: "artifact-1",
      name: "交付说明.md",
      mimeType: "text/markdown",
      size: 12,
      sha256: "a".repeat(64),
      status: "stored" as const,
      createdAtUnixMs: Date.UTC(2026, 9, 25, 1, 2),
      updatedAtUnixMs: Date.UTC(2026, 9, 25, 1, 2),
    };
    const port = stubPort({
      listArtifacts: vi.fn(async () => ({ artifacts: [artifact], nextCursor: null })),
      previewArtifact: vi.fn(async () => ({ artifactId: artifact.artifactId, markdown: "# 交付说明\n\n- 已完成" })),
      saveArtifact: vi.fn(async () => true),
    });
    renderView(port);
    await screen.findByText("界面设计师");
    fireEvent.click(screen.getByRole("button", { name: /本地 Agent 文档/ }));
    expect(await screen.findByText("交付说明.md")).toBeVisible();
    expect(port.listArtifacts).toHaveBeenCalledWith("owner-1", 50, null);

    fireEvent.click(screen.getByRole("button", { name: "◎ 预览" }));
    expect(await screen.findByRole("dialog", { name: "交付说明.md 文档预览" })).toBeVisible();
    expect(screen.getByRole("heading", { name: "交付说明" })).toBeVisible();
    expect(port.previewArtifact).toHaveBeenCalledWith(
      "owner-1", artifact.artifactId, artifact.size, artifact.sha256,
    );
    fireEvent.click(screen.getByRole("button", { name: "关闭文档预览" }));

    fireEvent.click(screen.getByRole("button", { name: "另存为 交付说明.md" }));
    expect(await screen.findByRole("status")).toHaveTextContent("“交付说明.md”已保存。");
    expect(port.saveArtifact).toHaveBeenCalledWith(
      "owner-1", artifact.artifactId, artifact.name, artifact.size, artifact.sha256,
    );
  });

  it("refreshes the real Agent document list and keeps the macOS empty state", async () => {
    const listArtifacts = vi.fn(async () => ({ artifacts: [], nextCursor: null }));
    renderView(stubPort({ listArtifacts }));
    await screen.findByText("界面设计师");
    fireEvent.click(screen.getByRole("button", { name: /本地 Agent 文档/ }));
    expect(await screen.findByText("还没有本地 Agent 文档")).toBeVisible();
    fireEvent.click(screen.getByRole("button", { name: "刷新本地 Agent 文档" }));
    await waitFor(() => expect(listArtifacts).toHaveBeenCalledTimes(2));
  });

  it("opens creation with macOS defaults", async () => {
    renderView();
    await screen.findByText("界面设计师");
    fireEvent.click(screen.getByRole("button", { name: "＋ 创建 Agent" }));
    expect(await screen.findByRole("dialog", { name: "创建 Agent" })).toBeVisible();
    expect(screen.getByLabelText("角色 Prompt")).toHaveValue("默认角色 Prompt");
    expect(screen.getByLabelText("模型")).toHaveValue("model-1");
    expect(screen.getByLabelText(/职业/)).toHaveValue("general_member");
    expect(screen.getByLabelText(/主动巡检/)).not.toBeChecked();
  });

  it("loads private role and heartbeat prompts when editing", async () => {
    const port = stubPort();
    renderView(port);
    await screen.findByText("界面设计师");
    fireEvent.click(screen.getByRole("button", { name: "编辑" }));
    expect(await screen.findByRole("dialog", { name: "编辑 Agent" })).toBeVisible();
    expect(port.loadProfileEditor).toHaveBeenCalledWith("owner-1", "agent-1");
    expect(screen.getByLabelText("角色 Prompt")).toHaveValue("私有角色 Prompt");
    expect(screen.getByLabelText("巡检要求")).toHaveValue("检查阻塞和待推进工作");
  });

  it("sends the native mutation contract and closes after save", async () => {
    const port = stubPort({ listProfiles: vi.fn(async () => []) });
    renderView(port);
    await screen.findByText("还没有 Agent");
    fireEvent.click(screen.getByRole("button", { name: /^创建 Agent$/ }));
    await screen.findByRole("dialog", { name: "创建 Agent" });
    fireEvent.change(screen.getByLabelText("名称"), { target: { value: "  新 Agent  " } });
    fireEvent.change(screen.getByLabelText("说明"), { target: { value: "  处理需求  " } });
    fireEvent.change(screen.getByLabelText(/职业/), { target: { value: "business_analyst" } });
    fireEvent.click(screen.getByLabelText(/允许查看项目并创建团队/));
    fireEvent.click(screen.getByRole("button", { name: "创建" }));
    await waitFor(() => expect(port.saveProfile).toHaveBeenCalledWith("owner-1", expect.objectContaining({
      agentId: null, expectedUpdatedAtUnixMs: null, name: "新 Agent", description: "处理需求",
      rolePrompt: "默认角色 Prompt", modelConfigId: "model-1", professionKey: "business_analyst",
      canAccessLocalProjects: true, heartbeatEnabled: false, heartbeatIntervalSeconds: 900,
      heartbeatPrompt: "",
      avatar: { kind: "preserve" },
    })));
    await waitFor(() => expect(screen.queryByRole("dialog", { name: "创建 Agent" })).not.toBeInTheDocument());
  });

  it("stages a native avatar reference without exposing bytes or paths", async () => {
    const port = stubPort({
      pickAvatar: vi.fn(async () => ({
        id: `reference_${"a".repeat(32)}`,
        name: "avatar.png",
        mimeType: "image/png" as const,
        byteSize: 1_024,
        previewUrl: "chatos-media://localhost/session/reference/presentation/token",
      })),
    });
    renderView(port);
    await screen.findByText("界面设计师");
    fireEvent.click(screen.getByRole("button", { name: "编辑" }));
    await screen.findByRole("dialog", { name: "编辑 Agent" });
    fireEvent.click(screen.getByRole("button", { name: "从本机选择" }));
    expect(await screen.findByRole("img", { name: "Agent 头像预览" })).toBeVisible();
    fireEvent.click(screen.getByRole("button", { name: "保存" }));
    await waitFor(() => expect(port.saveProfile).toHaveBeenCalledWith("owner-1", expect.objectContaining({
      avatar: expect.objectContaining({
        kind: "staged",
        referenceId: `reference_${"a".repeat(32)}`,
      }),
    })));
    const payload = vi.mocked(port.saveProfile).mock.calls[0]?.[1];
    expect(JSON.stringify(payload)).not.toContain("avatar.png");
    expect(JSON.stringify(payload)).not.toContain("chatos-media");
  });

  it("selects an avatar from the safe generated image history projection", async () => {
    const historyAsset = {
      recordId: "11111111-1111-4111-8111-111111111111",
      contentToken: "b".repeat(32),
      previewUrl: "chatos-media://localhost/session/11111111-1111-4111-8111-111111111111/token",
      createdAtUnixMs: 100,
    };
    const port = stubPort({ loadAvatarHistory: vi.fn(async () => [historyAsset]) });
    renderView(port);
    await screen.findByText("界面设计师");
    fireEvent.click(screen.getByRole("button", { name: "编辑" }));
    await screen.findByRole("dialog", { name: "编辑 Agent" });
    fireEvent.click(screen.getByRole("button", { name: "从生成记录选择" }));
    fireEvent.click(await screen.findByRole("button", { name: "生成的头像候选" }));
    fireEvent.click(screen.getByRole("button", { name: "保存" }));
    await waitFor(() => expect(port.saveProfile).toHaveBeenCalledWith("owner-1", expect.objectContaining({
      avatar: {
        kind: "history",
        recordId: historyAsset.recordId,
        contentToken: historyAsset.contentToken,
      },
    })));
  });

  it("keeps the editor open when conflict protection rejects save", async () => {
    const port = stubPort({
      saveProfile: vi.fn(async () => { throw new Error("Agent 状态已经变化，请刷新后重试。"); }),
    });
    renderView(port);
    await screen.findByText("界面设计师");
    fireEvent.click(screen.getByRole("button", { name: "编辑" }));
    await screen.findByRole("dialog", { name: "编辑 Agent" });
    fireEvent.click(screen.getByRole("button", { name: "保存" }));
    expect(await screen.findByText("Agent 状态已经变化，请刷新后重试。")).toBeVisible();
    expect(screen.getByRole("dialog", { name: "编辑 Agent" })).toBeVisible();
  });

  it("shows a truthful empty state", async () => {
    renderView(stubPort({ listProfiles: vi.fn(async () => []) }));
    expect(await screen.findByText("还没有 Agent")).toBeVisible();
    expect(screen.getByText(/创建后可以直接私聊/)).toBeVisible();
  });

  it("creates one project-bound Agent team with the macOS default name", async () => {
    const createdTeam = {
      id: "11111111-1111-4111-8111-111111111111",
      projectId: "project-1",
      name: "Alpha Agent 团队",
      goal: "",
      defaultAgentId: null,
      projectManagerAgentId: null,
      memberCount: 0,
      createdAtUnixMs: 10,
      updatedAtUnixMs: 10,
    };
    const port = stubPort({
      listTeams: vi.fn(async () => []),
      createTeam: vi.fn(async () => createdTeam),
    });
    render(
      <AgentManagementView
        ownerUserId="owner-1"
        port={port}
        projects={[{ id: "project-1", title: "Alpha" }]}
      />,
    );
    await screen.findByText("界面设计师");
    fireEvent.click(screen.getByRole("button", { name: "创建 Agent 团队" }));
    expect(await screen.findByRole("dialog", { name: "创建 Agent 团队" })).toBeVisible();
    expect(screen.getByLabelText("绑定项目")).toHaveValue("project-1");
    fireEvent.click(screen.getByRole("button", { name: "创建团队" }));

    await waitFor(() => expect(port.createTeam).toHaveBeenCalledWith("owner-1", {
      projectId: "project-1",
      name: "Alpha Agent 团队",
      goal: "",
    }));
    expect(await screen.findByText("Alpha Agent 团队")).toBeVisible();
    const memberRail = await screen.findByRole("region", { name: "Agent 团队成员" });
    expect(within(memberRail).getByText("0")).toBeVisible();
  });

  it("loads team members and invites an existing account Agent", async () => {
    const team = {
      id: "11111111-1111-4111-8111-111111111111",
      projectId: "project-1",
      name: "Alpha Agent 团队",
      goal: "交付 Alpha",
      defaultAgentId: "agent-1",
      projectManagerAgentId: null,
      memberCount: 1,
      createdAtUnixMs: 10,
      updatedAtUnixMs: 20,
    };
    const secondProfile = { ...profile(), id: "agent-2", name: "后端工程师", professionKey: "backend_engineer" as const };
    const initialDetail = {
      team,
      members: [{
        agentId: "agent-1", role: "界面设计师", responsibility: "负责产品界面", joinedAtUnixMs: 20,
      }],
    };
    const invitedDetail = {
      team: { ...team, memberCount: 2, updatedAtUnixMs: 30 },
      members: [...initialDetail.members, {
        agentId: "agent-2", role: "后端工程师", responsibility: "负责后端服务", joinedAtUnixMs: 30,
      }],
    };
    const port = stubPort({
      listProfiles: vi.fn(async () => [profile(), secondProfile]),
      listTeams: vi.fn(async () => [team]),
      loadTeam: vi.fn(async () => initialDetail),
      inviteAgentToTeam: vi.fn(async () => invitedDetail),
    });
    render(
      <AgentManagementView
        ownerUserId="owner-1"
        port={port}
        projects={[{ id: "project-1", title: "Alpha" }]}
      />,
    );
    await screen.findByText("界面设计师");
    fireEvent.click(await screen.findByRole("button", { name: "Alpha Agent 团队" }));
    await screen.findByText("Alpha Agent 团队");
    await waitFor(() => expect(port.loadTeam).toHaveBeenCalledWith("owner-1", team.id));
    expect(await screen.findByRole("region", { name: "Agent 团队成员" })).toBeVisible();
    fireEvent.click(screen.getByRole("button", { name: "邀请 Agent" }));
    expect(await screen.findByRole("dialog", { name: "邀请 Agent" })).toBeVisible();
    expect(screen.getByRole("option", { name: /后端工程师/ })).toHaveAttribute("aria-selected", "true");
    fireEvent.click(screen.getByRole("button", { name: "邀请" }));

    await waitFor(() => expect(port.inviteAgentToTeam).toHaveBeenCalledWith(
      "owner-1", team.id, "agent-2",
    ));
    expect(await screen.findByText(/负责后端服务/)).toBeVisible();
    expect(within(screen.getByRole("region", { name: "Agent 团队成员" })).getByText("2")).toBeVisible();
  });

  it("edits team-scoped duties and assigns a qualified project manager", async () => {
    const team = {
      id: "11111111-1111-4111-8111-111111111111",
      projectId: "project-1",
      name: "Alpha Agent 团队",
      goal: "交付 Alpha",
      defaultAgentId: "agent-1",
      projectManagerAgentId: null,
      memberCount: 1,
      createdAtUnixMs: 10,
      updatedAtUnixMs: 20,
    };
    const manager = { ...profile(), name: "项目经理", professionKey: "project_manager" as const };
    const initialDetail = {
      team,
      members: [{
        agentId: "agent-1", role: "交付负责人", responsibility: "负责项目交付", joinedAtUnixMs: 20,
      }],
    };
    const updatedDetail = {
      team,
      members: [{ ...initialDetail.members[0]!, role: "项目统筹", responsibility: "维护计划与风险" }],
    };
    const managedDetail = {
      ...updatedDetail,
      team: { ...team, projectManagerAgentId: "agent-1", updatedAtUnixMs: 30 },
    };
    const port = stubPort({
      listProfiles: vi.fn(async () => [manager]),
      listTeams: vi.fn(async () => [team]),
      loadTeam: vi.fn(async () => initialDetail),
      updateTeamMember: vi.fn(async () => updatedDetail),
      setTeamProjectManager: vi.fn(async () => managedDetail),
    });
    render(
      <AgentManagementView
        ownerUserId="owner-1"
        port={port}
        projects={[{ id: "project-1", title: "Alpha" }]}
      />,
    );
    await screen.findByRole("heading", { name: "项目经理", level: 3 });
    fireEvent.click(await screen.findByRole("button", { name: "Alpha Agent 团队" }));
    fireEvent.click(await screen.findByRole("button", { name: "管理" }));
    expect(await screen.findByRole("dialog", { name: "管理团队成员" })).toBeVisible();
    fireEvent.change(screen.getByLabelText("当前项目角色"), { target: { value: " 项目统筹 " } });
    fireEvent.change(screen.getByLabelText("当前项目职责"), { target: { value: " 维护计划与风险 " } });
    fireEvent.click(screen.getByRole("button", { name: "保存" }));
    await waitFor(() => expect(port.updateTeamMember).toHaveBeenCalledWith(
      "owner-1", team.id, "agent-1", { role: "项目统筹", responsibility: "维护计划与风险" },
    ));
    await waitFor(() => expect(screen.queryByRole("dialog", { name: "管理团队成员" })).not.toBeInTheDocument());

    fireEvent.click(screen.getByRole("button", { name: "管理" }));
    fireEvent.click(await screen.findByRole("button", { name: "设为项目经理" }));
    await waitFor(() => expect(port.setTeamProjectManager).toHaveBeenCalledWith(
      "owner-1", team.id, "agent-1",
    ));
    expect(await screen.findByText("项目经理", { selector: "em" })).toBeVisible();
  });

});
