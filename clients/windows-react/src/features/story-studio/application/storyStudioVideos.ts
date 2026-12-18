import { type StoreApi } from "zustand";
import {
  type StoryStudioState,
  selectedProject,
  activeScope,
  sameScope,
  replaceProject,
  errorMessage,
} from "./storyStudioState";
import { runSegmentVideo } from "./storyStudioWatch";

export function videoActions(
  set: StoreApi<StoryStudioState>["setState"],
  get: StoreApi<StoryStudioState>["getState"],
) {
  return {
    async startVideo(storyPort, segmentId, size, userIdeas) {
      const scope = activeScope(get());
      const project = selectedProject(get());
      if (!scope || !project?.baseFingerprint || get().busy) return;
      const baseFingerprint = project.baseFingerprint;
      await runSegmentVideo(set, get, storyPort, scope, project.id, segmentId, () =>
        storyPort.startVideo({ ...scope, projectId: project.id, baseFingerprint, segmentId, size, userIdeas }),
      );
    },

    async resumeVideo(storyPort, segmentId) {
      const scope = activeScope(get());
      const project = selectedProject(get());
      if (!scope || !project) return;
      await runSegmentVideo(set, get, storyPort, scope, project.id, segmentId);
    },

    async updateVideoGuidance(storyPort, segmentId, mode) {
      const scope = activeScope(get());
      const project = selectedProject(get());
      if (!scope || !project?.baseFingerprint || get().busy) return;
      set({ busy: true, error: null });
      try {
        const saved = await storyPort.updateVideoGuidance({
          ...scope,
          projectId: project.id,
          baseFingerprint: project.baseFingerprint,
          segmentId,
          mode,
        });
        if (!sameScope(get(), scope)) return;
        set((state) => ({ projects: replaceProject(state.projects, saved), busy: false }));
      } catch (error) {
        if (!sameScope(get(), scope)) return;
        set({ busy: false, error: errorMessage(error, "视频引导方式保存失败。") });
      }
    },

    async archiveCompletedVideo(storyPort, segmentId, useSourceVideo) {
      const scope = activeScope(get());
      const project = selectedProject(get());
      if (!scope || !project?.baseFingerprint || get().busy) return;
      set({ busy: true, error: null });
      try {
        const saved = await storyPort.archiveCompletedVideo({
          ...scope,
          projectId: project.id,
          baseFingerprint: project.baseFingerprint,
          segmentId,
          useSourceVideo,
        });
        if (!sameScope(get(), scope)) return;
        set((state) => ({ projects: replaceProject(state.projects, saved), busy: false }));
      } catch (error) {
        if (!sameScope(get(), scope)) return;
        set({ busy: false, error: errorMessage(error, "完成视频归档失败。") });
      }
    },

    async allowVideoRetry(storyPort, segmentId) {
      const scope = activeScope(get());
      const project = selectedProject(get());
      if (!scope || !project?.baseFingerprint || get().busy) return;
      set({ busy: true, error: null });
      try {
        const saved = await storyPort.allowVideoRetry({
          ...scope,
          projectId: project.id,
          baseFingerprint: project.baseFingerprint,
          segmentId,
        });
        if (!sameScope(get(), scope)) return;
        set((state) => ({ projects: replaceProject(state.projects, saved), busy: false }));
      } catch (error) {
        if (!sameScope(get(), scope)) return;
        set({ busy: false, error: errorMessage(error, "视频任务无法解锁重试。") });
      }
    },
  } satisfies Pick<
    StoryStudioState,
    "startVideo" | "resumeVideo" | "updateVideoGuidance" | "archiveCompletedVideo" | "allowVideoRetry"
  >;
}
