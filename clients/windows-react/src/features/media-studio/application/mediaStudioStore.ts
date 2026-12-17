import { create } from "zustand";
import {
  type MediaStudioHistoryItem,
  type MediaStudioModel,
  type MediaStudioReference,
  type MediaStudioVideoHistoryItem,
  type MediaStudioVideoRatio,
  type MediaStudioVideoSize,
} from "../domain/mediaStudio";
import type { MediaStudioPort } from "../ports/MediaStudioPort";
import {
  type MediaStudioTransientItem,
  type MediaStudioState,
  mergeHistory,
  sortedHistory,
  mergeVideoHistory,
  sortedVideoHistory,
  unreadableHistoryMessage,
  unreadableVideoHistoryMessage,
  isSupportedVideoModel,
  newUuid,
  errorMessage,
} from "./mediaStudioState";
import {
  beginModelsRequest,
  beginHistoryRequest,
  beginVideoHistoryRequest,
  acceptsModels,
  acceptsInitialHistory,
  acceptsOlderHistory,
  acceptsInitialVideoHistory,
  acceptsOlderVideoHistory,
  clearVideoPollTimer,
} from "./mediaStudioRequests";
import { imageActions } from "./mediaStudioImages";
import { recoverVideo, videoActions } from "./mediaStudioVideos";
export {
  type MediaStudioTransientItem,
  type MediaStudioDisplayItem,
  canGenerateMediaStudioImage,
  canGenerateMediaStudioVideo,
  type MediaStudioVideoCanvasState,
  mediaStudioVideoCanvasState,
  mediaStudioDisplayItems,
  mediaStudioAssetPreviewUrl,
  supportedImageSizes,
  supportedVideoSizes,
  supportedVideoRatios,
} from "./mediaStudioState";
export { mediaStudioVideoPollIntervalMs } from "./mediaStudioRequests";

