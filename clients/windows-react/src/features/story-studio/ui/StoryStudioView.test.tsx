import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import type { StoryStudioPort } from "../ports/StoryStudioPort";
import { StoryStudioView } from "./StoryStudioView";

import { port, mediaPort, project, plannedProject } from "./StoryStudioViewFixtures";
afterEach(cleanup);

describe("StoryStudioView", () => {
  it("creates a native project and saves source through typed intents", async () => {
    const created = project();
    const storyPort = port({
      createProject: vi.fn(async () => created),
      updateSource: vi.fn(async (request) => ({
        ...created,
        source: request.source,
        style: request.style,
        ratio: request.ratio,
        baseFingerprint: "b".repeat(64),
      })),
    });
    render(<StoryStudioView mediaPort={mediaPort()} ownerUserId="alice" port={storyPort} />);

    fireEvent.click((await screen.findAllByRole("button", { name: "新建剧情项目" }))[0]!);
    fireEvent.change(screen.getByLabelText("项目名称"), { target: { value: "雨夜来客" } });
    fireEvent.click(screen.getByRole("button", { name: "创建项目" }));
    expect(await screen.findByRole("heading", { name: "雨夜来客" })).toBeVisible();
    expect(storyPort.createProject).toHaveBeenCalledWith(expect.objectContaining({
      ownerUserId: "alice",
      presentationId: expect.any(String),
      textModelId: "text-model",
      imageModelId: "image-model",
      videoModelId: "video-model",
    }));

    fireEvent.change(screen.getByRole("textbox", { name: "故事原文" }), {
      target: { value: "雨夜里，陌生人敲响了门。" },
    });
    fireEvent.click(screen.getByRole("button", { name: "保存原文" }));
    await waitFor(() => expect(storyPort.updateSource).toHaveBeenCalledWith(expect.objectContaining({
      projectId: created.id,
      baseFingerprint: "a".repeat(64),
      source: "雨夜里，陌生人敲响了门。",
    })));
  });

  it("updates project settings through the native typed command", async () => {
    const canonical = plannedProject();
    const updated = {
      ...canonical,
      title: "雨夜来客 · 第二版",
      description: "调整后的项目说明",
      models: { ...canonical.models, textModelId: "text-model-2" },
      baseFingerprint: "b".repeat(64),
    };
    const updateProjectSettings = vi.fn(async () => updated);
    const storyPort = port({
      loadProjects: vi.fn(async () => ({ items: [canonical], nextCursor: null, unreadableCount: 0 })),
      updateProjectSettings,
    });
    render(<StoryStudioView mediaPort={mediaPort(true)} ownerUserId="alice" port={storyPort} />);

    fireEvent.click(await screen.findByRole("button", { name: "剧情设置" }));
    expect(screen.getByRole("heading", { name: "剧情设置" })).toBeVisible();
    fireEvent.change(screen.getByLabelText("项目名称"), {
      target: { value: "雨夜来客 · 第二版" },
    });
    fireEvent.change(screen.getByLabelText("项目说明"), {
      target: { value: "调整后的项目说明" },
    });
    fireEvent.change(screen.getByLabelText("文本规划模型"), {
      target: { value: "text-model-2" },
    });
    fireEvent.click(screen.getByRole("button", { name: "保存设置" }));

    await waitFor(() => expect(updateProjectSettings).toHaveBeenCalledWith(expect.objectContaining({
      ownerUserId: "alice",
      projectId: canonical.id,
      title: "雨夜来客 · 第二版",
      description: "调整后的项目说明",
      textModelId: "text-model-2",
      imageModelId: canonical.models.imageModelId,
      videoModelId: canonical.models.videoModelId,
    })));
    expect(await screen.findByRole("heading", { name: "雨夜来客 · 第二版" })).toBeVisible();
  });

  it("edits segment structure through the native guarded command", async () => {
    const canonical = plannedProject();
    const addedSegment = {
      ...canonical.segments[0]!,
      id: "segment-b",
      title: "新分段",
      synopsis: "请编辑本段剧情与镜头计划",
      detail: null,
    };
    const updateSegmentStructure = vi.fn(async (request: Parameters<StoryStudioPort["updateSegmentStructure"]>[0]) => ({
      ...canonical,
      baseFingerprint: "b".repeat(64),
      segments: request.operation === "add"
        ? [...canonical.segments, addedSegment]
        : canonical.segments,
    }));
    const storyPort = port({
      loadProjects: vi.fn(async () => ({ items: [canonical], nextCursor: null, unreadableCount: 0 })),
      updateSegmentStructure,
    });
    render(<StoryStudioView mediaPort={mediaPort()} ownerUserId="alice" port={storyPort} />);

    fireEvent.click(await screen.findByRole("button", { name: "添加剧情分段" }));
    await waitFor(() => expect(updateSegmentStructure).toHaveBeenCalledWith(expect.objectContaining({
      projectId: canonical.id,
      baseFingerprint: canonical.baseFingerprint,
      operation: "add",
      segmentId: undefined,
      offset: undefined,
    })));
    expect(await screen.findByRole("heading", { name: "新分段" })).toBeVisible();

    fireEvent.click(screen.getByRole("button", { name: "上移分段" }));
    await waitFor(() => expect(updateSegmentStructure).toHaveBeenLastCalledWith(expect.objectContaining({
      operation: "move",
      segmentId: "segment-b",
      offset: -1,
    })));
  });

  it("saves resource prompts through the native confirmation rules", async () => {
    const canonical = plannedProject();
    const updated = {
      ...canonical,
      baseFingerprint: "b".repeat(64),
      props: canonical.props.map((value) => ({ ...value, imagePrompt: "一把带雨滴的黄铜旧钥匙" })),
    };
    const updateResourcePrompt = vi.fn(async () => updated);
    const storyPort = port({
      loadProjects: vi.fn(async () => ({ items: [canonical], nextCursor: null, unreadableCount: 0 })),
      updateResourcePrompt,
    });
    render(<StoryStudioView mediaPort={mediaPort()} ownerUserId="alice" port={storyPort} />);

    fireEvent.click(await screen.findByRole("button", { name: "编辑素材描述" }));
    fireEvent.change(screen.getByLabelText("素材描述"), {
      target: { value: "一把带雨滴的黄铜旧钥匙" },
    });
    fireEvent.click(screen.getByRole("button", { name: "保存素材描述" }));

    await waitFor(() => expect(updateResourcePrompt).toHaveBeenCalledWith(expect.objectContaining({
      projectId: canonical.id,
      baseFingerprint: canonical.baseFingerprint,
      resourceId: "prop-a",
      prompt: "一把带雨滴的黄铜旧钥匙",
    })));
    expect(await screen.findByText("一把带雨滴的黄铜旧钥匙")).toBeVisible();
  });

  it("edits only the authorized segment fields through the native command", async () => {
    const canonical = plannedProject();
    const updated = {
      ...canonical,
      baseFingerprint: "b".repeat(64),
      segments: canonical.segments.map((value) => ({ ...value, title: "钥匙进入画面" })),
    };
    const updateSegment = vi.fn(async () => updated);
    const storyPort = port({
      loadProjects: vi.fn(async () => ({ items: [canonical], nextCursor: null, unreadableCount: 0 })),
      updateSegment,
    });
    render(<StoryStudioView mediaPort={mediaPort()} ownerUserId="alice" port={storyPort} />);

    fireEvent.click(await screen.findByRole("button", { name: "编辑分段" }));
    fireEvent.change(screen.getByLabelText("分段标题"), {
      target: { value: "钥匙进入画面" },
    });
    fireEvent.click(screen.getByRole("button", { name: "保存分段" }));

    await waitFor(() => expect(updateSegment).toHaveBeenCalledWith(expect.objectContaining({
      projectId: canonical.id,
      baseFingerprint: canonical.baseFingerprint,
      segment: expect.objectContaining({
        segmentId: "segment-a",
        title: "钥匙进入画面",
        synopsis: canonical.segments[0]!.synopsis,
        detail: canonical.segments[0]!.detail,
        propIds: ["prop-a"],
        relations: [],
      }),
    })));
    expect(await screen.findByRole("heading", { name: "钥匙进入画面" })).toBeVisible();
  });

  it("loads earlier story projects with the native stable cursor", async () => {
    const latest = project();
    const earlier = {
      ...project(),
      id: "22222222-2222-4222-8222-222222222222",
      title: "更早的剧情",
      createdAtUnixMs: 0,
      updatedAtUnixMs: 0,
    };
    const cursor = { modifiedAtUnixMs: 1, recordId: latest.id };
    const loadProjects = vi.fn(async (request: Parameters<StoryStudioPort["loadProjects"]>[0]) => request.after
      ? { items: [earlier], nextCursor: null, unreadableCount: 1 }
      : { items: [latest], nextCursor: cursor, unreadableCount: 0 });
    const storyPort = port({ loadProjects });
    render(<StoryStudioView mediaPort={mediaPort()} ownerUserId="alice" port={storyPort} />);

    fireEvent.click(await screen.findByRole("button", { name: "加载更早剧情" }));
    await waitFor(() => expect(loadProjects).toHaveBeenLastCalledWith(expect.objectContaining({
      after: cursor,
      limit: 80,
    })));
    expect(await screen.findByRole("button", { name: /更早的剧情/u })).toBeVisible();
    expect(screen.getByText("1 个损坏项目已隔离")).toBeVisible();
  });

  it("selects exact image versions and can stop using a tail frame", async () => {
    const canonical = plannedProject();
    const images = [
      { id: "image-a", mimeType: "image/png" as const, contentToken: null, previewUrl: null },
      { id: "image-b", mimeType: "image/png" as const, contentToken: null, previewUrl: null },
    ];
    canonical.props[0]!.media = { images, confirmedImageId: "image-b", generationAttemptId: null };
    canonical.segments[0]!.lastFrames = { images, confirmedImageId: "image-b", generationAttemptId: null };
    const confirmImage = vi.fn(async () => ({
      ...canonical,
      props: canonical.props.map((value) => ({
        ...value,
        media: { ...value.media, confirmedImageId: "image-a" },
      })),
    }));
    const clearLastFrame = vi.fn(async () => ({
      ...canonical,
      segments: canonical.segments.map((value) => ({
        ...value,
        lastFrames: { ...value.lastFrames, confirmedImageId: null },
      })),
    }));
    const storyPort = port({
      loadProjects: vi.fn(async () => ({ items: [canonical], nextCursor: null, unreadableCount: 0 })),
      confirmImage,
      clearLastFrame,
    });
    render(<StoryStudioView mediaPort={mediaPort()} ownerUserId="alice" port={storyPort} />);

    fireEvent.click(await screen.findByRole("button", { name: "选择图片版本" }));
    fireEvent.click(screen.getByRole("button", { name: "确认使用此图" }));
    await waitFor(() => expect(confirmImage).toHaveBeenCalledWith(expect.objectContaining({
      target: { kind: "resource", resourceId: "prop-a" },
      imageId: "image-a",
    })));

    fireEvent.click(screen.getByRole("button", { name: "取消使用尾帧" }));
    await waitFor(() => expect(clearLastFrame).toHaveBeenCalledWith(expect.objectContaining({
      segmentId: "segment-a",
      baseFingerprint: canonical.baseFingerprint,
    })));
  });

  it("shows archived videos and plays completed segments in story order", async () => {
    const canonical = plannedProject();
    const video = {
      modelName: "MiniMax-H3",
      contentToken: "a".repeat(32),
      previewUrl: "chatos-story://localhost/media/video-a",
    };
    canonical.segments[0]!.video = video;
    canonical.segments[0]!.archivedVideos = [{
      ...video,
      contentToken: "b".repeat(32),
      previewUrl: "chatos-story://localhost/media/video-old",
    }];
    const second = {
      ...canonical.segments[0]!,
      id: "segment-b",
      title: "门缓缓打开",
      video: {
        ...video,
        contentToken: "c".repeat(32),
        previewUrl: "chatos-story://localhost/media/video-b",
      },
      archivedVideos: [],
    };
    canonical.segments.push(second);
    const storyPort = port({
      loadProjects: vi.fn(async () => ({ items: [canonical], nextCursor: null, unreadableCount: 0 })),
    });
    render(<StoryStudioView mediaPort={mediaPort()} ownerUserId="alice" port={storyPort} />);

    expect(await screen.findByText("历史成片（1）")).toBeVisible();
    fireEvent.click(screen.getByRole("button", { name: "连续播放" }));
    expect(screen.getByRole("heading", { name: "连续播放剧情" })).toBeVisible();
    expect(screen.getByText("1 / 2 个已完成分段")).toBeVisible();
    fireEvent.click(screen.getByRole("button", { name: "下一段" }));
    expect(screen.getByText("02 · 门缓缓打开")).toBeVisible();
    expect(screen.getByText("2 / 2 个已完成分段")).toBeVisible();
  });

  it("keeps canonical narrative, direction, profiles, and relations visible after planning", async () => {
    const canonical = { ...plannedProject(), summary: "陌生人在雨夜带着钥匙来到门前。" };
    const storyPort = port({
      loadProjects: vi.fn(async () => ({ items: [canonical], nextCursor: null, unreadableCount: 0 })),
    });
    render(<StoryStudioView mediaPort={mediaPort()} ownerUserId="alice" port={storyPort} />);

    fireEvent.click(await screen.findByRole("button", { name: "剧情资料" }));
    expect(screen.getByRole("heading", { name: "剧情资料" })).toBeVisible();
    expect(screen.getByText("陌生人在雨夜带着钥匙来到门前。")).toBeVisible();
    expect(screen.getAllByText(canonical.source).some((value) => value.tagName === "PRE")).toBe(true);

    fireEvent.click(screen.getByRole("button", { name: "视觉基调" }));
    expect(screen.getByText(canonical.style)).toBeVisible();
    expect(screen.getByText("16:9")).toBeVisible();

    fireEvent.click(screen.getByRole("button", { name: "角色画像" }));
    expect(screen.getByText("道具")).toBeVisible();

    fireEvent.click(screen.getByRole("button", { name: "关系图谱" }));
    expect(screen.getByText("道具")).toBeVisible();
    expect(screen.getAllByText("钥匙").some((value) => value.tagName === "DD")).toBe(true);
  });

});
