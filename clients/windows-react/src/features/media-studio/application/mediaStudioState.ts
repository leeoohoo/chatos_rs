import {
  generatedAssetPreviewUrl,
  type MediaStudioGeneratedAsset,
  type MediaStudioHistoryAsset,
  type MediaStudioHistoryCursor,
  type MediaStudioHistoryItem,
  type MediaStudioModel,
  type MediaStudioReference,
  type MediaStudioVideoAudioDraft,
  type MediaStudioVideoHistoryCursor,
  type MediaStudioVideoHistoryItem,
  type MediaStudioVideoJobSnapshot,
  type MediaStudioVideoJobStatus,
  type MediaStudioVideoRatio,
  type MediaStudioVideoSize,
} from "../domain/mediaStudio";
import type { MediaStudioHistoryReference, MediaStudioPort } from "../ports/MediaStudioPort";

export interface MediaStudioTransientItem {
  source: "generatedWithoutPersistence";
  id: string;
  prompt: string;
  modelName: string;
  createdAtUnixMs: number;
  images: MediaStudioGeneratedAsset[];
}

export type MediaStudioDisplayItem = { source: "history"; item: MediaStudioHistoryItem } | MediaStudioTransientItem;

export interface OperationIdentity {
  ownerUserId: string;
  accountGeneration: number;
  presentationId: string;
  presentationGeneration: number;
  requestId: number;
}

export interface MediaStudioState {
  ownerUserId: string | null;
  accountGeneration: number;
  presentationId: string | null;
  presentationGeneration: number;
  requestSequence: number;
  models: MediaStudioModel[];
  imageModels: MediaStudioModel[];
  textModels: MediaStudioModel[];
  selectedModelId: string | null;
  isLoadingModels: boolean;
  hasLoadedModels: boolean;
  modelsErrorMessage: string | null;
  activeModelsRequest: number | null;
  videoModels: MediaStudioModel[];
  selectedVideoModelId: string | null;
  history: MediaStudioHistoryItem[];
  transientItems: MediaStudioTransientItem[];
  historyCursor: MediaStudioHistoryCursor | null;
  unreadableHistoryCount: number;
  isLoadingHistory: boolean;
  hasLoadedHistory: boolean;
  isLoadingOlderHistory: boolean;
  historyErrorMessage: string | null;
  activeHistoryRequest: number | null;
  activeOlderHistoryRequest: number | null;
  videoHistory: MediaStudioVideoHistoryItem[];
  videoHistoryCursor: MediaStudioVideoHistoryCursor | null;
  unreadableVideoHistoryCount: number;
  isLoadingVideoHistory: boolean;
  hasLoadedVideoHistory: boolean;
  isLoadingOlderVideoHistory: boolean;
  videoHistoryErrorMessage: string | null;
  activeVideoHistoryRequest: number | null;
  activeOlderVideoHistoryRequest: number | null;
  prompt: string;
  size: string;
  count: number;
  references: MediaStudioReference[];
  isImportingReferences: boolean;
  referenceErrorMessages: string[];
  activeReferenceRequest: number | null;
  isGenerating: boolean;
  activeGenerationRequest: number | null;
  generationErrorMessage: string | null;
  persistenceWarning: string | null;
  videoPrompt: string;
  videoSize: MediaStudioVideoSize;
  videoSeconds: number;
  videoRatio: MediaStudioVideoRatio;
  videoInputImage: MediaStudioReference | null;
  videoReferenceAudio: MediaStudioVideoAudioDraft | null;
  isImportingVideoInput: boolean;
  isImportingVideoAudio: boolean;
  videoInputErrorMessage: string | null;
  activeVideoInputRequest: number | null;
  activeVideoAudioRequest: number | null;
  isRecoveringVideo: boolean;
  isGeneratingVideo: boolean;
  videoJob: MediaStudioVideoJobSnapshot | null;
  videoGenerationErrorMessage: string | null;
  activeVideoGenerationRequest: number | null;
  activeVideoPollRequest: number | null;
  activeVideoClientRequestId: string | null;
  activate(port: MediaStudioPort, ownerUserId: string): Promise<void>;
  refreshModels(port: MediaStudioPort): Promise<void>;
  refreshHistory(port: MediaStudioPort): Promise<void>;
  loadOlderHistory(port: MediaStudioPort): Promise<void>;
  refreshVideoHistory(port: MediaStudioPort): Promise<void>;
  loadOlderVideoHistory(port: MediaStudioPort): Promise<void>;
  mergeWorkflowResults(
    ownerUserId: string,
    images: MediaStudioHistoryItem[],
    videos: MediaStudioVideoHistoryItem[],
  ): void;
  setSelectedModel(modelId: string): void;
  setPrompt(prompt: string): void;
  setSize(size: string): void;
  setCount(count: number): void;
  pickReferences(port: MediaStudioPort): Promise<void>;
  addHistoryReferences(port: MediaStudioPort, assets: MediaStudioHistoryReference[]): Promise<void>;
  removeReference(port: MediaStudioPort, referenceId: string): Promise<void>;
  generate(port: MediaStudioPort): Promise<void>;
  dismissGenerationError(): void;
  dismissHistoryFeedback(): void;
  dismissReferenceErrors(): void;
  setSelectedVideoModel(modelId: string): void;
  setVideoPrompt(prompt: string): void;
  setVideoSize(size: MediaStudioVideoSize): void;
  setVideoSeconds(seconds: number): void;
  setVideoRatio(ratio: MediaStudioVideoRatio): void;
  pickVideoInputImage(port: MediaStudioPort): Promise<void>;
  addHistoryVideoInput(port: MediaStudioPort, asset: MediaStudioHistoryReference): Promise<void>;
  removeVideoInputImage(port: MediaStudioPort): Promise<void>;
  pickVideoReferenceAudio(port: MediaStudioPort): Promise<void>;
  removeVideoReferenceAudio(port: MediaStudioPort): Promise<void>;
  generateVideo(port: MediaStudioPort): Promise<void>;
  pollVideo(port: MediaStudioPort): Promise<void>;
  cancelVideo(port: MediaStudioPort): Promise<void>;
  dismissVideoError(): void;
  dismissVideoHistoryFeedback(): void;
  deactivate(port: MediaStudioPort): void;
  reset(port: MediaStudioPort): void;
}

