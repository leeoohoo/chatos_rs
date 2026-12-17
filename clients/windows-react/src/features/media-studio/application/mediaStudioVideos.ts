import { type MediaStudioReference } from "../domain/mediaStudio";
import {
  type MediaStudioState,
  type StoreGet,
  type StoreSet,
  supportedVideoSizes,
  supportedVideoRatios,
  authorizedHistoryReferences,
  historyReferenceKey,
  newUuid,
  errorMessage,
} from "./mediaStudioState";
import type { MediaStudioPort } from "../ports/MediaStudioPort";
import {
  acceptsBase,
  beginVideoInputRequest,
  beginVideoGeneration,
  operationIdentity,
  acceptsVideoInput,
  acceptsVideoAudio,
  acceptsVideoGeneration,
  acceptsVideoPoll,
  referenceScope,
  failVideoInputRequest,
  discardLateReferences,
  discardLateAudio,
  applyVideoSnapshot,
  clearVideoPollTimer,
  failedVideoSnapshot,
} from "./mediaStudioRequests";

export async function recoverVideo(port: MediaStudioPort, get: StoreGet, set: StoreSet) {
  const identity = operationIdentity(get());
  if (!identity || !get().isRecoveringVideo) return;
  set({ requestSequence: identity.requestId });
  try {
    const snapshot = await port.recoverVideoGeneration(referenceScope(identity));
    if (!acceptsBase(get(), identity)) return;
    if (!snapshot) {
      set({ isRecoveringVideo: false });
      return;
    }
    set({
      isRecoveringVideo: false,
      isGeneratingVideo: true,
      activeVideoGenerationRequest: identity.requestId,
      activeVideoClientRequestId: snapshot.clientRequestId,
    });
    applyVideoSnapshot(port, snapshot, identity, get, set);
    if (!snapshot.terminal && acceptsBase(get(), identity)) await get().pollVideo(port);
  } catch (error) {
    if (!acceptsBase(get(), identity)) return;
    set({
      isRecoveringVideo: false,
      videoGenerationErrorMessage: errorMessage(error, "无法恢复视频生成任务。"),
    });
  }
}

