import { describe, expect, it } from "vitest";
import conversationHistory from "../../contracts/local-agent/v53/fixtures/conversation-history-success.json";
import messageTaskGraph from "../../contracts/local-agent/v53/fixtures/message-task-graph-success.json";
import runEventsLatest from "../../contracts/local-agent/v53/fixtures/run-events-latest-success.json";
import {
  conversationHistoryResponseSchema,
  messageTaskGraphResponseSchema,
  runEventsResponseSchema,
} from "./contracts/conversationRunContract";

describe("Conversation and Run shared Host v53 fixtures", () => {
  it("preserves conversation, turn, message, task, and run links", () => {
    const history = conversationHistoryResponseSchema.parse(conversationHistory).result.page;
    const graph = messageTaskGraphResponseSchema.parse(messageTaskGraph).result.graph;

    expect(history.next_before_cursor).toBeNull();
    expect(graph.source_conversation_id).toBe(history.conversation.conversation_id);
    expect(graph.source_turn_id).toBe(history.turns[0]?.turn_id);
    expect(graph.source_user_message_id).toBe(history.messages[0]?.message_id);
    expect(graph.nodes[0]?.task).toMatchObject({ status: "running", display_status: "reviewing_followup" });
    expect(graph.nodes.map((node) => node.presentation?.status)).toEqual([
      "reviewing_followup", "execution_failed", "result_blocked", "dependency_delivery_blocked",
      "waiting_project_lock", "evidence_incomplete",
    ]);
    expect(graph.nodes[1]?.presentation).toMatchObject({
      can_retry: true, can_cancel: false, can_force_restart: true,
    });
    expect(graph.nodes[3]?.presentation?.can_retry).toBe(false);
    expect(graph.nodes[0]?.task.active_run_id).toBe(history.turns[0]?.run_id);
    expect(graph.nodes[0]?.latest_run?.run_id).toBe(graph.nodes[0]?.task.active_run_id);
    expect(graph.nodes[0]?.latest_run?.owner_entity_id).toBe(graph.nodes[0]?.task.task_id);
    expect(history.attachments[0]?.authorized_local_ref).toBe(
      "local-attachment:authority-1",
    );
  });

  it("keeps the first Run event page newest-first with an older cursor", () => {
    const result = runEventsResponseSchema.parse(runEventsLatest).result;
    const cursors = result.events.map((event) => event.cursor);

    expect(cursors).toEqual([103, 102, 101]);
    expect(result.events.every((event) => event.run_id === "run-1")).toBe(true);
    expect(result.next_cursor).toBe(cursors.at(-1));
  });
});
