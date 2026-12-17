import { create } from "zustand";
import {
  type StoryStudioState,
  selectedProject,
  activeScope,
  sameScope,
  replaceProject,
  mergeProjects,
  errorMessage,
} from "./storyStudioState";
import { nextActivation, isActive, installWatches, clearVideoPolls } from "./storyStudioWatch";
import { planningActions } from "./storyStudioPlanning";
import { imageActions } from "./storyStudioImages";
import { videoActions } from "./storyStudioVideos";
export { type StoryPlanningProgress } from "./storyStudioState";

function emptyStoryState() {
  return {
    ownerUserId: null,
    presentationId: null,
    projects: [],
    projectNextCursor: null,
    selectedProjectId: null,
    models: [],
    storyImageHistory: [],
    storyImageHistoryLoading: false,
    loading: false,
    busy: false,
    error: null,
    unreadableCount: 0,
    planningProgress: {},
    planningRuns: {},
    planningHistoryUnreadable: {},
    planningHistoryNextCursor: {},
    mediaBatches: {},
    mediaBatchHistoryUnreadable: {},
    mediaBatchHistoryNextCursor: {},
    videoProgress: {},
    activeMediaTarget: null,
  };
}

export const useStoryStudioStore = create<StoryStudioState>((set, get) => ({
  ...emptyStoryState(),

  async activate(storyPort, mediaPort, ownerUserId) {
    const sequence = nextActivation();
    const previous = activeScope(get());
    if (previous) void storyPort.discardPresentation(previous).catch(() => undefined);
    const presentationId = crypto.randomUUID();
    set({ ...emptyStoryState(), ownerUserId, presentationId, loading: true });
    installWatches(storyPort, { ownerUserId, presentationId }, sequence, set, get);
    try {
      const [page, models] = await Promise.all([
        storyPort.loadProjects({ ownerUserId, presentationId, limit: 80 }),
        mediaPort.listModels(ownerUserId),
      ]);
      if (!isActive(get(), sequence, ownerUserId, presentationId)) return;
      set({
        projects: page.items,
        projectNextCursor: page.nextCursor,
        selectedProjectId: page.items[0]?.id ?? null,
        models,
        loading: false,
        unreadableCount: page.unreadableCount,
      });
      if (page.items[0]) {
        void get().loadPlanningHistory(storyPort, page.items[0].id);
        void get().loadMediaBatchHistory(storyPort, page.items[0].id);
      }
    } catch (error) {
      if (!isActive(get(), sequence, ownerUserId, presentationId)) return;
      set({ loading: false, error: errorMessage(error, "剧情项目暂时无法读取。") });
    }
  },

  deactivate(storyPort) {
    nextActivation();
    const { ownerUserId, presentationId } = get();
    set(emptyStoryState());
    if (ownerUserId && presentationId) {
      void storyPort.discardPresentation({ ownerUserId, presentationId }).catch(() => undefined);
    }
  },

  async selectProject(storyPort, projectId) {
    const scope = activeScope(get());
    if (!scope) return;
    if (get().selectedProjectId !== projectId) {
      clearVideoPolls();
      set({ videoProgress: {} });
    }
    set({ selectedProjectId: projectId, loading: true, error: null });
    try {
      const project = await storyPort.loadProject({ ...scope, projectId });
      if (!sameScope(get(), scope) || get().selectedProjectId !== projectId) return;
      set((state) => ({ projects: replaceProject(state.projects, project), loading: false }));
      void get().loadPlanningHistory(storyPort, projectId);
      void get().loadMediaBatchHistory(storyPort, projectId);
    } catch (error) {
      if (!sameScope(get(), scope) || get().selectedProjectId !== projectId) return;
      set({ loading: false, error: errorMessage(error, "剧情项目暂时无法打开。") });
    }
  },

  async loadMoreProjects(storyPort) {
    const scope = activeScope(get());
    const cursor = get().projectNextCursor;
    if (!scope || !cursor || get().loading) return;
    set({ loading: true, error: null });
    try {
      const page = await storyPort.loadProjects({ ...scope, after: cursor, limit: 80 });
      if (!sameScope(get(), scope)) return;
      set((state) => ({
        projects: mergeProjects(state.projects, page.items),
        projectNextCursor: page.nextCursor,
        unreadableCount: state.unreadableCount + page.unreadableCount,
        loading: false,
      }));
    } catch (error) {
      if (!sameScope(get(), scope)) return;
      set({ loading: false, error: errorMessage(error, "更早的剧情项目暂时无法读取。") });
    }
  },

  async createProject(storyPort, input) {
    const scope = activeScope(get());
    if (!scope || get().busy) return;
    set({ busy: true, error: null });
    try {
      const project = await storyPort.createProject({ ...scope, ...input });
      if (!sameScope(get(), scope)) return;
      clearVideoPolls();
      set((state) => ({
        videoProgress: {},
        projects: [project, ...state.projects.filter((value) => value.id !== project.id)],
        selectedProjectId: project.id,
        busy: false,
      }));
    } catch (error) {
      if (!sameScope(get(), scope)) return;
      set({ busy: false, error: errorMessage(error, "剧情项目创建失败。") });
    }
  },

  async updateProjectSettings(storyPort, input) {
    const scope = activeScope(get());
    const project = selectedProject(get());
    if (!scope || !project || get().busy) return false;
    set({ busy: true, error: null });
    try {
      const saved = await storyPort.updateProjectSettings({
        ...scope,
        projectId: project.id,
        ...input,
      });
      if (!sameScope(get(), scope)) return false;
      set((state) => ({ projects: replaceProject(state.projects, saved), busy: false }));
      return true;
    } catch (error) {
      if (!sameScope(get(), scope)) return false;
      set({ busy: false, error: errorMessage(error, "剧情设置保存失败。") });
      return false;
    }
  },

  async saveSource(storyPort, input) {
    const scope = activeScope(get());
    const project = selectedProject(get());
    if (!scope || !project?.baseFingerprint || get().busy) return;
    set({ busy: true, error: null });
    try {
      const saved = await storyPort.updateSource({
        ...scope,
        projectId: project.id,
        baseFingerprint: project.baseFingerprint,
        ...input,
      });
      if (!sameScope(get(), scope)) return;
      set((state) => ({ projects: replaceProject(state.projects, saved), busy: false }));
    } catch (error) {
      if (!sameScope(get(), scope)) return;
      set({ busy: false, error: errorMessage(error, "剧情原文保存失败。") });
    }
  },

  async updateResourcePrompt(storyPort, resourceId, prompt) {
    const scope = activeScope(get());
    const project = selectedProject(get());
    if (!scope || !project?.baseFingerprint || get().busy) return false;
    set({ busy: true, error: null });
    try {
      const saved = await storyPort.updateResourcePrompt({
        ...scope,
        projectId: project.id,
        baseFingerprint: project.baseFingerprint,
        resourceId,
        prompt,
      });
      if (!sameScope(get(), scope)) return false;
      set((state) => ({ projects: replaceProject(state.projects, saved), busy: false }));
      return true;
    } catch (error) {
      if (!sameScope(get(), scope)) return false;
      set({ busy: false, error: errorMessage(error, "素材描述保存失败。") });
      return false;
    }
  },

  ...planningActions(set, get),
  ...imageActions(set, get),
  ...videoActions(set, get),
  clearError() {
    set({ error: null });
  },
}));
