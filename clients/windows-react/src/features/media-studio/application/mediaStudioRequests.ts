import {
  type MediaStudioReference,
  type MediaStudioVideoAudioDraft,
  type MediaStudioVideoJobSnapshot,
} from "../domain/mediaStudio";
import type { MediaStudioPort } from "../ports/MediaStudioPort";
import {
  type OperationIdentity,
  type MediaStudioState,
  type StoreGet,
  type StoreSet,
  canGenerateMediaStudioImage,
  canGenerateMediaStudioVideo,
  mergeReferences,
  mergeVideoHistory,
  unreadableHistoryMessage,
  unreadableVideoHistoryMessage,
  newUuid,
  errorMessage,
  tooManyReferencesMessage,
} from "./mediaStudioState";

let videoPollTimer: ReturnType<typeof setTimeout> | null = null;

export const mediaStudioVideoPollIntervalMs = 10_000;

export function beginModelsRequest(get: StoreGet, set: StoreSet): OperationIdentity | null {
  const state = get();
  const identity = operationIdentity(state);
  if (!identity) return null;
  set({
    requestSequence: identity.requestId,
    activeModelsRequest: identity.requestId,
    isLoadingModels: true,
    modelsErrorMessage: null,
  });
  return identity;
}

export function beginHistoryRequest(get: StoreGet, set: StoreSet, older: boolean): OperationIdentity | null {
  const state = get();
  if (state.isGenerating || state.isLoadingOlderHistory || (older && state.isLoadingHistory)) return null;
  if (older && !state.historyCursor) return null;
  const identity = operationIdentity(state);
  if (!identity) return null;
  if (older) {
    set({
      requestSequence: identity.requestId,
      activeOlderHistoryRequest: identity.requestId,
      isLoadingOlderHistory: true,
      historyErrorMessage: unreadableHistoryMessage(state.unreadableHistoryCount),
    });
  } else {
    set({
      requestSequence: identity.requestId,
      activeHistoryRequest: identity.requestId,
      isLoadingHistory: true,
      historyErrorMessage: null,
    });
  }
  return identity;
}

export function beginVideoHistoryRequest(get: StoreGet, set: StoreSet, older: boolean): OperationIdentity | null {
  const state = get();
  if (state.isLoadingOlderVideoHistory || (older && state.isLoadingVideoHistory)) return null;
  if (older && !state.videoHistoryCursor) return null;
  const identity = operationIdentity(state);
  if (!identity) return null;
  if (older) {
    set({
      requestSequence: identity.requestId,
      activeOlderVideoHistoryRequest: identity.requestId,
      isLoadingOlderVideoHistory: true,
      videoHistoryErrorMessage: unreadableVideoHistoryMessage(state.unreadableVideoHistoryCount),
    });
  } else {
    set({
      requestSequence: identity.requestId,
      activeVideoHistoryRequest: identity.requestId,
      isLoadingVideoHistory: true,
      videoHistoryErrorMessage: null,
    });
  }
  return identity;
}

export function beginReferenceRequest(get: StoreGet, set: StoreSet): OperationIdentity | null {
  const state = get();
  if (state.isGenerating) return null;
  const identity = operationIdentity(state);
  if (!identity) return null;
  set({
    requestSequence: identity.requestId,
    activeReferenceRequest: identity.requestId,
    isImportingReferences: true,
    referenceErrorMessages: [],
  });
  return identity;
}

export function beginGeneration(get: StoreGet, set: StoreSet): OperationIdentity | null {
  const state = get();
  if (!canGenerateMediaStudioImage(state)) return null;
  const identity = operationIdentity(state);
  if (!identity) return null;
  set({
    requestSequence: identity.requestId,
    activeGenerationRequest: identity.requestId,
    isGenerating: true,
    generationErrorMessage: null,
    persistenceWarning: null,
  });
  return identity;
}

export function beginVideoInputRequest(get: StoreGet, set: StoreSet, audio: boolean): OperationIdentity | null {
  const state = get();
  if (state.isGeneratingVideo || state.isImportingVideoInput || state.isImportingVideoAudio) {
    return null;
  }
  const identity = operationIdentity(state);
  if (!identity) return null;
  set(
    audio
      ? {
          requestSequence: identity.requestId,
          activeVideoAudioRequest: identity.requestId,
          isImportingVideoAudio: true,
          videoInputErrorMessage: null,
        }
      : {
          requestSequence: identity.requestId,
          activeVideoInputRequest: identity.requestId,
          isImportingVideoInput: true,
          videoInputErrorMessage: null,
        },
  );
  return identity;
}