let activationSequence = 0;
let discardBarrier: Promise<void> = Promise.resolve();
export const useMediaStudioStore = create<MediaStudioState>((set, get) => ({
  ...emptyState(),
  accountGeneration: 0,
  presentationGeneration: 0,
  requestSequence: 0,

  async activate(port, ownerInput) {
    const ownerUserId = ownerInput.trim();
    if (!ownerUserId) {
      get().reset(port);
      return;
    }
    const activation = ++activationSequence;
    const current = get();
    if (current.ownerUserId === ownerUserId && current.presentationId) {
      if (!current.hasLoadedModels && !current.isLoadingModels) void get().refreshModels(port);
      if (!current.hasLoadedHistory && !current.isLoadingHistory) void get().refreshHistory(port);
      if (!current.hasLoadedVideoHistory && !current.isLoadingVideoHistory) {
        void get().refreshVideoHistory(port);
      }
      return;
    }
    clearVideoPollTimer();
    queuePresentationDiscard(port, current);
    await discardBarrier;
    if (activation !== activationSequence) return;
    const latest = get();
    set({
      ...emptyState(),
      ownerUserId,
      isRecoveringVideo: true,
      accountGeneration: latest.accountGeneration + 1,
      presentationId: newUuid(),
      presentationGeneration: latest.presentationGeneration + 1,
      requestSequence: latest.requestSequence + 1,
    });
    const page = get().presentationId;
    await Promise.all([
      get().refreshModels(port),
      get().refreshHistory(port),
      get()
        .refreshVideoHistory(port)
        .then(() => {
          if (get().presentationId === page) return recoverVideo(port, get, set);
        }),
    ]);
  },

  async refreshModels(port) {
    const identity = beginModelsRequest(get, set);
    if (!identity) return;
    try {
      const models = await port.listModels(identity.ownerUserId);
      if (!acceptsModels(get(), identity)) return;
      const available = models.filter((model) => model.enabled && model.hasApiKey);
      const imageModels = available.filter((model) => model.workload === "image");
      const textModels = available.filter((model) => model.workload === "chat");
      const selectedModelId = imageModels.some((model) => model.id === get().selectedModelId)
        ? get().selectedModelId
        : (imageModels[0]?.id ?? null);
      const videoModels = available.filter((model) => model.workload === "video" && isSupportedVideoModel(model));
      const selectedVideoModelId = videoModels.some((model) => model.id === get().selectedVideoModelId)
        ? get().selectedVideoModelId
        : (videoModels[0]?.id ?? null);
      set({
        models: available,
        imageModels,
        textModels,
        selectedModelId,
        videoModels,
        selectedVideoModelId,
        isLoadingModels: false,
        hasLoadedModels: true,
        modelsErrorMessage: null,
        activeModelsRequest: null,
      });
    } catch (error) {
      if (!acceptsModels(get(), identity)) return;
      set({
        isLoadingModels: false,
        hasLoadedModels: true,
        modelsErrorMessage: errorMessage(error, "图片模型暂时无法读取。"),
        activeModelsRequest: null,
      });
    }
  },

  async refreshHistory(port) {
    const identity = beginHistoryRequest(get, set, false);
    if (!identity) return;
    try {
      const page = await port.loadImageHistory({ ownerUserId: identity.ownerUserId, limit: 10 });
      if (!acceptsInitialHistory(get(), identity)) return;
      set({
        history: sortedHistory(page.items),
        historyCursor: page.nextCursor,
        unreadableHistoryCount: page.unreadableCount,
        isLoadingHistory: false,
        hasLoadedHistory: true,
        historyErrorMessage: unreadableHistoryMessage(page.unreadableCount),
        activeHistoryRequest: null,
      });
    } catch (error) {
      if (!acceptsInitialHistory(get(), identity)) return;
      set({
        isLoadingHistory: false,
        hasLoadedHistory: true,
        historyErrorMessage: `读取创作记录失败：${errorMessage(error, "未知错误")}`,
        activeHistoryRequest: null,
      });
    }
  },

  async loadOlderHistory(port) {
    const identity = beginHistoryRequest(get, set, true);
    if (!identity) return;
    const cursor = get().historyCursor;
    if (!cursor) return;
    try {
      const page = await port.loadImageHistory({
        ownerUserId: identity.ownerUserId,
        after: cursor,
        limit: 10,
      });
      if (!acceptsOlderHistory(get(), identity)) return;
      const unreadableHistoryCount = get().unreadableHistoryCount + page.unreadableCount;
      set({
        history: mergeHistory(get().history, page.items),
        historyCursor: page.nextCursor,
        unreadableHistoryCount,
        isLoadingOlderHistory: false,
        historyErrorMessage: unreadableHistoryMessage(unreadableHistoryCount),
        activeOlderHistoryRequest: null,
      });
    } catch (error) {
      if (!acceptsOlderHistory(get(), identity)) return;
      set({
        isLoadingOlderHistory: false,
        historyErrorMessage: `读取更多创作记录失败：${errorMessage(error, "未知错误")}`,
        activeOlderHistoryRequest: null,
      });
    }
  },

  async refreshVideoHistory(port) {
    const identity = beginVideoHistoryRequest(get, set, false);
    if (!identity) return;
    try {
      const page = await port.loadVideoHistory({ ownerUserId: identity.ownerUserId, limit: 10 });
      if (!acceptsInitialVideoHistory(get(), identity)) return;
      set({
        videoHistory: sortedVideoHistory(page.items),
        videoHistoryCursor: page.nextCursor,
        unreadableVideoHistoryCount: page.unreadableCount,
        isLoadingVideoHistory: false,
        hasLoadedVideoHistory: true,
        videoHistoryErrorMessage: unreadableVideoHistoryMessage(page.unreadableCount),
        activeVideoHistoryRequest: null,
      });
    } catch (error) {
      if (!acceptsInitialVideoHistory(get(), identity)) return;
      set({
        isLoadingVideoHistory: false,
        hasLoadedVideoHistory: true,
        videoHistoryErrorMessage: `读取视频记录失败：${errorMessage(error, "未知错误")}`,
        activeVideoHistoryRequest: null,
      });
    }
  },

  async loadOlderVideoHistory(port) {
    const identity = beginVideoHistoryRequest(get, set, true);
    if (!identity) return;
    const cursor = get().videoHistoryCursor;
    if (!cursor) return;
    try {
      const page = await port.loadVideoHistory({
        ownerUserId: identity.ownerUserId,
        after: cursor,
        limit: 10,
      });
      if (!acceptsOlderVideoHistory(get(), identity)) return;
      const unreadableVideoHistoryCount = get().unreadableVideoHistoryCount + page.unreadableCount;
      set({
        videoHistory: mergeVideoHistory(get().videoHistory, page.items),
        videoHistoryCursor: page.nextCursor,
        unreadableVideoHistoryCount,
        isLoadingOlderVideoHistory: false,
        videoHistoryErrorMessage: unreadableVideoHistoryMessage(unreadableVideoHistoryCount),
        activeOlderVideoHistoryRequest: null,
      });
    } catch (error) {
      if (!acceptsOlderVideoHistory(get(), identity)) return;
      set({
        isLoadingOlderVideoHistory: false,
        videoHistoryErrorMessage: `读取更多视频记录失败：${errorMessage(error, "未知错误")}`,
        activeOlderVideoHistoryRequest: null,
      });
    }
  },

  mergeWorkflowResults(ownerUserId, images, videos) {
    if (get().ownerUserId !== ownerUserId) return;
    set({
      history: mergeHistory(images, get().history),
      videoHistory: mergeVideoHistory(videos, get().videoHistory),
    });
  },

  ...imageActions(set, get),
  ...videoActions(set, get),
  deactivate(port) {
    ++activationSequence;
    clearVideoPollTimer();
    const state = get();
    queuePresentationDiscard(port, state);
    set(resetState(state));
  },

  reset(port) {
    ++activationSequence;
    clearVideoPollTimer();
    const state = get();
    queuePresentationDiscard(port, state);
    set(resetState(state));
  },
}));

