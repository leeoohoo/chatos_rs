import { invoke } from "@tauri-apps/api/core";
import { describe, expect, it, vi } from "vitest";
import fixture from "../../../../../contracts/local-agent/v54/fixtures/message-task-graph-summary-success.json";
import { primaryTaskDisplayStatus } from "../domain/runInspector";
import { TauriRunInspectorAdapter } from "./TauriRunInspectorAdapter";

vi.mock("@tauri-apps/api/core", () => ({ invoke: vi.fn() }));

describe("TauriRunInspectorAdapter", () => {
  it("requests a compact preview and keeps the same task status priority", async () => {
    vi.mocked(invoke).mockResolvedValueOnce(fixture.result.summary);
    const lookup = {
      ownerUserId: "user-1", conversationId: "conversation-1", turnId: "turn-1", userMessageId: "message-user-1",
    };
    const preview = await new TauriRunInspectorAdapter().loadGraph(lookup);
    expect(invoke).toHaveBeenCalledWith("load_message_task_graph", { input: lookup, summaryOnly: true });
    expect(preview?.preferred_task_id).toBe("task-4");
    expect(preview?.has_active_tasks).toBe(true);
    expect(preview && primaryTaskDisplayStatus(preview)).toBe("reviewing_followup");
    expect(preview).not.toHaveProperty("nodes");
  });

  it("preserves string errors from the native Run inspector", async () => {
    vi.mocked(invoke).mockRejectedValueOnce("Run record was pruned");

    await expect(
      new TauriRunInspectorAdapter().loadRun("owner-1", "run-1", 0),
    ).rejects.toThrow("Run record was pruned");
  });

  it("preserves structured native error messages", async () => {
    vi.mocked(invoke).mockRejectedValueOnce({ message: "Run resource is unavailable" });

    await expect(
      new TauriRunInspectorAdapter().loadRun("owner-1", "run-1", 0),
    ).rejects.toThrow("Run resource is unavailable");
  });
});
