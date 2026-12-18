import type { MediaStudioHistoryItem, MediaStudioModel } from "../../media-studio/domain/mediaStudio";
import type { MediaStudioPort } from "../../media-studio/ports/MediaStudioPort";
import type {
  StoryMediaBatchPreparation,
  StoryMediaBatchSnapshot,
  StoryPlanningEvent,
  StoryPlanningRun,
  StoryProject,
  StoryProjectCursor,
} from "../domain/storyStudio";
import type { StoryImageImportTarget, StorySegmentEditDraft, StoryStudioPort } from "../ports/StoryStudioPort";

interface StoryVideoProgress {
  status: string;
  percent: number | null;
}

export interface StoryPlanningProgress {
  runId: string | null;
  projectId: string;
  stage: StoryPlanningEvent["run"]["stage"];
  status: StoryPlanningEvent["run"]["status"];
  stopReason: string | null;
  modelCalls: number;
  updatedAtUnixMs: number;
}

export interface StoryStudioState {
  ownerUserId: string | null;
  presentationId: string | null;
  projects: StoryProject[];
  projectNextCursor: StoryProjectCursor | null;
  selectedProjectId: string | null;
  models: MediaStudioModel[];
  storyImageHistory: MediaStudioHistoryItem[];
  storyImageHistoryLoading: boolean;
  loading: boolean;
  busy: boolean;
  error: string | null;
  unreadableCount: number;
  planningProgress: Record<string, StoryPlanningProgress>;
  planningRuns: Record<string, StoryPlanningRun[]>;
  planningHistoryUnreadable: Record<string, number>;
  planningHistoryNextCursor: Record<string, StoryProjectCursor | null>;
  mediaBatches: Record<string, StoryMediaBatchSnapshot[]>;
  mediaBatchHistoryUnreadable: Record<string, number>;
  mediaBatchHistoryNextCursor: Record<string, StoryProjectCursor | null>;
  videoProgress: Record<string, StoryVideoProgress>;
  activeMediaTarget: string | null;
  activate(storyPort: StoryStudioPort, mediaPort: MediaStudioPort, ownerUserId: string): Promise<void>;
  deactivate(storyPort: StoryStudioPort): void;
  selectProject(storyPort: StoryStudioPort, projectId: string): Promise<void>;
  loadMoreProjects(storyPort: StoryStudioPort): Promise<void>;
  createProject(
    storyPort: StoryStudioPort,
    input: {
      title: string;
      description: string;
      textModelId: string;
      imageModelId: string;
      videoModelId: string;
    },
  ): Promise<void>;
  updateProjectSettings(
    storyPort: StoryStudioPort,
    input: {
      title: string;
      description: string;
      textModelId: string;
      imageModelId: string;
      videoModelId: string;
    },
  ): Promise<boolean>;
  saveSource(
    storyPort: StoryStudioPort,
    input: {
      source: string;
      style: string;
      ratio: string;
    },
  ): Promise<void>;
  updateResourcePrompt(storyPort: StoryStudioPort, resourceId: string, prompt: string): Promise<boolean>;
  startPlanning(
    storyPort: StoryStudioPort,
    stage: "outline" | "refine",
    targetIds: string[],
    userIdeas: string,
  ): Promise<void>;
  loadPlanningHistory(storyPort: StoryStudioPort, projectId: string): Promise<void>;
  loadMorePlanningHistory(storyPort: StoryStudioPort, projectId: string): Promise<void>;
  resumePlanning(storyPort: StoryStudioPort, projectId: string, runId: string): Promise<void>;
  abandonPlanning(storyPort: StoryStudioPort, projectId: string, runId: string): Promise<void>;
  loadMediaBatchHistory(storyPort: StoryStudioPort, projectId: string): Promise<void>;
  loadMoreMediaBatchHistory(storyPort: StoryStudioPort, projectId: string): Promise<void>;
  startMediaBatch(
    storyPort: StoryStudioPort,
    preparation: StoryMediaBatchPreparation,
    userIdeas: string,
  ): Promise<boolean>;
  resumeMediaBatch(storyPort: StoryStudioPort, projectId: string, batchId: string): Promise<void>;
  abandonMediaBatch(storyPort: StoryStudioPort, projectId: string, batchId: string): Promise<void>;
  importLocalImage(storyPort: StoryStudioPort, target: StoryImageImportTarget): Promise<void>;
  loadStoryImageHistory(mediaPort: MediaStudioPort): Promise<void>;
  importHistoryImage(
    storyPort: StoryStudioPort,
    target: StoryImageImportTarget,
    recordId: string,
    contentToken: string,
  ): Promise<void>;
  updateSegmentDuration(storyPort: StoryStudioPort, segmentId: string, seconds: number): Promise<void>;
  updateSegment(storyPort: StoryStudioPort, segment: StorySegmentEditDraft): Promise<boolean>;
  updateSegmentStructure(
    storyPort: StoryStudioPort,
    input: {
      operation: "add" | "delete" | "move";
      segmentId?: string | null;
      offset?: -1 | 1 | null;
    },
  ): Promise<StoryProject | null>;
  allowImageRetry(storyPort: StoryStudioPort, target: StoryImageImportTarget): Promise<void>;
  generateAssetImage(storyPort: StoryStudioPort, resourceId: string, userIdeas: string): Promise<void>;
  generateFrameImage(
    storyPort: StoryStudioPort,
    segmentId: string,
    frameRole: "first" | "last",
    referenceResourceIds: string[],
    userIdeas: string,
  ): Promise<void>;
  confirmLatestResources(storyPort: StoryStudioPort, resourceIds: string[]): Promise<void>;
  confirmImage(storyPort: StoryStudioPort, target: StoryImageImportTarget, imageId: string): Promise<boolean>;
  confirmLatestFrames(storyPort: StoryStudioPort, segmentId: string, useLastFrame: boolean): Promise<void>;
  clearLastFrame(storyPort: StoryStudioPort, segmentId: string): Promise<void>;
  startVideo(storyPort: StoryStudioPort, segmentId: string, size: "768P" | "2K", userIdeas: string): Promise<void>;
  resumeVideo(storyPort: StoryStudioPort, segmentId: string): Promise<void>;
  updateVideoGuidance(
    storyPort: StoryStudioPort,
    segmentId: string,
    mode: "first_frame" | "first_and_last_frames" | "previous_video" | "source_video",
  ): Promise<void>;
  archiveCompletedVideo(storyPort: StoryStudioPort, segmentId: string, useSourceVideo: boolean): Promise<void>;
  allowVideoRetry(storyPort: StoryStudioPort, segmentId: string): Promise<void>;
  clearError(): void;
}