function emptyState() {
  return {
    ownerUserId: null,
    presentationId: null,
    models: [] as MediaStudioModel[],
    imageModels: [] as MediaStudioModel[],
    textModels: [] as MediaStudioModel[],
    selectedModelId: null,
    isLoadingModels: false,
    hasLoadedModels: false,
    modelsErrorMessage: null,
    activeModelsRequest: null,
    videoModels: [] as MediaStudioModel[],
    selectedVideoModelId: null,
    history: [] as MediaStudioHistoryItem[],
    transientItems: [] as MediaStudioTransientItem[],
    historyCursor: null,
    unreadableHistoryCount: 0,
    isLoadingHistory: false,
    hasLoadedHistory: false,
    isLoadingOlderHistory: false,
    historyErrorMessage: null,
    activeHistoryRequest: null,
    activeOlderHistoryRequest: null,
    videoHistory: [] as MediaStudioVideoHistoryItem[],
    videoHistoryCursor: null,
    unreadableVideoHistoryCount: 0,
    isLoadingVideoHistory: false,
    hasLoadedVideoHistory: false,
    isLoadingOlderVideoHistory: false,
    videoHistoryErrorMessage: null,
    activeVideoHistoryRequest: null,
    activeOlderVideoHistoryRequest: null,
    prompt: "",
    size: "1024x1024",
    count: 1,
    references: [] as MediaStudioReference[],
    isImportingReferences: false,
    referenceErrorMessages: [] as string[],
    activeReferenceRequest: null,
    isGenerating: false,
    activeGenerationRequest: null,
    generationErrorMessage: null,
    persistenceWarning: null,
    videoPrompt: "",
    videoSize: "768P" as MediaStudioVideoSize,
    videoSeconds: 6,
    videoRatio: "16:9" as MediaStudioVideoRatio,
    videoInputImage: null,
    videoReferenceAudio: null,
    isImportingVideoInput: false,
    isImportingVideoAudio: false,
    videoInputErrorMessage: null,
    activeVideoInputRequest: null,
    activeVideoAudioRequest: null,
    isRecoveringVideo: false,
    isGeneratingVideo: false,
    videoJob: null,
    videoGenerationErrorMessage: null,
    activeVideoGenerationRequest: null,
    activeVideoPollRequest: null,
    activeVideoClientRequestId: null,
  };
}

function resetState(state: MediaStudioState): Partial<MediaStudioState> {
  return {
    ...emptyState(),
    accountGeneration: state.accountGeneration + 1,
    presentationGeneration: state.presentationGeneration + 1,
    requestSequence: state.requestSequence + 1,
  };
}

function queuePresentationDiscard(port: MediaStudioPort, state: MediaStudioState) {
  if (!state.ownerUserId || !state.presentationId) return;
  const scope = { ownerUserId: state.ownerUserId, presentationId: state.presentationId };
  discardBarrier = discardBarrier.then(() => port.discardPresentation(scope)).catch(() => undefined);
}
