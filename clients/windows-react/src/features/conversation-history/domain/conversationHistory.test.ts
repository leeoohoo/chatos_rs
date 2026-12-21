import { describe, expect, it } from "vitest";
import fixture from "../../../../../contracts/local-agent/v53/fixtures/conversation-presentation-success.json";
import { conversationHistoryResponseSchema } from "../../../contracts/conversationRunContract";
import { mergeLatestHistory, mergeOlderHistory, orderHistory } from "./conversationHistory";

const page = conversationHistoryResponseSchema.parse(fixture).result.page;

describe("shared Main Chat presentation", () => {
  it("preserves native reply task identities without assigning them to aggregate or ordinary messages", () => {
    const reference = { display_id: "callback", task_id: "task-A", conversation_id: "conversation-1",
      turn_id: "turn-1", user_message_id: "message-user-1" };
    const snapshot = orderHistory({ ...page, reply_task_references: [reference] });
    expect(snapshot.messages.find((message) => message.message_id === "callback")?.taskReference).toEqual(reference);
    expect(snapshot.messages.filter((message) => message.taskReference).map((message) => message.message_id)).toEqual(["callback"]);
    expect(mergeLatestHistory(snapshot, { ...page, reply_task_references: [reference] }).messages
      .find((message) => message.message_id === "callback")?.taskReference).toEqual(reference);
  });
  it("keeps the previous Turn until a transcript page recovers it", () => {
    const partial = mergeLatestHistory(orderHistory(page), {
      ...page, turns: [], messages: [], attachments: [], visible_replies: [], unavailable_turn_ids: ["turn-1"],
    });
    expect(partial.messages).toEqual(orderHistory(page).messages);
    expect(partial.unavailable_turn_ids).toEqual(["turn-1"]);
    expect(mergeLatestHistory(partial, page, ["turn-1"]).unavailable_turn_ids).toEqual(["turn-1"]);
    expect(mergeLatestHistory(partial, page).unavailable_turn_ids).toBeUndefined();
  });

  it("uses Host display IDs and text, independent callbacks and global storage order", () => {
    const snapshot = orderHistory(page);
    expect(snapshot.messages.map((message) => message.message_id)).toEqual([
      "message-user-1", "callback", "latest-main", "user-2", "guidance", "delivery",
      "legacy::task-A", "legacy::task-B", "review:2", "second",
    ]);
    expect(snapshot.messages.slice(5, 9).map((message) => message.content)).toEqual([
      "正文", "成功", "检查", "方案第 2 版待你确认：实施方案。请打开需求调研审阅并确认。",
    ]);
    expect(snapshot.messages[6]?.sourceMessageId).toBe("legacy");
    expect(snapshot.attachments[0]?.message_id).toBe("guidance");
    expect(snapshot.next_before_cursor).toBe("opaque-page-2");
    expect(orderHistory({ ...page, visible_replies: [] }).messages.every((m) => m.role === "user")).toBe(true);
  });

  it("applies task availability only to the Turns accepted from this page", () => {
    const current = orderHistory(page);
    expect(current.turns.map((turn) => turn.hasStoredTaskGraph)).toEqual([true, false]);
    const fresh = mergeLatestHistory(current, {
      ...page, task_graph_turn_ids: ["turn-2"], turns: [page.turns[1]!],
    });
    expect(fresh.turns.map((turn) => turn.hasStoredTaskGraph)).toEqual([true, true]);
    expect(fresh.turns.map((turn) => turn.probeRevision)).toEqual([1, 2]);
    expect(mergeOlderHistory(fresh, page).turns).toEqual(fresh.turns);
    const empty = orderHistory({ ...page, task_graph_turn_ids: [] });
    expect(empty.turns.map((turn) => turn.hasStoredTaskGraph)).toEqual([false, false]);
    const legacy = orderHistory({ ...page, task_graph_turn_ids: undefined });
    expect(legacy.turns.every((turn) => turn.hasStoredTaskGraph === undefined)).toBe(true);
  });

  it("switches the full timeline to timestamps when one ordinal is Memory-only", () => {
    const messages = page.messages.map((message) => message.message_id === "user-2"
      ? { ...message, ordinal: 1792454405000123, metadata: { ui_history_local_ordinal: null } }
      : message);
    expect(orderHistory({ ...page, messages }).messages.slice(0, 4).map((m) => m.message_id)).toEqual([
      "message-user-1", "latest-main", "user-2", "callback",
    ]);
  });

  it("replaces a complete graph only within its turn and refuses older overlapping generations", () => {
    const current = orderHistory(page);
    const local = {
      ...page,
      conversation: { ...page.conversation, version: 8 },
      turns: [page.turns[0]!],
      messages: [{ ...page.messages[7]!, message_id: "recovered", ordinal: 12 }],
      visible_replies: [{
        message_id: "recovered", display_id: "recovered", replacement_key: "graph:graph-1", text: "已恢复",
      }],
      attachments: [],
      next_before_cursor: null,
    };
    const fresh = mergeLatestHistory(current, local, ["turn-1"]);
    const ids = fresh.messages.map((m) => m.message_id);
    expect(ids).not.toContain("delivery");
    expect(ids).toContain("second");
    expect(ids).toContain("callback");
    expect(ids.at(-1)).toBe("recovered");
    expect(fresh.next_before_cursor).toBe("opaque-page-2");
    for (const version of [7, 8]) {
      const older = mergeOlderHistory(fresh, {
        ...page, conversation: { ...page.conversation, version }, next_before_cursor: "older",
      });
      expect(older.messages).toEqual(fresh.messages);
      expect(older.next_before_cursor).toBe("older");
    }
  });

  it("keeps the probe revision per turn, even when another event already observed this version", () => {
    const current = orderHistory(page);
    const live = mergeLatestHistory(current, { ...page, turns: [page.turns[0]!] }, ["turn-1"]);
    expect(live.turns.map((turn) => turn.probeRevision)).toEqual([2, 1]);
    const synced = mergeLatestHistory(live, page);
    expect(synced.turns.map((turn) => turn.probeRevision)).toEqual([2, 1]);
  });
});