export function selectedProject(state: StoryStudioState) {
  return state.projects.find((project) => project.id === state.selectedProjectId) ?? null;
}

export function activeScope(state: StoryStudioState) {
  return state.ownerUserId && state.presentationId
    ? { ownerUserId: state.ownerUserId, presentationId: state.presentationId }
    : null;
}

export function sameScope(state: StoryStudioState, scope: { ownerUserId: string; presentationId: string }) {
  return state.ownerUserId === scope.ownerUserId && state.presentationId === scope.presentationId;
}

export function replaceProject(projects: StoryProject[], project: StoryProject) {
  return projects.map((value) => (value.id === project.id ? project : value));
}

export function targetKey(target: StoryImageImportTarget) {
  return target.kind === "resource"
    ? `confirm:resource:${target.resourceId}`
    : `confirm:frame:${target.segmentId}:${target.frameRole}`;
}

export function mergeProjects(current: StoryProject[], incoming: StoryProject[]) {
  const byId = new Map(current.map((project) => [project.id, project]));
  for (const project of incoming) byId.set(project.id, project);
  return [...byId.values()];
}

export function replacePlanningRun(runs: StoryPlanningRun[], run: StoryPlanningRun) {
  return [run, ...runs.filter((value) => value.id !== run.id)].sort(
    (left, right) => right.updatedAtUnixMs - left.updatedAtUnixMs,
  );
}

export function mergePlanningRuns(current: StoryPlanningRun[], incoming: StoryPlanningRun[]) {
  return incoming.reduce(replacePlanningRun, current);
}

export function replaceMediaBatch(batches: StoryMediaBatchSnapshot[], batch: StoryMediaBatchSnapshot) {
  return [batch, ...batches.filter((value) => value.id !== batch.id)].sort(
    (left, right) => right.updatedAtUnixMs - left.updatedAtUnixMs,
  );
}

export function mergeMediaBatches(current: StoryMediaBatchSnapshot[], incoming: StoryMediaBatchSnapshot[]) {
  return incoming.reduce(replaceMediaBatch, current);
}

export function withoutKey<T>(values: Record<string, T>, key: string) {
  const next = { ...values };
  delete next[key];
  return next;
}

export function errorMessage(error: unknown, fallback: string) {
  if (typeof error === "string" && error.trim()) return error;
  if (error instanceof Error && error.message.trim()) return error.message;
  return fallback;
}
