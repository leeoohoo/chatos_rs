import { beforeEach, describe, expect, it, vi } from "vitest";
import type { ConversationRealtimePort } from "../ports/ConversationRealtimePort";
import { useConversationRealtimeStore } from "./conversationRealtimeStore";

describe("conversation realtime store", () => {
  beforeEach(() => {
    useConversationRealtimeStore.getState().reset();
    useConversationRealtimeStore.getState().activate("owner-1", "conversation-1", 3);
  });

  it("advances the durable cursor and reconciles an affected conversation", async () => {
    const port: ConversationRealtimePort = {
      poll: vi.fn().mockResolvedValue({
        nextCursor: 18,
        conversationVersion: 4,
        affected: true,
      }),
    };
    const reconcile = vi.fn().mockResolvedValue(undefined);

    await useConversationRealtimeStore.getState().poll(port, reconcile);

    expect(port.poll).toHaveBeenCalledWith({
      ownerUserId: "owner-1",
      conversationId: "conversation-1",
      afterCursor: null,
      observedConversationVersion: 3,
    });
    expect(reconcile).toHaveBeenCalledOnce();
    expect(useConversationRealtimeStore.getState().snapshot).toEqual({
      cursor: 18,
      conversationVersion: 4,
      error: null,
    });
  });

  it("replays the same event after a failed history read even if pagination saw its version", async () => {
    const state = useConversationRealtimeStore.getState();
    const poll = vi.fn().mockResolvedValue({
      nextCursor: 20, conversationVersion: 4, affected: true, localTurnIds: ["turn-1"],
    });
    const apply = vi.fn().mockRejectedValueOnce(new Error("offline")).mockResolvedValue(undefined);
    await state.poll({ poll }, apply);
    state.activate("owner-1", "conversation-1", 4);
    expect(useConversationRealtimeStore.getState().snapshot).toEqual({
      cursor: null, conversationVersion: 3, error: "offline",
    });
    await state.poll({ poll }, apply);
    expect(poll.mock.calls[0]).toEqual(poll.mock.calls[1]);
    expect(apply).toHaveBeenLastCalledWith(["turn-1"], false);
    expect(useConversationRealtimeStore.getState().snapshot).toEqual({
      cursor: 20, conversationVersion: 4, error: null,
    });
  });

  it("does not acknowledge a previous conversation after awaiting its refresh", async () => {
    const state = useConversationRealtimeStore.getState();
    const poll = async () => ({ nextCursor: 30, conversationVersion: 5, affected: true });
    await state.poll({ poll }, async () => state.activate("owner-1", "conversation-2", 1));
    expect(useConversationRealtimeStore.getState().snapshot).toEqual({
      cursor: null, conversationVersion: 1, error: null,
    });
  });

  it("rejects a late poll after activation moves to another conversation", async () => {
    let resolve!: (value: { nextCursor: number; conversationVersion: number; affected: boolean }) => void;
    const port: ConversationRealtimePort = {
      poll: () => new Promise((completion) => { resolve = completion; }),
    };
    const pending = useConversationRealtimeStore.getState().poll(port, async () => undefined);
    useConversationRealtimeStore.getState().activate("owner-1", "conversation-2", 1);
    resolve({ nextCursor: 40, conversationVersion: 9, affected: true });
    await pending;

    expect(useConversationRealtimeStore.getState()).toMatchObject({
      conversationId: "conversation-2",
      requestId: 0,
      snapshot: { cursor: null, conversationVersion: 1 },
    });
  });
});
