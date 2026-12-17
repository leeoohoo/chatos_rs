import type { StoryMediaBatchSnapshot, StoryPlanningRun } from "../domain/storyStudio";

export const EMPTY_STORY_BATCHES: StoryMediaBatchSnapshot[] = [];
export const EMPTY_PLANNING_RUNS: StoryPlanningRun[] = [];

export function progressLabel(status: string, percent: number | null) {
  const label = status === "submitting" ? "正在提交" : status === "checking" ? "正在查询" : "正在生成";
  return percent == null ? label : `${label} ${Math.round(percent)}%`;
}