export function beginVideoGeneration(get: StoreGet, set: StoreSet): OperationIdentity | null {
  const state = get();
  if (!canGenerateMediaStudioVideo(state)) return null;
  const identity = operationIdentity(state);
  if (!identity) return null;
  clearVideoPollTimer();
  set({
    requestSequence: identity.requestId,
    activeVideoGenerationRequest: identity.requestId,
    activeVideoPollRequest: null,
    activeVideoClientRequestId: null,
    isGeneratingVideo: true,
    videoJob: null,
    videoGenerationErrorMessage: null,
  });
  return identity;
}

export function operationIdentity(state: MediaStudioState): OperationIdentity | null {
  if (!state.ownerUserId || !state.presentationId) return null;
  return {
    ownerUserId: state.ownerUserId,
    accountGeneration: state.accountGeneration,
    presentationId: state.presentationId,
    presentationGeneration: state.presentationGeneration,
    requestId: state.requestSequence + 1,
  };
}

export function acceptsBase(state: MediaStudioState, identity: OperationIdentity) {
  return (
    state.ownerUserId === identity.ownerUserId &&
    state.accountGeneration === identity.accountGeneration &&
    state.presentationId === identity.presentationId &&
    state.presentationGeneration === identity.presentationGeneration
  );
}

export function acceptsModels(state: MediaStudioState, identity: OperationIdentity) {
  return acceptsBase(state, identity) && state.activeModelsRequest === identity.requestId;
}

export function acceptsInitialHistory(state: MediaStudioState, identity: OperationIdentity) {
  return acceptsBase(state, identity) && state.activeHistoryRequest === identity.requestId;
}

export function acceptsOlderHistory(state: MediaStudioState, identity: OperationIdentity) {
  return acceptsBase(state, identity) && state.activeOlderHistoryRequest === identity.requestId;
}

export function acceptsInitialVideoHistory(state: MediaStudioState, identity: OperationIdentity) {
  return acceptsBase(state, identity) && state.activeVideoHistoryRequest === identity.requestId;
}

export function acceptsOlderVideoHistory(state: MediaStudioState, identity: OperationIdentity) {
  return acceptsBase(state, identity) && state.activeOlderVideoHistoryRequest === identity.requestId;
}

export function acceptsReferences(state: MediaStudioState, identity: OperationIdentity) {
  return acceptsBase(state, identity) && state.activeReferenceRequest === identity.requestId;
}

export function acceptsGeneration(state: MediaStudioState, identity: OperationIdentity) {
  return acceptsBase(state, identity) && state.activeGenerationRequest === identity.requestId;
}

export function acceptsVideoInput(state: MediaStudioState, identity: OperationIdentity) {
  return acceptsBase(state, identity) && state.activeVideoInputRequest === identity.requestId;
}

export function acceptsVideoAudio(state: MediaStudioState, identity: OperationIdentity) {
  return acceptsBase(state, identity) && state.activeVideoAudioRequest === identity.requestId;
}

export function acceptsVideoGeneration(
  state: MediaStudioState,
  identity: OperationIdentity,
  clientRequestId: string,
) {
  return (
    acceptsBase(state, identity) &&
    state.activeVideoGenerationRequest === identity.requestId &&
    state.activeVideoClientRequestId === clientRequestId
  );
}

export function acceptsVideoPoll(
  state: MediaStudioState,
  identity: OperationIdentity,
  generationRequestId: number,
  jobId: string,
  clientRequestId: string,
) {
  return (
    acceptsBase(state, identity) &&
    state.activeVideoGenerationRequest === generationRequestId &&
    state.activeVideoPollRequest === identity.requestId &&
    state.activeVideoClientRequestId === clientRequestId &&
    state.videoJob?.jobId === jobId &&
    state.videoJob.clientRequestId === clientRequestId
  );
}

export function referenceScope(identity: OperationIdentity) {
  return { ownerUserId: identity.ownerUserId, presentationId: identity.presentationId };
}

export function applyReferenceImport(
  imported: MediaStudioReference[],
  errors: string[],
  get: StoreGet,
  set: StoreSet,
) {
  const references = mergeReferences(get().references, imported);
  const overflow = references.length > 8;
  set({
    references: references.slice(0, 8),
    isImportingReferences: false,
    activeReferenceRequest: null,
    referenceErrorMessages: overflow ? [...errors, tooManyReferencesMessage] : errors,
  });
}

export function failReferenceRequest(error: unknown, identity: OperationIdentity, get: StoreGet, set: StoreSet) {
  if (!acceptsReferences(get(), identity)) return;
  set({
    isImportingReferences: false,
    activeReferenceRequest: null,
    referenceErrorMessages: [errorMessage(error, "参考图暂时无法读取。")],
  });
}