export type StoreGet = () => MediaStudioState;
export type StoreSet = (
  partial: Partial<MediaStudioState> | ((state: MediaStudioState) => Partial<MediaStudioState>),
) => void;

let fallbackUuidSequence = 0;
export function canGenerateMediaStudioImage(state: MediaStudioState) {
  return (
    state.ownerUserId != null &&
    state.presentationId != null &&
    !state.isGenerating &&
    !state.isLoadingHistory &&
    !state.isImportingReferences &&
    state.selectedModelId != null &&
    state.imageModels.some((model) => model.id === state.selectedModelId) &&
    state.prompt.trim().length > 0
  );
}

export function canGenerateMediaStudioVideo(state: MediaStudioState) {
  return (
    state.ownerUserId != null &&
    state.presentationId != null &&
    !state.isRecoveringVideo &&
    !state.isGeneratingVideo &&
    !state.isImportingVideoInput &&
    !state.isImportingVideoAudio &&
    state.selectedVideoModelId != null &&
    state.videoModels.some((model) => model.id === state.selectedVideoModelId) &&
    state.videoPrompt.trim().length > 0
  );
}

export type MediaStudioVideoCanvasState =
  | { kind: "empty" }
  | { kind: "progress"; status: "submitting" | MediaStudioVideoJobStatus; percent: number | null }
  | { kind: "review"; message: string }
  | { kind: "failed"; message: string }
  | { kind: "result"; item: MediaStudioVideoHistoryItem };

export function mediaStudioVideoCanvasState(state: MediaStudioState): MediaStudioVideoCanvasState {
  if (state.isGeneratingVideo) {
    return {
      kind: "progress",
      status: state.videoJob?.status ?? "submitting",
      percent: state.videoJob?.percent ?? null,
    };
  }
  if (state.videoJob?.status === "submission_uncertain") {
    return { kind: "review", message: state.videoJob.errorMessage ?? "视频任务需要人工核对，客户端不会自动重新提交。" };
  }
  if (state.videoJob?.status === "failed") {
    return {
      kind: "failed",
      message: state.videoJob.errorMessage ?? state.videoGenerationErrorMessage ?? "视频生成失败。",
    };
  }
  const item = state.videoJob?.result ?? state.videoHistory[0];
  return item ? { kind: "result", item } : { kind: "empty" };
}

export function mediaStudioDisplayItems(state: MediaStudioState): MediaStudioDisplayItem[] {
  return [...state.history.map((item) => ({ source: "history" as const, item })), ...state.transientItems].sort(
    (left, right) => {
      const leftTime = left.source === "history" ? left.item.createdAtUnixMs : left.createdAtUnixMs;
      const rightTime = right.source === "history" ? right.item.createdAtUnixMs : right.createdAtUnixMs;
      const leftId = left.source === "history" ? left.item.id : left.id;
      const rightId = right.source === "history" ? right.item.id : right.id;
      return rightTime - leftTime || rightId.localeCompare(leftId);
    },
  );
}

