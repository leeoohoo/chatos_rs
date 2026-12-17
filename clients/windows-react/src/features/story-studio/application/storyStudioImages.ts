import { type StoreApi } from "zustand";
import {
  type StoryStudioState,
  selectedProject,
  activeScope,
  sameScope,
  replaceProject,
  targetKey,
  errorMessage,
} from "./storyStudioState";

export function imageActions(
  set: StoreApi<StoryStudioState>["setState"],
  get: StoreApi<StoryStudioState>["getState"],
) {
  return {
    async importLocalImage(storyPort, target) {
      const scope = activeScope(get());
      const project = selectedProject(get());
      if (!scope || !project?.baseFingerprint || get().activeMediaTarget) return;
      const operation =
        target.kind === "resource"
          ? `import:resource:${target.resourceId}`
          : `import:frame:${target.segmentId}:${target.frameRole}`;
      set({ activeMediaTarget: operation, error: null });
      try {
        const saved = await storyPort.importLocalImage({
          ...scope,
          projectId: project.id,
          baseFingerprint: project.baseFingerprint,
          target,
        });
        if (!sameScope(get(), scope)) return;
        set((state) => ({
          projects: saved ? replaceProject(state.projects, saved) : state.projects,
          activeMediaTarget: null,
        }));
      } catch (error) {
        if (!sameScope(get(), scope)) return;
        set({ activeMediaTarget: null, error: errorMessage(error, "本机剧情图片导入失败。") });
      }
    },

    async loadStoryImageHistory(mediaPort) {
      const scope = activeScope(get());
      if (!scope || get().storyImageHistoryLoading) return;
      set({ storyImageHistoryLoading: true, error: null });
      try {
        const page = await mediaPort.loadImageHistory({ ownerUserId: scope.ownerUserId, limit: 40 });
        if (!sameScope(get(), scope)) return;
        set({ storyImageHistory: page.items, storyImageHistoryLoading: false });
      } catch (error) {
        if (!sameScope(get(), scope)) return;
        set({
          storyImageHistoryLoading: false,
          error: errorMessage(error, "AI 创作图片历史暂时无法读取。"),
        });
      }
    },

    async importHistoryImage(storyPort, target, recordId, contentToken) {
      const scope = activeScope(get());
      const project = selectedProject(get());
      if (!scope || !project?.baseFingerprint || get().activeMediaTarget) return;
      const operation =
        target.kind === "resource"
          ? `history:resource:${target.resourceId}`
          : `history:frame:${target.segmentId}:${target.frameRole}`;
      set({ activeMediaTarget: operation, error: null });
      try {
        const saved = await storyPort.importHistoryImage({
          ...scope,
          projectId: project.id,
          baseFingerprint: project.baseFingerprint,
          target,
          recordId,
          contentToken,
        });
        if (!sameScope(get(), scope)) return;
        set((state) => ({
          projects: replaceProject(state.projects, saved),
          activeMediaTarget: null,
        }));
      } catch (error) {
        if (!sameScope(get(), scope)) return;
        set({ activeMediaTarget: null, error: errorMessage(error, "创作历史图片导入失败。") });
      }
    },

    async updateSegmentDuration(storyPort, segmentId, seconds) {
      const scope = activeScope(get());
      const project = selectedProject(get());
      if (!scope || !project?.baseFingerprint || get().busy) return;
      set({ busy: true, error: null });
      try {
        const saved = await storyPort.updateSegmentDuration({
          ...scope,
          projectId: project.id,
          baseFingerprint: project.baseFingerprint,
          segmentId,
          seconds,
        });
        if (!sameScope(get(), scope)) return;
        set((state) => ({ projects: replaceProject(state.projects, saved), busy: false }));
      } catch (error) {
        if (!sameScope(get(), scope)) return;
        set({ busy: false, error: errorMessage(error, "分段时长保存失败。") });
      }
    },

    async updateSegment(storyPort, segment) {
      const scope = activeScope(get());
      const project = selectedProject(get());
      if (!scope || !project?.baseFingerprint || get().busy) return false;
      set({ busy: true, error: null });
      try {
        const saved = await storyPort.updateSegment({
          ...scope,
          projectId: project.id,
          baseFingerprint: project.baseFingerprint,
          segment,
        });
        if (!sameScope(get(), scope)) return false;
        set((state) => ({ projects: replaceProject(state.projects, saved), busy: false }));
        return true;
      } catch (error) {
        if (!sameScope(get(), scope)) return false;
        set({ busy: false, error: errorMessage(error, "剧情分段保存失败。") });
        return false;
      }
    },

    async updateSegmentStructure(storyPort, input) {
      const scope = activeScope(get());
      const project = selectedProject(get());
      if (!scope || !project?.baseFingerprint || get().busy) return null;
      set({ busy: true, error: null });
      try {
        const saved = await storyPort.updateSegmentStructure({
          ...scope,
          projectId: project.id,
          baseFingerprint: project.baseFingerprint,
          ...input,
        });
        if (!sameScope(get(), scope)) return null;
        set((state) => ({ projects: replaceProject(state.projects, saved), busy: false }));
        return saved;
      } catch (error) {
        if (!sameScope(get(), scope)) return null;
        set({ busy: false, error: errorMessage(error, "剧情结构保存失败。") });
        return null;
      }
    },

    async allowImageRetry(storyPort, target) {
      const scope = activeScope(get());
      const project = selectedProject(get());
      if (!scope || !project?.baseFingerprint || get().activeMediaTarget) return;
      set({ activeMediaTarget: "image-retry", error: null });
      try {
        const saved = await storyPort.allowImageRetry({
          ...scope,
          projectId: project.id,
          baseFingerprint: project.baseFingerprint,
          target,
        });
        if (!sameScope(get(), scope)) return;
        set((state) => ({
          projects: replaceProject(state.projects, saved),
          activeMediaTarget: null,
        }));
      } catch (error) {
        if (!sameScope(get(), scope)) return;
        set({ activeMediaTarget: null, error: errorMessage(error, "图片任务无法解锁重试。") });
      }
    },

    async generateAssetImage(storyPort, resourceId, userIdeas) {
      const scope = activeScope(get());
      const project = selectedProject(get());
      if (!scope || !project?.baseFingerprint || get().activeMediaTarget) return;
      set({ activeMediaTarget: `resource:${resourceId}`, error: null });
      try {
        const saved = await storyPort.generateAssetImage({
          ...scope,
          projectId: project.id,
          baseFingerprint: project.baseFingerprint,
          resourceId,
          userIdeas,
        });
        if (!sameScope(get(), scope)) return;
        set((state) => ({
          projects: replaceProject(state.projects, saved),
          activeMediaTarget: null,
        }));
      } catch (error) {
        if (!sameScope(get(), scope)) return;
        set({ activeMediaTarget: null, error: errorMessage(error, "剧情素材图片生成失败。") });
      }
    },

    async generateFrameImage(storyPort, segmentId, frameRole, referenceResourceIds, userIdeas) {
      const scope = activeScope(get());
      const project = selectedProject(get());
      if (!scope || !project?.baseFingerprint || get().activeMediaTarget) return;
      set({ activeMediaTarget: `frame:${segmentId}:${frameRole}`, error: null });
      try {
        const saved = await storyPort.generateFrameImage({
          ...scope,
          projectId: project.id,
          baseFingerprint: project.baseFingerprint,
          segmentId,
          frameRole,
          referenceResourceIds,
          userIdeas,
        });
        if (!sameScope(get(), scope)) return;
        set((state) => ({
          projects: replaceProject(state.projects, saved),
          activeMediaTarget: null,
        }));
      } catch (error) {
        if (!sameScope(get(), scope)) return;
        set({ activeMediaTarget: null, error: errorMessage(error, "剧情首尾帧生成失败。") });
      }
    },

    async confirmLatestResources(storyPort, resourceIds) {
      const scope = activeScope(get());
      const project = selectedProject(get());
      if (!scope || !project?.baseFingerprint || get().activeMediaTarget) return;
      set({ activeMediaTarget: "confirm:resources", error: null });
      try {
        const saved = await storyPort.confirmLatestResourceImages({
          ...scope,
          projectId: project.id,
          baseFingerprint: project.baseFingerprint,
          resourceIds,
        });
        if (!sameScope(get(), scope)) return;
        set((state) => ({ projects: replaceProject(state.projects, saved), activeMediaTarget: null }));
      } catch (error) {
        if (!sameScope(get(), scope)) return;
        set({ activeMediaTarget: null, error: errorMessage(error, "素材版本确认失败。") });
      }
    },

    async confirmImage(storyPort, target, imageId) {
      const scope = activeScope(get());
      const project = selectedProject(get());
      if (!scope || !project?.baseFingerprint || get().activeMediaTarget) return false;
      const key = targetKey(target);
      set({ activeMediaTarget: key, error: null });
      try {
        const saved = await storyPort.confirmImage({
          ...scope,
          projectId: project.id,
          baseFingerprint: project.baseFingerprint,
          target,
          imageId,
        });
        if (!sameScope(get(), scope)) return false;
        set((state) => ({
          projects: replaceProject(state.projects, saved),
          activeMediaTarget: state.activeMediaTarget === key ? null : state.activeMediaTarget,
        }));
        return true;
      } catch (error) {
        if (!sameScope(get(), scope)) return false;
        set({ activeMediaTarget: null, error: errorMessage(error, "图片版本确认失败。") });
        return false;
      }
    },

    async confirmLatestFrames(storyPort, segmentId, useLastFrame) {
      const scope = activeScope(get());
      const project = selectedProject(get());
      if (!scope || !project?.baseFingerprint || get().activeMediaTarget) return;
      set({ activeMediaTarget: `confirm:frames:${segmentId}`, error: null });
      try {
        const saved = await storyPort.confirmLatestFrames({
          ...scope,
          projectId: project.id,
          baseFingerprint: project.baseFingerprint,
          segmentId,
          useConfirmedLastFrameForVideo: useLastFrame,
        });
        if (!sameScope(get(), scope)) return;
        set((state) => ({ projects: replaceProject(state.projects, saved), activeMediaTarget: null }));
      } catch (error) {
        if (!sameScope(get(), scope)) return;
        set({ activeMediaTarget: null, error: errorMessage(error, "首尾帧版本确认失败。") });
      }
    },

    async clearLastFrame(storyPort, segmentId) {
      const scope = activeScope(get());
      const project = selectedProject(get());
      if (!scope || !project?.baseFingerprint || get().activeMediaTarget) return;
      const key = `frame:${segmentId}:last`;
      set({ activeMediaTarget: key, error: null });
      try {
        const saved = await storyPort.clearLastFrame({
          ...scope,
          projectId: project.id,
          baseFingerprint: project.baseFingerprint,
          segmentId,
        });
        if (!sameScope(get(), scope)) return;
        set((state) => ({
          projects: replaceProject(state.projects, saved),
          activeMediaTarget: state.activeMediaTarget === key ? null : state.activeMediaTarget,
        }));
      } catch (error) {
        if (!sameScope(get(), scope)) return;
        set({ activeMediaTarget: null, error: errorMessage(error, "尾帧取消失败。") });
      }
    },
  } satisfies Pick<
    StoryStudioState,
    | "importLocalImage"
    | "loadStoryImageHistory"
    | "importHistoryImage"
    | "updateSegmentDuration"
    | "updateSegment"
    | "updateSegmentStructure"
    | "allowImageRetry"
    | "generateAssetImage"
    | "generateFrameImage"
    | "confirmLatestResources"
    | "confirmImage"
    | "confirmLatestFrames"
    | "clearLastFrame"
  >;
}
