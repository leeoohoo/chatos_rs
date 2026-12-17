import { afterEach, expect, it, vi } from "vitest";
import { useStoryStudioStore } from "../application/storyStudioStore";
import { mediaPort, port, project } from "./StoryStudioViewFixtures";

const state = useStoryStudioStore.getState;

afterEach(() => {
  state().deactivate(port());
  vi.useRealTimers();
});

it("disposes late subscription registrations even when the presentation closed first", async () => {
  let resolve!: (stop: () => void) => void;
  const pending = new Promise<() => void>((accept) => { resolve = accept; });
  const stop = vi.fn();
  const adapter = port({
    watchPlanning: () => pending,
    watchVideoGeneration: () => pending,
    watchMediaBatches: () => pending,
  });
  await state().activate(adapter, mediaPort(), "alice");
  state().deactivate(adapter);
  resolve(stop);
  await pending;
  expect(stop).toHaveBeenCalledTimes(3);
});

it("owns one poll per segment and discards a late error after a project switch", async () => {
  vi.useFakeTimers();
  let reject!: (reason: Error) => void;
  const pending = new Promise<never>((_, fail) => { reject = fail; });
  const other = { ...project(), id: "other" };
  const adapter = port({
    loadProjects: async () => ({ items: [project(), other], nextCursor: null, unreadableCount: 0 }),
    loadProject: async () => other,
    pollVideo: vi.fn(() => pending),
  });
  await state().activate(adapter, mediaPort(), "alice");
  await Promise.all([
    state().startVideo(adapter, "segment", "768P", ""),
    state().startVideo(adapter, "segment", "768P", ""),
  ]);
  await state().resumeVideo(adapter, "segment");
  expect(adapter.startVideo).toHaveBeenCalledTimes(1);
  expect(adapter.pollVideo).not.toHaveBeenCalled();
  await vi.advanceTimersByTimeAsync(10_000);
  expect(adapter.pollVideo).toHaveBeenCalledTimes(1);
  await state().selectProject(adapter, other.id);
  reject(new Error("previous project"));
  await vi.advanceTimersByTimeAsync(30_000);
  expect(adapter.pollVideo).toHaveBeenCalledTimes(1);
  expect(state().error).toBeNull();
  expect(state().videoProgress).toEqual({});
});
