import { cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { useMediaStudioStore } from "../application/mediaStudioStore";
import { useMediaWorkflowStore } from "../application/mediaWorkflowStore";
import { newMediaWorkflow } from "../domain/mediaWorkflow";
import type {
  MediaStudioHistoryItem,
  MediaStudioModel,
} from "../domain/mediaStudio";
import type { MediaStudioPort } from "../ports/MediaStudioPort";
import { MediaStudioView } from "./MediaStudioView";
import { ImageWorkspace } from "./ImageWorkspace";
import { VideoWorkspace } from "./VideoWorkspace";

const SESSION_ID = "11111111-1111-4111-8111-111111111111";
const RECORD_ID = "22222222-2222-4222-8222-222222222222";
const GENERATED_ID = "33333333-3333-4333-8333-333333333333";
const CONTENT_TOKEN = "a".repeat(32);
const REFERENCE_ID = `reference_${"b".repeat(32)}`;

beforeEach(() => useMediaStudioStore.getState().reset(port()));
afterEach(cleanup);

describe("MediaStudioView", () => {
  it("keeps the legacy image workspace generation contract", async () => {
    const adapter = port({
      loadImageHistory: vi.fn(async () => ({ items: [], nextCursor: null, unreadableCount: 0 })),
      generateImage: vi.fn(async () => ({
        status: "saved" as const,
        item: historyItem(GENERATED_ID, "极简产品广告海报"),
      })),
    });
    await useMediaStudioStore.getState().activate(adapter, "alice");
    render(<ImageWorkspace onChooseHistory={vi.fn()} onPreview={vi.fn()} onUseForVideo={vi.fn()} port={adapter} />);

    expect(await screen.findByRole("heading", { name: "创作画布" })).toBeVisible();
    fireEvent.click(screen.getByRole("button", { name: "产品海报" }));
    expect(screen.getByRole("textbox", { name: "提示词" }))
      .toHaveValue("极简产品广告海报，干净背景，工作室灯光，高级材质与留白");

    fireEvent.click(screen.getByRole("button", { name: "生成图片" }));
    await waitFor(() => expect(adapter.generateImage).toHaveBeenCalledWith({
      ownerUserId: "alice",
      request: expect.objectContaining({
        modelConfigId: "image-model",
        prompt: expect.stringContaining("极简产品广告海报"),
        size: "1024x1024",
        count: 1,
        referenceImageIds: [],
      }),
    }));
    expect(await screen.findByText("已完成")).toBeVisible();
  });

  it("matches the three macOS creation sections and opens workflows by default", async () => {
    const adapter = port();
    render(<MediaStudioView ownerUserId="alice" port={adapter} />);

    const sections = within(screen.getByRole("group", { name: "创作类型" }));
    expect(sections.getAllByRole("button").map((button) => button.textContent?.slice(1)))
      .toEqual(["工作流", "剧情模式", "记录"]);
    expect(sections.getByRole("button", { name: "工作流" })).toHaveAttribute("aria-pressed", "true");
    expect(sections.queryByRole("button", { name: "图片" })).not.toBeInTheDocument();
    expect(sections.queryByRole("button", { name: "视频" })).not.toBeInTheDocument();
    expect(screen.getByText("可配置的文本、图片与视频生成流程")).toBeVisible();
    expect(await screen.findByText("还没有工作流")).toBeVisible();
    expect(adapter.listWorkflows).toHaveBeenCalledWith("alice");
    expect(screen.queryByRole("heading", { name: "创作画布" })).not.toBeInTheDocument();
  });

  it("distinguishes a workflow load failure from an empty list and retries without reentering", async () => {
    const workflow = { ...newMediaWorkflow("image-model"), name: "已恢复的工作流" };
    const listWorkflows = vi.fn<MediaStudioPort["listWorkflows"]>()
      .mockRejectedValueOnce(new Error("无法读取工作流目录。"))
      .mockResolvedValueOnce([workflow]);
    const adapter = port({ listWorkflows });
    render(<MediaStudioView ownerUserId="alice" port={adapter} />);

    expect(await screen.findByRole("alert")).toHaveTextContent("工作流未能加载");
    expect(screen.queryByText("还没有工作流")).not.toBeInTheDocument();
    fireEvent.click(screen.getByRole("button", { name: "重试" }));
    expect(await screen.findByRole("button", { name: /已恢复的工作流/ })).toBeVisible();
    expect(screen.queryByRole("alert")).not.toBeInTheDocument();
    expect(listWorkflows).toHaveBeenCalledTimes(2);
  });

  it("hands a saved image directly to the video workspace like macOS", async () => {
    const item = historyItem(RECORD_ID, "quiet lake");
    const adapter = port({
      loadImageHistory: vi.fn(async () => ({ items: [item], nextCursor: null, unreadableCount: 0 })),
      stageHistoryReferences: vi.fn(async () => ({
        references: [{
          id: REFERENCE_ID,
          name: "generated.png",
          mimeType: "image/png" as const,
          byteSize: 1_024,
          previewUrl: null,
        }],
        errors: [],
      })),
    });
    render(<MediaStudioView ownerUserId="alice" port={adapter} />);

    fireEvent.click(screen.getByRole("button", { name: "记录" }));
    fireEvent.click(await screen.findByRole("button", { name: "▧ 用作视频首帧" }));

    expect(await screen.findByRole("heading", { name: "视频画布" })).toBeVisible();
    await waitFor(() => expect(adapter.stageHistoryReferences).toHaveBeenCalledWith({
      ownerUserId: "alice",
      presentationId: expect.any(String),
      assets: [{ recordId: RECORD_ID, contentToken: CONTENT_TOKEN }],
    }));
    expect(await screen.findByText("generated.png")).toBeVisible();
    expect(screen.queryByRole("button", { name: "视频" })).not.toBeInTheDocument();
    fireEvent.click(screen.getByRole("button", { name: "工作流" }));
    expect(await screen.findByRole("heading", { name: "工作流" })).toBeVisible();
  });

  it("previews multiple images with navigation and zoom before video handoff", async () => {
    const item = historyItem(RECORD_ID, "quiet lake");
    const secondToken = "e".repeat(32);
    item.images.push({
      ...item.images[0]!,
      id: `asset-${GENERATED_ID}`,
      contentToken: secondToken,
      previewUrl: `http://chatos-media.localhost/${SESSION_ID}/${RECORD_ID}/${secondToken}`,
    });
    const adapter = port({
      loadImageHistory: vi.fn(async () => ({ items: [item], nextCursor: null, unreadableCount: 0 })),
      stageHistoryReferences: vi.fn(async () => ({
        references: [{
          id: REFERENCE_ID,
          name: "second.png",
          mimeType: "image/png" as const,
          byteSize: 2_048,
          previewUrl: null,
        }],
        errors: [],
      })),
    });
    render(<MediaStudioView ownerUserId="alice" port={adapter} />);

    fireEvent.click(screen.getByRole("button", { name: "记录" }));
    fireEvent.click(await screen.findByRole("button", { name: "预览 quiet lake 1" }));
    const dialog = screen.getByRole("dialog", { name: "图片预览" });
    expect(dialog).toHaveTextContent("1 / 2");
    fireEvent.click(screen.getByRole("button", { name: "下一张图片" }));
    expect(dialog).toHaveTextContent("2 / 2");
    expect(dialog.querySelector(".media-preview__viewport img")).toHaveAttribute("alt", "quiet lake 2");
    fireEvent.click(screen.getByRole("button", { name: "放大图片" }));
    expect(dialog).toHaveTextContent("125%");
    fireEvent.click(screen.getByRole("button", { name: "适应窗口" }));
    expect(dialog).toHaveTextContent("适应");
    fireEvent.click(within(dialog).getByRole("button", { name: "▧ 用作视频首帧" }));

    expect(await screen.findByRole("heading", { name: "视频画布" })).toBeVisible();
    await waitFor(() => expect(adapter.stageHistoryReferences).toHaveBeenCalledWith({
      ownerUserId: "alice",
      presentationId: expect.any(String),
      assets: [{ recordId: RECORD_ID, contentToken: secondToken }],
    }));
  });

  it("keeps non-persisted generated media visible and discards the page on unmount", async () => {
    const adapter = port({
      generateImage: vi.fn(async ({ request }) => ({
        status: "generatedWithoutPersistence" as const,
        result: {
          id: "transient-1",
          modelConfigId: request.modelConfigId,
          modelName: "gpt-image-1",
          createdAtUnixMs: 300,
          images: [{
            id: "asset-transient",
            mimeType: "image/png" as const,
            base64Data: "aW1hZ2U=",
            url: null,
            revisedPrompt: null,
          }],
          clientRequestId: request.clientRequestId,
        },
        persistenceErrorMessage: "disk full",
      })),
    });
    await useMediaStudioStore.getState().activate(adapter, "alice");
    const rendered = render(<ImageWorkspace onChooseHistory={vi.fn()} onPreview={vi.fn()} onUseForVideo={vi.fn()} port={adapter} />);
    await screen.findByRole("heading", { name: "创作画布" });
    fireEvent.change(screen.getByRole("textbox", { name: "提示词" }), { target: { value: "Poster" } });
    fireEvent.click(screen.getByRole("button", { name: "生成图片" }));

    expect(await screen.findByText(/disk full/)).toBeVisible();
    expect(screen.getByText("仅保留在当前页面，尚未写入本机创作记录")).toBeVisible();
    expect(screen.getByRole("button", { name: "▧ 用作视频首帧" })).toBeDisabled();
    const presentationId = useMediaStudioStore.getState().presentationId;
    rendered.unmount();
    useMediaStudioStore.getState().deactivate(adapter);
    await waitFor(() => expect(adapter.discardPresentation).toHaveBeenCalledWith({
      ownerUserId: "alice",
      presentationId,
    }));
  });

  it("recreates the macOS video workspace and submits only frozen typed inputs", async () => {
    const video = videoHistoryItem();
    const adapter = port({
      listModels: vi.fn(async () => [model(), videoModel()]),
      pickVideoReferenceAudio: vi.fn(async () => ({
        id: `video_audio_${"c".repeat(32)}`,
        name: "reference.m4a",
        mimeType: "audio/mp4" as const,
        byteSize: 4_096,
      })),
      startVideoGeneration: vi.fn(async ({ request }) => ({
        jobId: "44444444-4444-4444-8444-444444444444",
        clientRequestId: request.clientRequestId,
        status: "completed" as const,
        percent: 100,
        providerJobId: "provider-job",
        result: video,
        errorMessage: null,
        terminal: true,
        revision: 2,
      })),
    });
    await useMediaStudioStore.getState().activate(adapter, "alice");
    render(<VideoWorkspace onChooseHistory={vi.fn()} port={adapter} />);
    expect(screen.getByRole("heading", { name: "视频画布" })).toBeVisible();
    expect(screen.getByRole("complementary", { name: "视频设置" })).toHaveClass("media-studio-card", "media-settings");

    fireEvent.click(screen.getByRole("button", { name: /添加参考音频/ }));
    expect(await screen.findByText("reference.m4a")).toBeVisible();
    fireEvent.change(screen.getByRole("textbox", { name: "视频提示词" }), {
      target: { value: "Cinematic clouds moving over a lake" },
    });
    fireEvent.change(screen.getByRole("combobox", { name: "视频分辨率" }), {
      target: { value: "2K" },
    });
    fireEvent.change(screen.getByRole("combobox", { name: "视频时长" }), {
      target: { value: "8" },
    });
    fireEvent.click(screen.getByRole("button", { name: "生成视频" }));

    await waitFor(() => expect(adapter.startVideoGeneration).toHaveBeenCalledWith({
      ownerUserId: "alice",
      request: expect.objectContaining({
        modelConfigId: "video-model",
        prompt: "Cinematic clouds moving over a lake",
        size: "2K",
        seconds: 8,
        ratio: "16:9",
        inputImageId: null,
        referenceAudioId: `video_audio_${"c".repeat(32)}`,
      }),
    }));
    expect(await screen.findByText("MiniMax-H3 · 已保存到本机")).toBeVisible();
    expect(document.querySelector("video")).toHaveAttribute("src", video.previewUrl);
  });

  it("shows live workflow node state and previews the persisted node result", async () => {
    const item = historyItem(GENERATED_ID, "workflow image");
    let savedWorkflow: Parameters<MediaStudioPort["saveWorkflow"]>[1] | undefined;
    let listener: Parameters<MediaStudioPort["watchWorkflowRun"]>[1] | undefined;
    const adapter = port({
      saveWorkflow: vi.fn(async (_owner, workflow) => {
        savedWorkflow = workflow;
        return true;
      }),
      watchWorkflowRun: vi.fn(async (_scope, value) => {
        listener = value;
        return () => undefined;
      }),
      runWorkflow: vi.fn(async (scope) => {
        const nodeId = savedWorkflow!.nodes[0]!.id;
        listener?.({ ...scope, nodeId, phase: "running", progress: null, result: null, errorMessage: null });
        const result = { type: "images" as const, item };
        listener?.({ ...scope, nodeId, phase: "completed", progress: null, result, errorMessage: null });
        return {
          workflowId: scope.workflowId,
          clientRequestId: scope.clientRequestId,
          status: "completed" as const,
          finalText: "",
          imageRecordIds: [item.id],
          videoRecordIds: [],
          nodeResults: [{ nodeId, result }],
          errorMessage: null,
        };
      }),
    });
    render(<MediaStudioView ownerUserId="alice" port={adapter} />);

    const create = await screen.findByRole("button", { name: "＋ 新建工作流" });
    await waitFor(() => expect(create).toBeEnabled());
    fireEvent.click(create);
    fireEvent.change(screen.getByRole("textbox", { name: "图片节点提示词" }), {
      target: { value: "draw a workflow image" },
    });
    fireEvent.click(screen.getByRole("button", { name: "运行" }));

    expect(await screen.findByLabelText("节点运行成功")).toBeVisible();
    expect(screen.getByRole("img", { name: "工作流节点生成图片 1" }))
      .toHaveAttribute("src", item.images[0]!.previewUrl);
    fireEvent.click(screen.getByRole("button", { name: /记录/ }));
    expect(await screen.findByText("workflow image")).toBeVisible();
  });

  it("uses only compatible defaults and choices for every workflow node kind", async () => {
    const adapter = port({
      listModels: vi.fn(async () => [model(), textModel(), videoModel()]),
    });
    render(<MediaStudioView ownerUserId="alice" port={adapter} />);

    const create = await screen.findByRole("button", { name: "＋ 新建工作流" });
    await waitFor(() => expect(create).toBeEnabled());
    fireEvent.click(create);
    expect(screen.getByRole("combobox", { name: "图片节点模型" })).toHaveValue("image-model");

    fireEvent.click(screen.getByRole("button", { name: "＋ 文本" }));
    fireEvent.click(screen.getByRole("button", { name: "＋ 视频" }));

    const textSelect = screen.getByRole("combobox", { name: "文本节点模型" });
    const videoSelect = screen.getByRole("combobox", { name: "视频节点模型" });
    expect(textSelect).toHaveValue("text-model");
    expect([...textSelect.querySelectorAll("option")].map((option) => option.value))
      .toEqual(["", "text-model"]);
    expect(videoSelect).toHaveValue("video-model");
    expect([...videoSelect.querySelectorAll("option")].map((option) => option.value))
      .toEqual(["", "video-model"]);
    expect(screen.getByRole("combobox", { name: "图片节点尺寸" })).toHaveValue("1024x1024");
    expect(screen.getByRole("combobox", { name: "视频节点尺寸" })).toHaveValue("768P");
    expect(screen.getByRole("combobox", { name: "视频节点比例" })).toHaveValue("16:9");
    expect(screen.getByRole("combobox", { name: "视频节点时长" })).toHaveValue("4");

    fireEvent.change(screen.getByRole("combobox", { name: "图片节点尺寸" }), { target: { value: "1536x1024" } });
    fireEvent.change(screen.getByRole("combobox", { name: "视频节点尺寸" }), { target: { value: "2K" } });
    fireEvent.change(screen.getByRole("combobox", { name: "视频节点比例" }), { target: { value: "9:16" } });
    fireEvent.change(screen.getByRole("combobox", { name: "视频节点时长" }), { target: { value: "15" } });
    expect(useMediaWorkflowStore.getState().draft?.nodes[0]).toMatchObject({ imageSize: "1536x1024" });
    expect(useMediaWorkflowStore.getState().draft?.nodes.at(-1)).toMatchObject({
      videoSize: "2K",
      videoRatio: "9:16",
      videoSeconds: 15,
    });
  });
});

function port(overrides: Partial<MediaStudioPort> = {}): MediaStudioPort {
  return {
    listWorkflows: vi.fn(async () => []),
    saveWorkflow: vi.fn(async () => true),
    deleteWorkflow: vi.fn(async () => undefined),
    watchWorkflowRun: vi.fn(async () => () => undefined),
    runWorkflow: vi.fn(async ({ workflowId, clientRequestId }) => ({
      workflowId,
      clientRequestId,
      status: "completed" as const,
      finalText: "",
      imageRecordIds: [],
      videoRecordIds: [],
      nodeResults: [],
      errorMessage: null,
    })),
    listModels: vi.fn(async () => [model()]),
    loadImageHistory: vi.fn(async () => ({ items: [], nextCursor: null, unreadableCount: 0 })),
    loadVideoHistory: vi.fn(async () => ({ items: [], nextCursor: null, unreadableCount: 0 })),
    pickReferenceImages: vi.fn(async () => ({ references: [], errors: [] })),
    stageHistoryReferences: vi.fn(async () => ({ references: [], errors: [] })),
    discardReferenceImages: vi.fn(async () => undefined),
    pickVideoReferenceAudio: vi.fn(async () => null),
    discardVideoReferenceAudio: vi.fn(async () => undefined),
    discardPresentation: vi.fn(async () => undefined),
    generateImage: vi.fn(async () => ({
      status: "saved" as const,
      item: historyItem(GENERATED_ID, "generated"),
    })),
    recoverVideoGeneration: vi.fn(async () => null),
    startVideoGeneration: vi.fn(async ({ request }) => ({
      jobId: "44444444-4444-4444-8444-444444444444",
      clientRequestId: request.clientRequestId,
      status: "queued" as const,
      percent: null,
      providerJobId: "provider-job",
      result: null,
      errorMessage: null,
      terminal: false,
      revision: 1,
    })),
    pollVideoGeneration: vi.fn(async () => ({
      jobId: "44444444-4444-4444-8444-444444444444",
      clientRequestId: "request",
      status: "queued" as const,
      percent: null,
      providerJobId: "provider-job",
      result: null,
      errorMessage: null,
      terminal: false,
      revision: 2,
    })),
    cancelVideoGeneration: vi.fn(async () => undefined),
    ...overrides,
  };
}

function model(): MediaStudioModel {
  return {
    id: "image-model",
    name: "Image Model",
    provider: "openai-compatible",
    modelName: "gpt-image-1",
    workload: "image",
    enabled: true,
    taskEnabled: true,
    hasApiKey: true,
    supportsImageInput: true,
  };
}

function videoModel(): MediaStudioModel {
  return {
    id: "video-model",
    name: "MiniMax Video",
    provider: "openai-compatible",
    modelName: "MiniMax-H3",
    workload: "video",
    enabled: true,
    taskEnabled: false,
    hasApiKey: true,
    supportsImageInput: true,
  };
}

function textModel(): MediaStudioModel {
  return {
    id: "text-model",
    name: "Text Model",
    provider: "openai-compatible",
    modelName: "gpt-6.1-sol",
    workload: "chat",
    enabled: true,
    taskEnabled: true,
    hasApiKey: true,
    supportsImageInput: true,
  };
}

function historyItem(id: string, prompt: string): MediaStudioHistoryItem {
  return {
    id,
    prompt,
    modelName: "gpt-image-1",
    createdAtUnixMs: 200,
    images: [{
      id: `asset-${id}`,
      mimeType: "image/png",
      contentToken: CONTENT_TOKEN,
      revisedPrompt: null,
      previewUrl: `http://chatos-media.localhost/${SESSION_ID}/${id}/${CONTENT_TOKEN}`,
    }],
  };
}

function videoHistoryItem() {
  return {
    id: "55555555-5555-4555-8555-555555555555",
    prompt: "Cinematic clouds moving over a lake",
    modelName: "MiniMax-H3",
    createdAtUnixMs: 300,
    mimeType: "video/mp4" as const,
    contentToken: "d".repeat(32),
    previewUrl: `http://chatos-media.localhost/${SESSION_ID}/55555555-5555-4555-8555-555555555555/${"d".repeat(32)}`,
  };
}
