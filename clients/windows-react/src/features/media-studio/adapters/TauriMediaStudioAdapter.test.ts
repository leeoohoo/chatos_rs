import { invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { newMediaWorkflow, type MediaWorkflow } from "../domain/mediaWorkflow";
import { TauriMediaStudioAdapter } from "./TauriMediaStudioAdapter";

vi.mock("@tauri-apps/api/core", () => ({ invoke: vi.fn() }));
vi.mock("@tauri-apps/api/event", () => ({ listen: vi.fn() }));

const OWNER_ID = "alice";
const SESSION_ID = "11111111-1111-4111-8111-111111111111";
const RECORD_ID = "22222222-2222-4222-8222-222222222222";
const PRESENTATION_ID = "33333333-3333-4333-8333-333333333333";
const REFERENCE_TOKEN = "44444444-4444-4444-8444-444444444444";
const CONTENT_TOKEN = "a".repeat(32);
const REFERENCE_ID = `reference_${"b".repeat(32)}`;

describe("TauriMediaStudioAdapter", () => {
  beforeEach(() => {
    vi.mocked(invoke).mockReset();
    vi.mocked(listen).mockReset();
  });

  it("parses the model catalog and rejects native secrets", async () => {
    const model = {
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
    vi.mocked(invoke).mockResolvedValueOnce([model]);
    await expect(new TauriMediaStudioAdapter().listModels(OWNER_ID)).resolves.toEqual([model]);
    expect(invoke).toHaveBeenCalledWith("list_media_studio_models", { ownerUserId: OWNER_ID });

    vi.mocked(invoke).mockResolvedValueOnce([{ ...model, apiKey: "secret" }]);
    await expect(new TauriMediaStudioAdapter().listModels(OWNER_ID)).rejects.toThrow();
  });

  it("keeps workflow persistence behind strict typed commands", async () => {
    const workflow: MediaWorkflow = {
      id: "55555555-5555-4555-8555-555555555555",
      name: "workflow",
      inputPrompt: "input",
      inputImages: [],
      nodes: [{
        id: "66666666-6666-4666-8666-666666666666",
        kind: "image" as const,
        modelConfigId: "image-model",
        prompt: "draw",
        referenceImages: [],
        imageSize: "1024x1024",
        videoSize: "768P",
        videoRatio: "16:9",
        videoSeconds: 4,
      }],
      createdAtUnixMs: 1,
      updatedAtUnixMs: 2,
    };
    vi.mocked(invoke).mockResolvedValueOnce([workflow]);
    const adapter = new TauriMediaStudioAdapter();
    await expect(adapter.listWorkflows(OWNER_ID)).resolves.toEqual([workflow]);
    expect(invoke).toHaveBeenCalledWith("list_media_studio_workflows", { ownerUserId: OWNER_ID });
    vi.mocked(invoke).mockResolvedValueOnce(true);
    await expect(adapter.saveWorkflow(OWNER_ID, workflow)).resolves.toBe(true);
    expect(invoke).toHaveBeenLastCalledWith("save_media_studio_workflow", {
      ownerUserId: OWNER_ID,
      workflow,
    });
    await adapter.deleteWorkflow(OWNER_ID, workflow.id);
    expect(invoke).toHaveBeenLastCalledWith("delete_media_studio_workflow", {
      input: { ownerUserId: OWNER_ID, workflowId: workflow.id },
    });
  });

  it("runs a workflow through the typed native envelope", async () => {
    const result = {
      workflowId: "55555555-5555-4555-8555-555555555555",
      clientRequestId: "request-1",
      status: "completed" as const,
      finalText: "done",
      imageRecordIds: [],
      videoRecordIds: [],
      nodeResults: [],
      errorMessage: null,
    };
    vi.mocked(invoke).mockResolvedValueOnce(result);
    await expect(new TauriMediaStudioAdapter().runWorkflow({
      ownerUserId: OWNER_ID,
      workflowId: result.workflowId,
      clientRequestId: result.clientRequestId,
    })).resolves.toEqual(result);
    expect(invoke).toHaveBeenCalledWith("run_media_studio_workflow", {
      request: {
        ownerUserId: OWNER_ID,
        workflowId: result.workflowId,
        clientRequestId: result.clientRequestId,
      },
    });
  });

  it("recovers the mixed legacy list from the reported videoSize error", async () => {
    const current = newMediaWorkflow("video-model", "video");
    const text = newMediaWorkflow("text-model", "text");
    const image = newMediaWorkflow("image-model", "image");
    vi.mocked(invoke).mockResolvedValueOnce([
      current,
      { ...text, nodes: [{ ...text.nodes[0]!, videoSize: "1280x720" }] },
      { ...image, nodes: [{ ...image.nodes[0]!, videoSize: "1280x720" }] },
    ]);

    await expect(new TauriMediaStudioAdapter().listWorkflows(OWNER_ID))
      .resolves.toEqual([current, text, image]);
    expect(invoke).toHaveBeenCalledTimes(1);
  });

  it("reports incompatible persisted data without displaying raw schema errors or accepting it on save", async () => {
    const workflow = newMediaWorkflow("image-model");
    const incompatible = { ...workflow, nodes: [{ ...workflow.nodes[0]!, videoSize: "640x360" }] };
    const adapter = new TauriMediaStudioAdapter();
    vi.mocked(invoke).mockResolvedValueOnce([incompatible]);

    await expect(adapter.listWorkflows(OWNER_ID)).rejects.toThrow("原有文件已保留");
    await expect(adapter.saveWorkflow(OWNER_ID, incompatible as MediaWorkflow)).rejects.toThrow();
    expect(invoke).toHaveBeenCalledTimes(1);
  });

  it("filters workflow node events to the exact owner and run", async () => {
    const workflowId = "55555555-5555-4555-8555-555555555555";
    const nodeId = "66666666-6666-4666-8666-666666666666";
    const clientRequestId = "request-1";
    const listener = vi.fn();
    vi.mocked(listen).mockImplementationOnce(async (_name, callback) => {
      callback({ payload: {
        ownerUserId: "bob",
        workflowId,
        clientRequestId,
        nodeId,
        phase: "running",
        progress: null,
        result: null,
        errorMessage: null,
      } } as never);
      callback({ payload: {
        ownerUserId: OWNER_ID,
        workflowId,
        clientRequestId,
        nodeId,
        phase: "completed",
        progress: null,
        result: { type: "text", text: "done" },
        errorMessage: null,
      } } as never);
      return () => undefined;
    });

    await new TauriMediaStudioAdapter().watchWorkflowRun(
      { ownerUserId: OWNER_ID, workflowId, clientRequestId },
      listener,
    );
    expect(listen).toHaveBeenCalledWith("media-workflow-run", expect.any(Function));
    expect(listener).toHaveBeenCalledTimes(1);
    expect(listener).toHaveBeenCalledWith(expect.objectContaining({ phase: "completed" }));
  });

  it("loads a bounded page with explicit nullable native arguments", async () => {
    vi.mocked(invoke).mockResolvedValue(historyPage());
    await new TauriMediaStudioAdapter().loadImageHistory({ ownerUserId: OWNER_ID });
    expect(invoke).toHaveBeenCalledWith("load_media_studio_image_history", {
      ownerUserId: OWNER_ID,
      after: null,
      limit: null,
    });
  });

  it("loads video history through the dedicated native command", async () => {
    vi.mocked(invoke).mockResolvedValue(videoHistoryPage());
    await new TauriMediaStudioAdapter().loadVideoHistory({ ownerUserId: OWNER_ID, limit: 10 });
    expect(invoke).toHaveBeenCalledWith("load_media_studio_video_history", {
      ownerUserId: OWNER_ID,
      after: null,
      limit: 10,
    });
  });

  it("passes only opaque history identities into the reference vault", async () => {
    vi.mocked(invoke).mockResolvedValue(referenceImport());
    const request = {
      ownerUserId: OWNER_ID,
      presentationId: PRESENTATION_ID,
      assets: [{ recordId: RECORD_ID, contentToken: CONTENT_TOKEN }],
    };
    await new TauriMediaStudioAdapter().stageHistoryReferences(request);
    expect(invoke).toHaveBeenCalledWith("stage_media_studio_history_references", { input: request });
  });

  it("rejects a reference preview bound to a different presentation", async () => {
    vi.mocked(invoke).mockResolvedValue({
      ...referenceImport(),
      references: [{
        ...referenceImport().references[0],
        previewUrl: `http://chatos-media.localhost/${SESSION_ID}/reference/${RECORD_ID}/${REFERENCE_TOKEN}`,
      }],
    });
    await expect(new TauriMediaStudioAdapter().pickReferenceImages({
      ownerUserId: OWNER_ID,
      presentationId: PRESENTATION_ID,
    })).rejects.toThrow("当前图片创作页面不匹配");
  });

  it("freezes the generation envelope and verifies non-persisted request identity", async () => {
    vi.mocked(invoke).mockResolvedValue(generatedWithoutPersistence());
    const request = generationRequest();
    await new TauriMediaStudioAdapter().generateImage({ ownerUserId: OWNER_ID, request });
    expect(invoke).toHaveBeenCalledWith("generate_media_studio_image", {
      ownerUserId: OWNER_ID,
      request,
    });

    vi.mocked(invoke).mockResolvedValue({
      ...generatedWithoutPersistence(),
      result: { ...generatedWithoutPersistence().result, clientRequestId: "request-2" },
    });
    await expect(new TauriMediaStudioAdapter().generateImage({ ownerUserId: OWNER_ID, request }))
      .rejects.toThrow("当前请求不匹配");
  });

  it("uses typed inputs for reference and presentation cleanup", async () => {
    vi.mocked(invoke).mockResolvedValue(undefined);
    const adapter = new TauriMediaStudioAdapter();
    await adapter.discardReferenceImages({
      ownerUserId: OWNER_ID,
      presentationId: PRESENTATION_ID,
      referenceIds: [REFERENCE_ID],
    });
    await adapter.discardPresentation({ ownerUserId: OWNER_ID, presentationId: PRESENTATION_ID });
    expect(invoke).toHaveBeenNthCalledWith(1, "discard_media_studio_reference_images", {
      input: {
        ownerUserId: OWNER_ID,
        presentationId: PRESENTATION_ID,
        referenceIds: [REFERENCE_ID],
      },
    });
    expect(invoke).toHaveBeenNthCalledWith(2, "discard_media_studio_presentation", {
      input: { ownerUserId: OWNER_ID, presentationId: PRESENTATION_ID },
    });
  });

  it("maps opaque video audio and job commands without exposing native paths", async () => {
    const adapter = new TauriMediaStudioAdapter();
    const audio = {
      id: `video_audio_${"c".repeat(32)}`,
      name: "reference.wav",
      mimeType: "audio/wav",
      byteSize: 2_048,
    };
    vi.mocked(invoke).mockResolvedValueOnce(audio);
    await expect(adapter.pickVideoReferenceAudio({
      ownerUserId: OWNER_ID,
      presentationId: PRESENTATION_ID,
    })).resolves.toEqual(audio);
    expect(invoke).toHaveBeenLastCalledWith("pick_media_studio_video_reference_audio", {
      input: { ownerUserId: OWNER_ID, presentationId: PRESENTATION_ID },
    });

    vi.mocked(invoke).mockResolvedValueOnce(videoJobSnapshot());
    const request = videoGenerationRequest();
    await adapter.startVideoGeneration({ ownerUserId: OWNER_ID, request });
    expect(invoke).toHaveBeenLastCalledWith("start_media_studio_video_generation", {
      ownerUserId: OWNER_ID,
      request,
    });

    vi.mocked(invoke).mockResolvedValueOnce(videoJobSnapshot());
    await adapter.pollVideoGeneration({
      ownerUserId: OWNER_ID,
      presentationId: PRESENTATION_ID,
      jobId: videoJobSnapshot().jobId,
      clientRequestId: "video-request-1",
    });
    expect(invoke).toHaveBeenLastCalledWith("poll_media_studio_video_generation", {
      input: {
        ownerUserId: OWNER_ID,
        presentationId: PRESENTATION_ID,
        jobId: videoJobSnapshot().jobId,
      },
    });
  });

  it("rejects mismatched video request and job identities", async () => {
    const adapter = new TauriMediaStudioAdapter();
    vi.mocked(invoke).mockResolvedValueOnce({ ...videoJobSnapshot(), clientRequestId: "other" });
    await expect(adapter.startVideoGeneration({
      ownerUserId: OWNER_ID,
      request: videoGenerationRequest(),
    })).rejects.toThrow("当前请求不匹配");

    vi.mocked(invoke).mockResolvedValueOnce({
      ...videoJobSnapshot(),
      jobId: "66666666-6666-4666-8666-666666666666",
    });
    await expect(adapter.pollVideoGeneration({
      ownerUserId: OWNER_ID,
      presentationId: PRESENTATION_ID,
      jobId: videoJobSnapshot().jobId,
      clientRequestId: "video-request-1",
    })).rejects.toThrow("当前任务不匹配");
  });
});

function historyPage() {
  return {
    items: [{
      id: RECORD_ID,
      prompt: "A quiet lake",
      modelName: "gpt-image-1",
      createdAtUnixMs: 1_700_000_000_000,
      images: [{
        id: "generated-image-1",
        mimeType: "image/png",
        contentToken: CONTENT_TOKEN,
        revisedPrompt: null,
        previewUrl: `http://chatos-media.localhost/${SESSION_ID}/${RECORD_ID}/${CONTENT_TOKEN}`,
      }],
    }],
    nextCursor: null,
    unreadableCount: 0,
  };
}

function referenceImport() {
  return {
    references: [{
      id: REFERENCE_ID,
      name: "reference.png",
      mimeType: "image/png",
      byteSize: 1_024,
      previewUrl: `http://chatos-media.localhost/${SESSION_ID}/reference/${PRESENTATION_ID}/${REFERENCE_TOKEN}`,
    }],
    errors: [],
  };
}

function generationRequest() {
  return {
    presentationId: PRESENTATION_ID,
    modelConfigId: "image-model",
    prompt: "A quiet lake",
    size: "1024x1024",
    count: 1,
    referenceImageIds: [REFERENCE_ID],
    clientRequestId: "request-1",
  };
}

function generatedWithoutPersistence() {
  return {
    status: "generatedWithoutPersistence",
    result: {
      id: "generation-1",
      modelConfigId: "image-model",
      modelName: "gpt-image-1",
      createdAtUnixMs: 1_700_000_000_000,
      images: [{
        id: "generated-image-1",
        mimeType: "image/png",
        base64Data: "aW1hZ2U=",
        url: null,
        revisedPrompt: null,
      }],
      clientRequestId: "request-1",
    },
    persistenceErrorMessage: "图片已生成，但未能保存到历史记录。",
  };
}

function videoHistoryPage() {
  return {
    items: [{
      id: RECORD_ID,
      prompt: "A cinematic lake",
      modelName: "MiniMax-H3",
      createdAtUnixMs: 1_700_000_000_000,
      mimeType: "video/mp4",
      contentToken: CONTENT_TOKEN,
      previewUrl: `http://chatos-media.localhost/${SESSION_ID}/${RECORD_ID}/${CONTENT_TOKEN}`,
    }],
    nextCursor: null,
    unreadableCount: 0,
  };
}

function videoGenerationRequest() {
  return {
    presentationId: PRESENTATION_ID,
    modelConfigId: "video-model",
    prompt: "A cinematic lake",
    size: "768P" as const,
    seconds: 6,
    ratio: "16:9" as const,
    inputImageId: REFERENCE_ID,
    referenceAudioId: `video_audio_${"c".repeat(32)}`,
    clientRequestId: "video-request-1",
  };
}

function videoJobSnapshot() {
  return {
    jobId: "55555555-5555-4555-8555-555555555555",
    clientRequestId: "video-request-1",
    status: "queued",
    percent: null,
    providerJobId: "provider-job-1",
    result: null,
    errorMessage: null,
    terminal: false,
    revision: 1,
  };
}
