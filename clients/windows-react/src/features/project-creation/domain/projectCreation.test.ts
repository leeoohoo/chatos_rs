import { describe, expect, it } from "vitest";
import {
  canSubmitProject,
  createdLocalProjectSchema,
  projectDirectorySelectionSchema,
} from "./projectCreation";

describe("project creation domain", () => {
  it("keeps the browser contract opaque and never accepts an absolute path", () => {
    const selection = projectDirectorySelectionSchema.parse({
      selectionId: "folder-selection-1",
      directoryName: "repo",
    });
    expect(selection).toEqual({ selectionId: "folder-selection-1", directoryName: "repo" });
    expect("absolutePath" in selection).toBe(false);
    expect(createdLocalProjectSchema.parse({
      id: "project-1",
      name: "Local",
      revision: 1,
    })).toBeTruthy();
  });

  it("requires a selected folder and nonempty name", () => {
    const base = {
      selection: { selectionId: "selection-1", directoryName: "repo" },
      projectName: " Local ",
      isPicking: false,
      isSaving: false,
    };
    expect(canSubmitProject(base)).toBe(true);
    expect(canSubmitProject({ ...base, selection: null })).toBe(false);
    expect(canSubmitProject({ ...base, projectName: "   " })).toBe(false);
  });
});
