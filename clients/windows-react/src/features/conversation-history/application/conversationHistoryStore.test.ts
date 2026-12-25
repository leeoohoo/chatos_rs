import { beforeEach, describe, expect, it } from "vitest";
import conversationHistory from "../../../../../contracts/local-agent/v54/fixtures/conversation-history-success.json";
import { conversationHistoryResponseSchema } from "../../../contracts/conversationRunContract";
import type { ConversationHistorySnapshot } from "../domain/conversationHistory";
import type { ConversationHistoryPort } from "../ports/ConversationHistoryPort";
import { useConversationHistoryStore } from "./conversationHistoryStore";

const fixture = conversationHistoryResponseSchema.parse(conversationHistory).result.page;

describe("conversationHistoryStore", () => {
  beforeEach(() => useConversationHistoryStore.getState().reset());

  it("loads the latest ten-message contract page for one owner", async () => {
    const port = new HistoryPortStub([fixture]);

    await useConversationHistoryStore.getState().load(port, "user-1", "conversation-1");

    const phase = useConversationHistoryStore.getState().phase;
    expect(phase.kind).toBe("ready");
    if (phase.kind === "ready") {
      expect(phase.snapshot.messages.map((message) => message.message_id)).toEqual([
        "message-user-1",
        "message-assistant-1",
      ]);
    }
    expect(port.requests).toEqual([{ ownerUserId: "user-1", conversationId: "conversation-1", beforeCursor: undefined }]);
  });

  it("rejects a late page after the owner changes", async () => {
    let resolve!: (value: ConversationHistorySnapshot) => void;
    const port: ConversationHistoryPort = {
      loadHistory: () => new Promise((completion) => { resolve = completion; }),
    };

    const pending = useConversationHistoryStore.getState().load(port, "user-1", "conversation-1");
    useConversationHistoryStore.getState().reset("user-2");
    resolve(fixture);
    await pending;

    expect(useConversationHistoryStore.getState().phase).toEqual({ kind: "idle" });
  });

  it("requires explicit preview and accepts only the first recovered transcript cursor", async () => {
    const preview = { ...fixture, pending_turn_ids: ["turn-1", "turn-1", "foreign"], next_before_cursor: "99" };
    const cloud = { ...fixture, next_before_cursor: "memory", pending_turn_ids: [], visible_replies: [] };
    const port = new HistoryPortStub([new Error("offline"), preview, fixture, new Error("offline"), cloud]);
    const state = useConversationHistoryStore.getState();
    const read = () => useConversationHistoryStore.getState().phase;
    await state.load(port, "user-1", "conversation-1", "localPreview");
    expect(port.requests).toHaveLength(0);
    await state.load(port, "user-1", "conversation-1");
    await state.load(port, "user-1", "conversation-1", "localPreview");
    await state.loadOlder(port);
    await state.refreshLatest(port, ["turn-1"]);
    expect(await state.refreshLatest(port)).toBe(false);
    expect(read()).toMatchObject({
      kind: "ready", snapshot: { isLocalPreview: true, next_before_cursor: null, pending_turn_ids: ["turn-1"] },
    });
    expect(await state.refreshLatest(port)).toBe(true);
    expect(read()).toMatchObject({
      kind: "ready", snapshot: { isLocalPreview: false, next_before_cursor: "memory", pending_turn_ids: [],
        messages: [fixture.messages[0]] },
    });
    expect(port.requests.map((r) => r.localTurnIds)).toEqual([undefined, [], ["turn-1"], undefined, undefined]);
  });

  it("rejects mixed conversations on older pages and late previews across sign-in", async () => {
    const port = new HistoryPortStub([{ ...fixture, next_before_cursor: "older" },
      { ...fixture, messages: [{ ...fixture.messages[0]!, conversation_id: "foreign" }] }, new Error("offline")]);
    const state = useConversationHistoryStore.getState();
    await state.load(port, "user-1", "conversation-1");
    await state.loadOlder(port);
    expect(useConversationHistoryStore.getState().phase).toMatchObject({
      olderError: "Host 返回了错误的会话历史。", snapshot: { next_before_cursor: "older" },
    });
    await state.load(port, "user-1", "conversation-1", "retry");
    let resolve!: (page: typeof fixture) => void;
    const pending = state.load({ loadHistory: () => new Promise((done) => { resolve = done; }) },
      "user-1", "conversation-1", "localPreview");
    state.reset("user-2");
    resolve(fixture);
    await pending;
    expect(useConversationHistoryStore.getState().phase.kind).toBe("idle");
  });

  it("keeps a failure until an explicit retry", async () => {
    const port = new HistoryPortStub([new Error("offline"), fixture]);

    await useConversationHistoryStore.getState().load(port, "user-1", "conversation-1");
    await useConversationHistoryStore.getState().load(port, "user-1", "conversation-1");
    expect(port.requests).toHaveLength(1);

    await useConversationHistoryStore.getState().load(port, "user-1", "conversation-1", "retry");
    expect(port.requests).toHaveLength(2);
    expect(useConversationHistoryStore.getState().phase.kind).toBe("ready");
  });

  it("overlays a late local callback on an older turn without moving the Memory cursor", async () => {
    const latest = {
      ...fixture,
      turns: [{ ...fixture.turns[0]!, turn_id: "new", created_at_unix_ms: 1792454500000 }],
      messages: [{ ...fixture.messages[0]!, message_id: "new-user", turn_id: "new", ordinal: 1792454500000001 }],
      attachments: [],
      next_before_cursor: "page-2",
    };
    const older = { ...fixture, next_before_cursor: "page-3" };
    const update = {
      ...fixture,
      messages: [
        { ...fixture.messages[1]!, content: "updated" },
        { ...fixture.messages[1]!, message_id: "late", created_at_unix_ms: 1792454600000, ordinal: 4 },
      ],
    };
    const port = new HistoryPortStub([latest, older, update]);
    const state = useConversationHistoryStore.getState();
    await state.load(port, "user-1", "conversation-1");
    await state.loadOlder(port);
    expect(await state.refreshLatest(port, ["turn-1", "turn-1"])).toBe(true);
    expect(port.requests.at(-1)?.localTurnIds).toEqual(["turn-1"]);
    const phase = useConversationHistoryStore.getState().phase;
    if (phase.kind !== "ready") throw new Error("missing history");
    expect(phase.snapshot.next_before_cursor).toBe("page-3");
    expect(phase.snapshot.messages.map((m) => m.message_id)).toEqual([
      "message-user-1", "message-assistant-1", "late", "new-user",
    ]);
    expect(phase.snapshot.messages[1]?.content).toBe("updated");
  });

  it("applies local writebacks after a simultaneous Memory sync", async () => {
    const local = { ...fixture, messages: [{ ...fixture.messages[1]!, content: "local update" }] };
    const port = new HistoryPortStub([fixture, fixture, local]);
    const state = useConversationHistoryStore.getState();
    await state.load(port, "user-1", "conversation-1");
    expect(await state.refreshLatest(port, ["turn-1"], true)).toBe(true);
    expect(port.requests.map((r) => r.localTurnIds)).toEqual([undefined, undefined, ["turn-1"]]);
    const phase = useConversationHistoryStore.getState().phase;
    if (phase.kind !== "ready") throw new Error("missing history");
    expect(phase.snapshot.messages[1]?.content).toBe("local update");
  });

  it("keeps local writebacks visible while a failed Memory refresh awaits replay", async () => {
    const port = new HistoryPortStub([fixture, new Error("offline"), {
      ...fixture, messages: [{ ...fixture.messages[1]!, content: "local update" }],
    }]);
    const state = useConversationHistoryStore.getState();
    await state.load(port, "user-1", "conversation-1");
    expect(await state.refreshLatest(port, ["turn-1"], true)).toBe(false);
    const phase = useConversationHistoryStore.getState().phase;
    if (phase.kind !== "ready") throw new Error("missing history");
    expect(phase.snapshot.messages[1]?.content).toBe("local update");
    expect(phase.refreshError).toBe("offline");
  });

  it("reconciles unknown changes in batches and commits only after all reads succeed", async () => {
    const many = {
      ...fixture,
      turns: Array.from({ length: 101 }, (_, i) => ({ ...fixture.turns[0]!, turn_id: "turn-" + i })),
    };
    const changed = { ...fixture, conversation: { ...fixture.conversation, version: 8 } };
    const port = new HistoryPortStub([many, changed, changed, new Error("offline")]);
    const state = useConversationHistoryStore.getState();
    await state.load(port, "user-1", "conversation-1");
    expect(await state.refreshLatest(port, [])).toBe(false);
    expect(port.requests.map((r) => r.localTurnIds?.length)).toEqual([undefined, 0, 100, 1]);
    expect(useConversationHistoryStore.getState().phase).toMatchObject({
      kind: "ready", snapshot: { conversation: { version: 7 } }, refreshError: "offline",
    });
  });

  it("merges older messages by identity and ordinal", async () => {
    const latest = { ...fixture, next_before_cursor: "cursor-1" };
    const older = {
      ...fixture,
      messages: [{ ...fixture.messages[0]!, message_id: "message-older", ordinal: 0 }],
      attachments: [],
      next_before_cursor: null,
    };
    const port = new HistoryPortStub([latest, older]);

    await useConversationHistoryStore.getState().load(port, "user-1", "conversation-1");
    await useConversationHistoryStore.getState().loadOlder(port);

    const phase = useConversationHistoryStore.getState().phase;
    expect(phase.kind).toBe("ready");
    if (phase.kind === "ready") {
      expect(phase.snapshot.messages.map((message) => message.ordinal)).toEqual([0, 1, 2]);
      expect(phase.snapshot.next_before_cursor).toBeNull();
    }
  });

  it("refreshes the latest page without discarding older history", async () => {
    const latest = { ...fixture, next_before_cursor: "cursor-1" };
    const olderMessage = { ...fixture.messages[0]!, message_id: "message-older", ordinal: 0 };
    const older = { ...fixture, messages: [olderMessage], attachments: [], next_before_cursor: null };
    const refreshed = {
      ...fixture,
      conversation: { ...fixture.conversation, version: fixture.conversation.version + 1 },
      messages: [
        ...fixture.messages,
        { ...fixture.messages[1]!, message_id: "message-new", ordinal: 3 },
      ],
    };
    const port = new HistoryPortStub([latest, older, refreshed]);

    await useConversationHistoryStore.getState().load(port, "user-1", "conversation-1");
    await useConversationHistoryStore.getState().loadOlder(port);
    await useConversationHistoryStore.getState().refreshLatest(port);

    const phase = useConversationHistoryStore.getState().phase;
    expect(phase.kind).toBe("ready");
    if (phase.kind === "ready") {
      expect(phase.snapshot.messages.map((message) => message.ordinal)).toEqual([0, 1, 2, 3]);
      expect(phase.snapshot.next_before_cursor).toBeNull();
      expect(phase.isRefreshing).toBe(false);
    }
  });
});

class HistoryPortStub implements ConversationHistoryPort {
  readonly requests: Array<{ ownerUserId: string; conversationId: string; beforeCursor?: string; localTurnIds?: string[] }> = [];

  constructor(private readonly responses: Array<ConversationHistorySnapshot | Error>) {}

  async loadHistory(ownerUserId: string, conversationId: string, beforeCursor?: string, localTurnIds?: string[]) {
    this.requests.push({ ownerUserId, conversationId, beforeCursor, localTurnIds });
    const response = this.responses.shift();
    if (response instanceof Error) throw response;
    if (!response) throw new Error("missing test response");
    return response;
  }
}
