import { type StoreApi } from "zustand";
import {
  type StoryStudioState,
  selectedProject,
  activeScope,
  sameScope,
  replaceProject,
  replacePlanningRun,
  mergePlanningRuns,
  replaceMediaBatch,
  mergeMediaBatches,
  withoutKey,
  errorMessage,
} from "./storyStudioState";
import { planningProgressFromRun } from "./storyStudioWatch";

export function planningActions(
  set: StoreApi<StoryStudioState>["setState"],
  get: StoreApi<StoryStudioState>["getState"],
) {
  return {
    async startPlanning(storyPort, stage, targetIds, userIdeas) {
      const scope = activeScope(get());
      const project = selectedProject(get());
      if (!scope || !project || get().busy) return;
      set((state) => ({
        busy: true,
        error: null,
        planningProgress: {
          ...state.planningProgress,
          [project.id]: {
            runId: null,
            projectId: project.id,
            stage,
            status: "ready",
            stopReason: null,
            modelCalls: 0,
            updatedAtUnixMs: Date.now(),
          },
        },
      }));
      try {
        const planned = await storyPort.startPlanning({
          ...scope,
          projectId: project.id,
          stage,
          targetIds,
          userIdeas,
        });
        if (!sameScope(get(), scope)) return;
        set((state) => ({
          projects: planned ? replaceProject(state.projects, planned) : state.projects,
          busy: false,
        }));
      } catch (error) {
        if (!sameScope(get(), scope)) return;
        set({ busy: false, error: errorMessage(error, "剧情规划没有完成。") });
      } finally {
        if (sameScope(get(), scope)) void get().loadPlanningHistory(storyPort, project.id);
      }
    },

    async loadPlanningHistory(storyPort, projectId) {
      const scope = activeScope(get());
      if (!scope) return;
      try {
        const page = await storyPort.loadPlanningHistory({ ...scope, projectId, limit: 20 });
        if (!sameScope(get(), scope)) return;
        set((state) => ({
          projects: page.recoveredProject ? replaceProject(state.projects, page.recoveredProject) : state.projects,
          planningRuns: { ...state.planningRuns, [projectId]: page.runs },
          planningHistoryUnreadable: {
            ...state.planningHistoryUnreadable,
            [projectId]: page.unreadableCount,
          },
          planningHistoryNextCursor: {
            ...state.planningHistoryNextCursor,
            [projectId]: page.nextCursor,
          },
        }));
      } catch (error) {
        if (!sameScope(get(), scope)) return;
        set({ error: errorMessage(error, "剧情规划历史暂时无法读取。") });
      }
    },

    async loadMorePlanningHistory(storyPort, projectId) {
      const scope = activeScope(get());
      const cursor = get().planningHistoryNextCursor[projectId];
      if (!scope || !cursor) return;
      try {
        const page = await storyPort.loadPlanningHistory({
          ...scope,
          projectId,
          after: cursor,
          limit: 20,
        });
        if (!sameScope(get(), scope)) return;
        set((state) => ({
          projects: page.recoveredProject ? replaceProject(state.projects, page.recoveredProject) : state.projects,
          planningRuns: {
            ...state.planningRuns,
            [projectId]: mergePlanningRuns(state.planningRuns[projectId] ?? [], page.runs),
          },
          planningHistoryUnreadable: {
            ...state.planningHistoryUnreadable,
            [projectId]: (state.planningHistoryUnreadable[projectId] ?? 0) + page.unreadableCount,
          },
          planningHistoryNextCursor: {
            ...state.planningHistoryNextCursor,
            [projectId]: page.nextCursor,
          },
        }));
      } catch (error) {
        if (!sameScope(get(), scope)) return;
        set({ error: errorMessage(error, "更早的剧情规划记录暂时无法读取。") });
      }
    },

    async resumePlanning(storyPort, projectId, runId) {
      const scope = activeScope(get());
      const run = get().planningRuns[projectId]?.find((value) => value.id === runId);
      if (!scope || !run || get().busy) return;
      set((state) => ({
        busy: true,
        error: null,
        planningProgress: {
          ...state.planningProgress,
          [projectId]: planningProgressFromRun(run),
        },
      }));
      try {
        const project = await storyPort.resumePlanning({ ...scope, projectId, runId });
        if (!sameScope(get(), scope)) return;
        set((state) => ({
          projects: project ? replaceProject(state.projects, project) : state.projects,
          busy: false,
        }));
      } catch (error) {
        if (!sameScope(get(), scope)) return;
        set({ busy: false, error: errorMessage(error, "剧情规划恢复失败。") });
      } finally {
        if (sameScope(get(), scope)) void get().loadPlanningHistory(storyPort, projectId);
      }
    },

    async abandonPlanning(storyPort, projectId, runId) {
      const scope = activeScope(get());
      if (!scope || get().busy) return;
      set({ busy: true, error: null });
      try {
        const run = await storyPort.abandonPlanning({ ...scope, projectId, runId });
        if (!sameScope(get(), scope)) return;
        set((state) => ({
          busy: false,
          planningRuns: {
            ...state.planningRuns,
            [projectId]: replacePlanningRun(state.planningRuns[projectId] ?? [], run),
          },
          planningProgress: withoutKey(state.planningProgress, projectId),
        }));
      } catch (error) {
        if (!sameScope(get(), scope)) return;
        set({ busy: false, error: errorMessage(error, "剧情规划草稿无法放弃。") });
      }
    },

    async loadMediaBatchHistory(storyPort, projectId) {
      const scope = activeScope(get());
      if (!scope) return;
      try {
        const page = await storyPort.loadMediaBatchHistory({ ...scope, projectId, limit: 20 });
        if (!sameScope(get(), scope)) return;
        set((state) => ({
          mediaBatches: { ...state.mediaBatches, [projectId]: page.batches },
          mediaBatchHistoryUnreadable: {
            ...state.mediaBatchHistoryUnreadable,
            [projectId]: page.unreadableCount,
          },
          mediaBatchHistoryNextCursor: {
            ...state.mediaBatchHistoryNextCursor,
            [projectId]: page.nextCursor,
          },
        }));
      } catch (error) {
        if (!sameScope(get(), scope)) return;
        set({ error: errorMessage(error, "批量制作历史暂时无法读取。") });
      }
    },

    async loadMoreMediaBatchHistory(storyPort, projectId) {
      const scope = activeScope(get());
      const cursor = get().mediaBatchHistoryNextCursor[projectId];
      if (!scope || !cursor) return;
      try {
        const page = await storyPort.loadMediaBatchHistory({
          ...scope,
          projectId,
          after: cursor,
          limit: 20,
        });
        if (!sameScope(get(), scope)) return;
        set((state) => ({
          mediaBatches: {
            ...state.mediaBatches,
            [projectId]: mergeMediaBatches(state.mediaBatches[projectId] ?? [], page.batches),
          },
          mediaBatchHistoryUnreadable: {
            ...state.mediaBatchHistoryUnreadable,
            [projectId]: (state.mediaBatchHistoryUnreadable[projectId] ?? 0) + page.unreadableCount,
          },
          mediaBatchHistoryNextCursor: {
            ...state.mediaBatchHistoryNextCursor,
            [projectId]: page.nextCursor,
          },
        }));
      } catch (error) {
        if (!sameScope(get(), scope)) return;
        set({ error: errorMessage(error, "更早的批量制作记录暂时无法读取。") });
      }
    },

    async startMediaBatch(storyPort, preparation, userIdeas) {
      const scope = activeScope(get());
      const project = selectedProject(get());
      if (!scope || !project || project.id !== preparation.projectId || get().busy) return false;
      set({ busy: true, error: null });
      try {
        if (preparation.executionMode === "directVideos") {
          void storyPort
            .startDirectVideoQueue({ ...scope, preparation, userIdeas })
            .then((outcome) => {
              if (!sameScope(get(), scope)) return;
              set((state) => ({
                busy: false,
                projects: replaceProject(state.projects, outcome.project),
              }));
            })
            .catch((error: unknown) => {
              if (!sameScope(get(), scope)) return;
              set({ busy: false, error: errorMessage(error, "顺序视频队列已停止。") });
            });
          return true;
        }
        const batch = await storyPort.startMediaBatch({ ...scope, preparation, userIdeas });
        if (!sameScope(get(), scope)) return false;
        set((state) => ({
          mediaBatches: {
            ...state.mediaBatches,
            [project.id]: replaceMediaBatch(state.mediaBatches[project.id] ?? [], batch),
          },
        }));
        const outcome = await storyPort.resumeMediaBatch({
          ...scope,
          projectId: project.id,
          batchId: batch.id,
        });
        if (!sameScope(get(), scope)) return false;
        set((state) => ({
          busy: false,
          projects: replaceProject(state.projects, outcome.project),
          mediaBatches: {
            ...state.mediaBatches,
            [project.id]: replaceMediaBatch(state.mediaBatches[project.id] ?? [], outcome.batch),
          },
        }));
        return true;
      } catch (error) {
        if (!sameScope(get(), scope)) return false;
        set({ busy: false, error: errorMessage(error, "批量制作队列创建失败。") });
        return false;
      }
    },

    async resumeMediaBatch(storyPort, projectId, batchId) {
      const scope = activeScope(get());
      if (!scope || get().busy) return;
      set({ busy: true, error: null });
      try {
        const outcome = await storyPort.resumeMediaBatch({ ...scope, projectId, batchId });
        if (!sameScope(get(), scope)) return;
        set((state) => ({
          busy: false,
          projects: replaceProject(state.projects, outcome.project),
          mediaBatches: {
            ...state.mediaBatches,
            [projectId]: replaceMediaBatch(state.mediaBatches[projectId] ?? [], outcome.batch),
          },
        }));
      } catch (error) {
        if (!sameScope(get(), scope)) return;
        set({ busy: false, error: errorMessage(error, "制作批次无法恢复。") });
      }
    },

    async abandonMediaBatch(storyPort, projectId, batchId) {
      const scope = activeScope(get());
      if (!scope || get().busy) return;
      set({ busy: true, error: null });
      try {
        const batch = await storyPort.abandonMediaBatch({ ...scope, projectId, batchId });
        if (!sameScope(get(), scope)) return;
        set((state) => ({
          busy: false,
          mediaBatches: {
            ...state.mediaBatches,
            [projectId]: replaceMediaBatch(state.mediaBatches[projectId] ?? [], batch),
          },
        }));
      } catch (error) {
        if (!sameScope(get(), scope)) return;
        set({ busy: false, error: errorMessage(error, "制作批次无法结束。") });
      }
    },
  } satisfies Pick<
    StoryStudioState,
    | "startPlanning"
    | "loadPlanningHistory"
    | "loadMorePlanningHistory"
    | "resumePlanning"
    | "abandonPlanning"
    | "loadMediaBatchHistory"
    | "loadMoreMediaBatchHistory"
    | "startMediaBatch"
    | "resumeMediaBatch"
    | "abandonMediaBatch"
  >;
}