export function failVideoInputRequest(
  error: unknown,
  identity: OperationIdentity,
  get: StoreGet,
  set: StoreSet,
  audio: boolean,
) {
  const accepts = audio ? acceptsVideoAudio(get(), identity) : acceptsVideoInput(get(), identity);
  if (!accepts) return;
  set(
    audio
      ? {
          isImportingVideoAudio: false,
          activeVideoAudioRequest: null,
          videoInputErrorMessage: errorMessage(error, "参考音频暂时无法读取。"),
        }
      : {
          isImportingVideoInput: false,
          activeVideoInputRequest: null,
          videoInputErrorMessage: errorMessage(error, "视频首帧暂时无法读取。"),
        },
  );
}

export function discardLateReferences(
  port: MediaStudioPort,
  identity: OperationIdentity,
  references: MediaStudioReference[],
) {
  if (references.length === 0) return;
  void port
    .discardReferenceImages({
      ...referenceScope(identity),
      referenceIds: references.map((reference) => reference.id),
    })
    .catch(() => undefined);
}

export function discardLateAudio(
  port: MediaStudioPort,
  identity: OperationIdentity,
  audio: MediaStudioVideoAudioDraft,
) {
  void port
    .discardVideoReferenceAudio({
      ...referenceScope(identity),
      referenceAudioId: audio.id,
    })
    .catch(() => undefined);
}

export function applyVideoSnapshot(
  port: MediaStudioPort,
  snapshot: MediaStudioVideoJobSnapshot,
  generationIdentity: OperationIdentity,
  get: StoreGet,
  set: StoreSet,
) {
  const state = get();
  if (
    snapshot.clientRequestId !== state.activeVideoClientRequestId ||
    (state.videoJob != null && snapshot.jobId !== state.videoJob.jobId) ||
    (state.videoJob != null && snapshot.revision < state.videoJob.revision)
  ) {
    set({
      isGeneratingVideo: false,
      activeVideoGenerationRequest: null,
      activeVideoPollRequest: null,
      activeVideoClientRequestId: null,
      videoGenerationErrorMessage: "视频任务返回了不匹配的状态。",
      videoJob: failedVideoSnapshot(snapshot.clientRequestId, "视频任务返回了不匹配的状态。"),
    });
    return;
  }
  if (snapshot.status === "cancelled") {
    set({
      isGeneratingVideo: false,
      videoJob: null,
      activeVideoGenerationRequest: null,
      activeVideoPollRequest: null,
      activeVideoClientRequestId: null,
      videoGenerationErrorMessage: null,
    });
    return;
  }
  if (snapshot.status === "failed" || snapshot.status === "submission_uncertain") {
    set({
      isGeneratingVideo: false,
      videoJob: snapshot,
      activeVideoGenerationRequest: null,
      activeVideoPollRequest: null,
      activeVideoClientRequestId: null,
      videoGenerationErrorMessage: snapshot.errorMessage ?? "视频生成失败。",
    });
    return;
  }
  if (snapshot.terminal) {
    if (snapshot.status === "completed" && snapshot.result) {
      set({
        isGeneratingVideo: false,
        videoJob: snapshot,
        videoHistory: mergeVideoHistory([snapshot.result], state.videoHistory),
        activeVideoGenerationRequest: null,
        activeVideoPollRequest: null,
        activeVideoClientRequestId: null,
        videoGenerationErrorMessage: null,
      });
    } else {
      const message = snapshot.errorMessage ?? "视频任务结束，但没有返回可播放的本机结果。";
      set({
        isGeneratingVideo: false,
        videoJob: { ...snapshot, status: "failed", errorMessage: message, terminal: true },
        activeVideoGenerationRequest: null,
        activeVideoPollRequest: null,
        activeVideoClientRequestId: null,
        videoGenerationErrorMessage: message,
      });
    }
    return;
  }
  set({
    isGeneratingVideo: true,
    videoJob: snapshot,
    activeVideoPollRequest: null,
    videoGenerationErrorMessage: null,
  });
  scheduleVideoPoll(port, generationIdentity, get);
}

function scheduleVideoPoll(port: MediaStudioPort, identity: OperationIdentity, get: StoreGet) {
  clearVideoPollTimer();
  videoPollTimer = setTimeout(() => {
    const state = get();
    if (
      !acceptsBase(state, identity) ||
      state.activeVideoGenerationRequest !== identity.requestId ||
      !state.isGeneratingVideo
    )
      return;
    void state.pollVideo(port);
  }, mediaStudioVideoPollIntervalMs);
}

export function clearVideoPollTimer() {
  if (videoPollTimer != null) clearTimeout(videoPollTimer);
  videoPollTimer = null;
}

export function failedVideoSnapshot(clientRequestId: string, error: unknown): MediaStudioVideoJobSnapshot {
  return {
    jobId: newUuid(),
    clientRequestId,
    status: "failed",
    percent: null,
    providerJobId: null,
    result: null,
    errorMessage: errorMessage(error, "视频生成失败。"),
    terminal: true,
    revision: 1,
  };
}