export function mediaStudioAssetPreviewUrl(asset: MediaStudioHistoryAsset | MediaStudioGeneratedAsset) {
  return "contentToken" in asset ? asset.previewUrl : generatedAssetPreviewUrl(asset);
}

export const supportedImageSizes = ["auto", "1024x1024", "1536x1024", "1024x1536"] as const;
export const supportedVideoSizes: MediaStudioVideoSize[] = ["768P", "2K"];
export const supportedVideoRatios: MediaStudioVideoRatio[] = ["16:9", "9:16", "1:1", "4:3", "3:4", "21:9"];

export function mergeReferences(current: MediaStudioReference[], incoming: MediaStudioReference[]) {
  const values = [...current];
  const ids = new Set(values.map((reference) => reference.id));
  for (const reference of incoming) {
    if (!ids.has(reference.id)) {
      values.push(reference);
      ids.add(reference.id);
    }
  }
  return values;
}

export function mergeHistory(current: MediaStudioHistoryItem[], incoming: MediaStudioHistoryItem[]) {
  const values = new Map<string, MediaStudioHistoryItem>();
  for (const item of [...current, ...incoming]) {
    if (!values.has(item.id)) values.set(item.id, item);
  }
  return sortedHistory([...values.values()]);
}

export function sortedHistory(items: MediaStudioHistoryItem[]) {
  return [...items].sort(
    (left, right) => right.createdAtUnixMs - left.createdAtUnixMs || right.id.localeCompare(left.id),
  );
}

export function mergeVideoHistory(current: MediaStudioVideoHistoryItem[], incoming: MediaStudioVideoHistoryItem[]) {
  const values = new Map<string, MediaStudioVideoHistoryItem>();
  for (const item of [...current, ...incoming]) {
    if (!values.has(item.id)) values.set(item.id, item);
  }
  return sortedVideoHistory([...values.values()]);
}

export function sortedVideoHistory(items: MediaStudioVideoHistoryItem[]) {
  return [...items].sort(
    (left, right) => right.createdAtUnixMs - left.createdAtUnixMs || right.id.localeCompare(left.id),
  );
}

export function mergeTransient(current: MediaStudioTransientItem[], incoming: MediaStudioTransientItem[]) {
  const values = new Map<string, MediaStudioTransientItem>();
  for (const item of [...current, ...incoming]) {
    if (!values.has(item.id)) values.set(item.id, item);
  }
  return [...values.values()].sort(
    (left, right) => right.createdAtUnixMs - left.createdAtUnixMs || right.id.localeCompare(left.id),
  );
}

export function authorizedHistoryReferences(history: MediaStudioHistoryItem[]) {
  return new Set(
    history.flatMap((item) =>
      item.images.map((asset) => historyReferenceKey({ recordId: item.id, contentToken: asset.contentToken })),
    ),
  );
}

export function uniqueHistoryReferences(assets: MediaStudioHistoryReference[]) {
  const values = new Map<string, MediaStudioHistoryReference>();
  for (const asset of assets) values.set(historyReferenceKey(asset), asset);
  return [...values.values()];
}

export function historyReferenceKey(asset: MediaStudioHistoryReference) {
  return `${asset.recordId}:${asset.contentToken}`;
}

export function unreadableHistoryMessage(count: number) {
  return count > 0 ? `有 ${count} 条记录无法读取，原文件已保留。` : null;
}

export function unreadableVideoHistoryMessage(count: number) {
  return count > 0 ? `有 ${count} 条视频记录无法读取，原文件已保留。` : null;
}

export function isSupportedVideoModel(model: MediaStudioModel) {
  return model.modelName.toLocaleLowerCase("en-US") === "minimax-h3";
}

export function newUuid() {
  const random = globalThis.crypto?.randomUUID?.();
  if (random) return random.toLowerCase();
  fallbackUuidSequence += 1;
  const tail = `${Date.now().toString(16)}${fallbackUuidSequence.toString(16)}`.slice(-12).padStart(12, "0");
  return `00000000-0000-4000-8000-${tail}`;
}

export function errorMessage(error: unknown, fallback: string) {
  if (error instanceof Error && error.message.trim()) return error.message;
  if (typeof error === "string" && error.trim()) return error;
  return fallback;
}

export const tooManyReferencesMessage = "参考图最多只能添加 8 张。";