export function videoActions(set: StoreSet, get: StoreGet) {
  return {
    setSelectedVideoModel(modelId) {
      const state = get();
      if (state.isGeneratingVideo || !state.videoModels.some((model) => model.id === modelId)) return;
      set({ selectedVideoModelId: modelId, videoGenerationErrorMessage: null });
    },

    setVideoPrompt(videoPrompt) {
      if (!get().isGeneratingVideo) set({ videoPrompt, videoGenerationErrorMessage: null });
    },

    setVideoSize(videoSize) {
      if (!get().isGeneratingVideo && supportedVideoSizes.includes(videoSize)) {
        set({ videoSize, videoGenerationErrorMessage: null });
      }
    },

    setVideoSeconds(videoSeconds) {
      if (!get().isGeneratingVideo && Number.isInteger(videoSeconds) && videoSeconds >= 4 && videoSeconds <= 15) {
        set({ videoSeconds, videoGenerationErrorMessage: null });
      }
    },

    setVideoRatio(videoRatio) {
      if (!get().isGeneratingVideo && supportedVideoRatios.includes(videoRatio)) {
        set({ videoRatio, videoGenerationErrorMessage: null });
      }
    },

    async pickVideoInputImage(port) {
      const identity = beginVideoInputRequest(get, set, false);
      if (!identity) return;
      try {
        const result = await port.pickReferenceImages(referenceScope(identity));
        if (!acceptsVideoInput(get(), identity)) {
          discardLateReferences(port, identity, result.references);
          return;
        }
        const [selected, ...unused] = result.references;
        if (!selected) {
          set({
            isImportingVideoInput: false,
            activeVideoInputRequest: null,
            videoInputErrorMessage: result.errors[0] ?? null,
          });
          return;
        }
        const previous = get().videoInputImage;
        const discarded = [previous, ...unused].filter(
          (value): value is MediaStudioReference => value != null && value.id !== selected.id,
        );
        set({
          videoInputImage: selected,
          isImportingVideoInput: false,
          activeVideoInputRequest: null,
          videoInputErrorMessage: result.errors[0] ?? null,
        });
        discardLateReferences(port, identity, discarded);
      } catch (error) {
        failVideoInputRequest(error, identity, get, set, false);
      }
    },

    async addHistoryVideoInput(port, asset) {
      const state = get();
      if (state.isGeneratingVideo) return;
      if (!authorizedHistoryReferences(state.history).has(historyReferenceKey(asset))) {
        set({ videoInputErrorMessage: "只能使用当前账号图片历史中的资源。" });
        return;
      }
      const identity = beginVideoInputRequest(get, set, false);
      if (!identity) return;
      try {
        const result = await port.stageHistoryReferences({ ...referenceScope(identity), assets: [asset] });
        if (!acceptsVideoInput(get(), identity)) {
          discardLateReferences(port, identity, result.references);
          return;
        }
        const selected = result.references[0];
        if (!selected) {
          set({
            isImportingVideoInput: false,
            activeVideoInputRequest: null,
            videoInputErrorMessage: result.errors[0] ?? "参考图暂时无法读取。",
          });
          return;
        }
        const previous = get().videoInputImage;
        set({
          videoInputImage: selected,
          isImportingVideoInput: false,
          activeVideoInputRequest: null,
          videoInputErrorMessage: result.errors[0] ?? null,
        });
        if (previous && previous.id !== selected.id) discardLateReferences(port, identity, [previous]);
      } catch (error) {
        failVideoInputRequest(error, identity, get, set, false);
      }
    },

    async removeVideoInputImage(port) {
      const state = get();
      if (state.isGeneratingVideo || !state.videoInputImage) return;
      const identity = beginVideoInputRequest(get, set, false);
      if (!identity) return;
      const referenceId = state.videoInputImage.id;
      try {
        await port.discardReferenceImages({ ...referenceScope(identity), referenceIds: [referenceId] });
        if (!acceptsVideoInput(get(), identity)) return;
        set({
          videoInputImage: get().videoInputImage?.id === referenceId ? null : get().videoInputImage,
          isImportingVideoInput: false,
          activeVideoInputRequest: null,
          videoInputErrorMessage: null,
        });
      } catch (error) {
        failVideoInputRequest(error, identity, get, set, false);
      }
    },

    async pickVideoReferenceAudio(port) {
      const identity = beginVideoInputRequest(get, set, true);
      if (!identity) return;
      try {
        const audio = await port.pickVideoReferenceAudio(referenceScope(identity));
        if (!acceptsVideoAudio(get(), identity)) {
          if (audio) discardLateAudio(port, identity, audio);
          return;
        }
        set({
          videoReferenceAudio: audio ?? get().videoReferenceAudio,
          isImportingVideoAudio: false,
          activeVideoAudioRequest: null,
          videoInputErrorMessage: null,
        });
      } catch (error) {
        failVideoInputRequest(error, identity, get, set, true);
      }
    },

    async removeVideoReferenceAudio(port) {
      const state = get();
      if (state.isGeneratingVideo || !state.videoReferenceAudio) return;
      const identity = beginVideoInputRequest(get, set, true);
      if (!identity) return;
      const referenceAudioId = state.videoReferenceAudio.id;
      try {
        await port.discardVideoReferenceAudio({ ...referenceScope(identity), referenceAudioId });
        if (!acceptsVideoAudio(get(), identity)) return;
        set({
          videoReferenceAudio:
            get().videoReferenceAudio?.id === referenceAudioId ? null : get().videoReferenceAudio,
          isImportingVideoAudio: false,
          activeVideoAudioRequest: null,
          videoInputErrorMessage: null,
        });
      } catch (error) {
        failVideoInputRequest(error, identity, get, set, true);
      }
    },

    async generateVideo(port) {
      const identity = beginVideoGeneration(get, set);
      if (!identity) return;
      const state = get();
      const clientRequestId = newUuid();
      const request = {
        presentationId: identity.presentationId,
        modelConfigId: state.selectedVideoModelId!,
        prompt: state.videoPrompt.trim(),
        size: state.videoSize,
        seconds: state.videoSeconds,
        ratio: state.videoRatio,
        inputImageId: state.videoInputImage?.id ?? null,
        referenceAudioId: state.videoReferenceAudio?.id ?? null,
        clientRequestId,
      };
      set({ activeVideoClientRequestId: clientRequestId });
      try {
        const snapshot = await port.startVideoGeneration({ ownerUserId: identity.ownerUserId, request });
        if (!acceptsVideoGeneration(get(), identity, clientRequestId)) {
          void port
            .cancelVideoGeneration({
              ...referenceScope(identity),
              jobId: snapshot.jobId,
            })
            .catch(() => undefined);
          return;
        }
        applyVideoSnapshot(port, snapshot, identity, get, set);
      } catch (error) {
        if (!acceptsVideoGeneration(get(), identity, clientRequestId)) return;
        set({
          isGeneratingVideo: false,
          activeVideoGenerationRequest: null,
          activeVideoClientRequestId: null,
          videoGenerationErrorMessage: errorMessage(error, "视频任务创建失败。"),
          videoJob: failedVideoSnapshot(clientRequestId, error),
        });
      }
    },

    async pollVideo(port) {
      clearVideoPollTimer();
      const state = get();
      if (!state.isGeneratingVideo || !state.videoJob || state.videoJob.terminal) return;
      const identity = operationIdentity(state);
      if (!identity || state.activeVideoGenerationRequest == null) return;
      const generationRequestId = state.activeVideoGenerationRequest;
      const jobId = state.videoJob.jobId;
      const clientRequestId = state.videoJob.clientRequestId;
      set({ requestSequence: identity.requestId, activeVideoPollRequest: identity.requestId });
      try {
        const snapshot = await port.pollVideoGeneration({
          ...referenceScope(identity),
          jobId,
          clientRequestId,
        });
        if (!acceptsVideoPoll(get(), identity, generationRequestId, jobId, clientRequestId)) return;
        applyVideoSnapshot(
          port,
          snapshot,
          {
            ...identity,
            requestId: generationRequestId,
          },
          get,
          set,
        );
      } catch (error) {
        if (!acceptsVideoPoll(get(), identity, generationRequestId, jobId, clientRequestId)) return;
        set({
          isGeneratingVideo: false,
          activeVideoGenerationRequest: null,
          activeVideoPollRequest: null,
          activeVideoClientRequestId: null,
          videoGenerationErrorMessage: errorMessage(error, "视频状态查询失败。"),
          videoJob: {
            ...state.videoJob,
            status: "failed",
            errorMessage: errorMessage(error, "视频状态查询失败。"),
            terminal: true,
            revision: state.videoJob.revision + 1,
          },
        });
      }
    },

    async cancelVideo(port) {
      const state = get();
      if (!state.isGeneratingVideo) return;
      clearVideoPollTimer();
      set({
        isGeneratingVideo: false,
        videoJob: null,
        activeVideoGenerationRequest: null,
        activeVideoPollRequest: null,
        activeVideoClientRequestId: null,
        videoGenerationErrorMessage: null,
        requestSequence: state.requestSequence + 1,
      });
      if (!state.ownerUserId || !state.presentationId || !state.videoJob) return;
      try {
        await port.cancelVideoGeneration({
          ownerUserId: state.ownerUserId,
          presentationId: state.presentationId,
          jobId: state.videoJob.jobId,
        });
      } catch (error) {
        const latest = get();
        if (
          latest.ownerUserId === state.ownerUserId &&
          latest.presentationId === state.presentationId &&
          !latest.isGeneratingVideo
        ) {
          set({ videoGenerationErrorMessage: errorMessage(error, "未能取消视频任务。") });
        }
      }
    },

    dismissVideoError() {
      set({ videoGenerationErrorMessage: null });
    },
    dismissVideoHistoryFeedback() {
      set({ videoHistoryErrorMessage: null });
    },
  } satisfies Pick<
    MediaStudioState,
    | "setSelectedVideoModel"
    | "setVideoPrompt"
    | "setVideoSize"
    | "setVideoSeconds"
    | "setVideoRatio"
    | "pickVideoInputImage"
    | "addHistoryVideoInput"
    | "removeVideoInputImage"
    | "pickVideoReferenceAudio"
    | "removeVideoReferenceAudio"
    | "generateVideo"
    | "pollVideo"
    | "cancelVideo"
    | "dismissVideoError"
    | "dismissVideoHistoryFeedback"
  >;
}
