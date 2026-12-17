import { vi } from "vitest";
import type { MediaStudioPort } from "../../media-studio/ports/MediaStudioPort";
import type { StoryProject } from "../domain/storyStudio";
import type { StoryStudioPort } from "../ports/StoryStudioPort";

export function usePresentationId(storyPort: StoryStudioPort) {
  const watchPlanning = storyPort.watchPlanning as ReturnType<typeof vi.fn>;
  return watchPlanning.mock.calls[0]?.[0].presentationId as string;
}

export function port(overrides: Partial<StoryStudioPort> = {}): StoryStudioPort {
  return {
    watchVideoGeneration: vi.fn(async () => () => undefined),
    watchMediaBatches: vi.fn(async () => () => undefined),
    watchPlanning: vi.fn(async () => () => undefined),
    loadPlanningHistory: vi.fn(async () => ({
      runs: [],
      nextCursor: null,
      unreadableCount: 0,
      recoveredProject: null,
    })),
    resumePlanning: vi.fn(async () => project()),
    abandonPlanning: vi.fn(async () => planningRun()),
    importLocalImage: vi.fn(async () => project()),
    importHistoryImage: vi.fn(async () => project()),
    updateSegmentDuration: vi.fn(async () => project()),
    updateSegment: vi.fn(async () => project()),
    updateSegmentStructure: vi.fn(async () => project()),
    allowImageRetry: vi.fn(async () => project()),
    allowVideoRetry: vi.fn(async () => project()),
    loadProjects: vi.fn(async () => ({ items: [], nextCursor: null, unreadableCount: 0 })),
    loadProject: vi.fn(async () => project()),
    previewMediaBatch: vi.fn(async () => {
      throw new Error("unused batch preview");
    }),
    loadMediaBatchHistory: vi.fn(async () => ({ batches: [], nextCursor: null, unreadableCount: 0 })),
    startMediaBatch: vi.fn(async () => {
      throw new Error("unused batch start");
    }),
    startDirectVideoQueue: vi.fn(async () => ({
      project: project(),
      completedTargetIds: ["segment-a"],
    })),
    resumeMediaBatch: vi.fn(() => new Promise<never>(() => undefined)),
    abandonMediaBatch: vi.fn(async () => {
      throw new Error("unused batch abandon");
    }),
    createProject: vi.fn(async () => project()),
    updateProjectSettings: vi.fn(async () => project()),
    updateSource: vi.fn(async () => project()),
    updateResourcePrompt: vi.fn(async () => project()),
    startPlanning: vi.fn(async () => project()),
    generateAssetImage: vi.fn(async () => project()),
    generateFrameImage: vi.fn(async () => project()),
    confirmLatestResourceImages: vi.fn(async () => project()),
    confirmImage: vi.fn(async () => project()),
    confirmLatestFrames: vi.fn(async () => project()),
    clearLastFrame: vi.fn(async () => project()),
    startVideo: vi.fn(async () => ({ project: project(), status: "queued", percent: null, terminal: false })),
    pollVideo: vi.fn(async () => ({ project: project(), status: "completed", percent: 100, terminal: true })),
    updateVideoGuidance: vi.fn(async () => project()),
    archiveCompletedVideo: vi.fn(async () => project()),
    discardPresentation: vi.fn(async () => undefined),
    ...overrides,
  };
}

export function planningRun() {
  return {
    id: "22222222-2222-4222-8222-222222222222",
    ownerUserId: "alice",
    projectId: project().id,
    stage: "outline" as const,
    targetIds: [],
    baseProjectFingerprint: "a".repeat(64),
    draft: project(),
    events: [],
    status: "paused" as const,
    stopReason: null,
    modelCalls: 1,
    usesCloudMemory: false,
    applied: false,
    abandonedAtUnixMs: null,
    updatedAtUnixMs: 2,
  };
}

export function mediaPort(includeAlternateTextModel = false): MediaStudioPort {
  return {
    listModels: vi.fn(async () => [
      model("text-model", "Text", "gpt-5"),
      ...(includeAlternateTextModel ? [model("text-model-2", "Text 2", "gpt-6")] : []),
      model("image-model", "Image", "gpt-image-1"),
      model("video-model", "Video", "MiniMax-H3"),
    ]),
  } as unknown as MediaStudioPort;
}

export function model(id: string, name: string, modelName: string) {
  const workload = modelName === "MiniMax-H3" ? "video" : modelName.startsWith("gpt-image-") ? "image" : "chat";
  return {
    id,
    name,
    provider: "openai-compatible",
    modelName,
    workload,
    enabled: true,
    taskEnabled: true,
    hasApiKey: true,
    supportsImageInput: workload === "chat",
  };
}

export function project(): StoryProject {
  return {
    id: "11111111-1111-4111-8111-111111111111",
    baseFingerprint: "a".repeat(64),
    version: 2,
    title: "雨夜来客",
    description: "",
    models: {
      textModelId: "text-model",
      imageModelId: "image-model",
      videoModelId: "video-model",
      supportedVideoDurations: [4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15],
    },
    source: "",
    style: "自然光，电影感",
    ratio: "16:9",
    summary: "",
    characters: [],
    scenes: [],
    props: [],
    segments: [],
    relations: [],
    createdAtUnixMs: 1,
    updatedAtUnixMs: 1,
  };
}

export function plannedProject(): StoryProject {
  return {
    ...project(),
    source: "陌生人拿着钥匙走进雨夜。",
    props: [
      {
        id: "prop-a",
        name: "钥匙",
        description: "旧钥匙",
        imagePrompt: "一把黄铜旧钥匙",
        media: { images: [], confirmedImageId: null, generationAttemptId: null },
      },
    ],
    segments: [
      {
        id: "segment-a",
        title: "雨夜来客",
        synopsis: "陌生人拿着钥匙走进雨夜。",
        kind: "story",
        seconds: 5,
        sourceRange: { start: 0, end: 12 },
        characterIds: [],
        sceneIds: [],
        propIds: ["prop-a"],
        detail: {
          firstFramePrompt: "雨夜中的陌生人",
          lastFramePrompt: null,
          shots: [{ start: 0, end: 5, prompt: "陌生人走近门口" }],
          continuityIn: "",
          continuityOut: "",
          audio: "雨声",
          constraints: "",
        },
        firstFrames: { images: [], confirmedImageId: null, generationAttemptId: null },
        userSelectedFirstFrameId: null,
        inheritedFirstFrameSourceSegmentId: null,
        lastFrames: { images: [], confirmedImageId: null, generationAttemptId: null },
        actualVideoLastFrameId: null,
        videoGuidanceMode: "first_frame",
        attempt: null,
        previousAttempts: [],
        video: null,
        archivedVideos: [],
        error: null,
      },
    ],
  };
}
