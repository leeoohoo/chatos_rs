import { type StoreApi } from "zustand";
import type {
  StoryMediaBatchEvent,
  StoryPlanningEvent,
  StoryPlanningRun,
  StoryVideoGenerationEvent,
} from "../domain/storyStudio";
import type { StoryStudioPort } from "../ports/StoryStudioPort";
import {
  type StoryPlanningProgress,
  type StoryStudioState,
  sameScope,
  replaceProject,
  replaceMediaBatch,
  withoutKey,
  errorMessage,
} from "./storyStudioState";

let activationSequence = 0;
type SetState = StoreApi<StoryStudioState>["setState"];
type GetState = StoreApi<StoryStudioState>["getState"];
type Scope = { ownerUserId: string; presentationId: string };

const subscriptions = new Set<() => void>();
const polls = new Map<string, { timer?: number }>();

export function clearVideoPolls() {
  for (const { timer } of polls.values()) window.clearTimeout(timer);
  polls.clear();
}

export function nextActivation() {
  ++activationSequence;
  clearVideoPolls();
  for (const stop of subscriptions) stop();
  subscriptions.clear();
  return activationSequence;
}

export function isActive(state: StoryStudioState, sequence: number, ownerUserId: string, presentationId: string) {
  return sequence === activationSequence && sameScope(state, { ownerUserId, presentationId });
}

export function planningProgress(event: StoryPlanningEvent): StoryPlanningProgress {
  return planningProgressFromRun(event.run);
}

export function planningProgressFromRun(run: StoryPlanningRun): StoryPlanningProgress {
  return {
    runId: run.id,
    projectId: run.projectId,
    stage: run.stage,
    status: run.status,
    stopReason: run.stopReason,
    modelCalls: run.modelCalls,
    updatedAtUnixMs: run.updatedAtUnixMs,
  };
}

export function installWatches(
  port: StoryStudioPort,
  scope: Scope,
  activation: number,
  set: SetState,
  get: GetState,
) {
  const active = () => isActive(get(), activation, scope.ownerUserId, scope.presentationId);
  async function watch<T>(
    register: (listener: (event: T) => void) => Promise<() => void>,
    receive: (event: T) => void,
    message: string,
  ) {
    try {
      const stop = await register((event) => {
        if (active()) receive(event);
      });
      if (active()) subscriptions.add(stop);
      else stop();
    } catch (error) {
      if (active()) set({ error: errorMessage(error, message) });
    }
  }
  void watch<StoryPlanningEvent>(
    (listener) => port.watchPlanning(scope, listener),
    (event) => {
      const progress = planningProgress(event);
      set((state) => {
        const current = state.planningProgress[progress.projectId];
        if (current?.runId && current.updatedAtUnixMs > progress.updatedAtUnixMs) return state;
        return { planningProgress: { ...state.planningProgress, [progress.projectId]: progress } };
      });
    },
    "剧情规划进度暂时无法接收。",
  );
  void watch<StoryMediaBatchEvent>(
    (listener) => port.watchMediaBatches(scope, listener),
    (event) =>
      set((state) => ({
        projects: replaceProject(state.projects, event.project),
        mediaBatches: {
          ...state.mediaBatches,
          [event.batch.projectId]: replaceMediaBatch(state.mediaBatches[event.batch.projectId] ?? [], event.batch),
        },
      })),
    "批量制作进度暂时无法接收。",
  );
  void watch<StoryVideoGenerationEvent>(
    (listener) => port.watchVideoGeneration(scope, listener),
    (event) => set((state) => ({ projects: replaceProject(state.projects, event.project) })),
    "剧情视频进度暂时无法接收。",
  );
}

export async function runSegmentVideo(
  set: SetState,
  get: GetState,
  port: StoryStudioPort,
  scope: Scope,
  projectId: string,
  segmentId: string,
  start?: () => ReturnType<StoryStudioPort["startVideo"]>,
) {
  const key = JSON.stringify([scope.presentationId, projectId, segmentId]);
  if (polls.has(key)) return;
  const task: { timer?: number } = {};
  polls.set(key, task);
  const current = () => polls.get(key) === task && sameScope(get(), scope) && get().selectedProjectId === projectId;
  const poll = () => port.pollVideo({ ...scope, projectId, segmentId });
  set((state) => ({
    error: null,
    videoProgress: {
      ...state.videoProgress,
      [segmentId]: { status: start ? "submitting" : "checking", percent: null },
    },
  }));

  async function advance(request: typeof poll, message: string) {
    if (!current()) return;
    try {
      const outcome = await request();
      if (!current()) return;
      if (outcome.project.id !== projectId) throw new Error("剧情视频任务与当前项目不匹配。");
      if (outcome.terminal) polls.delete(key);
      else task.timer = window.setTimeout(() => void advance(poll, "剧情视频状态查询失败。"), 10_000);
      set((state) => ({
        projects: replaceProject(state.projects, outcome.project),
        videoProgress: outcome.terminal
          ? withoutKey(state.videoProgress, segmentId)
          : { ...state.videoProgress, [segmentId]: { status: outcome.status, percent: outcome.percent } },
      }));
    } catch (error) {
      if (!current()) return;
      polls.delete(key);
      set((state) => ({
        error: errorMessage(error, message),
        videoProgress: withoutKey(state.videoProgress, segmentId),
      }));
    }
  }
  await advance(start ?? poll, start ? "剧情视频提交失败。" : "剧情视频任务无法恢复。");
}
