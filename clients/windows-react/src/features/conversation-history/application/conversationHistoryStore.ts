import { create } from "zustand";
import {
  idleConversationHistory,
  mergeLatestHistory,
  mergeOlderHistory,
  orderHistory,
  type ConversationHistoryPhase,
} from "../domain/conversationHistory";
import type { ConversationHistoryPort } from "../ports/ConversationHistoryPort";

interface ConversationHistoryState {
  ownerUserId: string | null;
  conversationId: string | null;
  requestSequence: number;
  requestId: number;
  phase: ConversationHistoryPhase;
  load(port: ConversationHistoryPort, ownerUserId: string, conversationId: string, force?: boolean): Promise<void>;
  loadOlder(port: ConversationHistoryPort): Promise<void>;
  refreshLatest(port: ConversationHistoryPort, localTurnIds?: string[], refreshTranscript?: boolean): Promise<boolean>;
  reset(ownerUserId?: string): void;
}

export const useConversationHistoryStore = create<ConversationHistoryState>((set, get) => ({
  ownerUserId: null,
  conversationId: null,
  requestSequence: 0,
  requestId: 0,
  phase: idleConversationHistory,

  async load(port, ownerInput, conversationInput, force = false) {
    const ownerUserId = ownerInput.trim();
    const conversationId = conversationInput.trim();
    if (!ownerUserId || !conversationId) return;
    const current = get();
    if (current.ownerUserId !== ownerUserId || current.conversationId !== conversationId) {
      get().reset(ownerUserId);
    }
    const phase = get().phase;
    if (phase.kind === "loading" || (!force && ["ready", "failed"].includes(phase.kind))) return;
    const requestId = get().requestSequence + 1;
    set({ ownerUserId, conversationId, requestSequence: requestId, requestId, phase: { kind: "loading" } });
    try {
      const snapshot = await port.loadHistory(ownerUserId, conversationId);
      if (!accepts(get, ownerUserId, conversationId, requestId)) return;
      if (snapshot.conversation.owner_user_id !== ownerUserId
        || snapshot.conversation.conversation_id !== conversationId) {
        throw new Error("Host 返回了错误的会话历史。");
      }
      set({
        phase: {
          kind: "ready",
          snapshot: orderHistory(snapshot),
          isLoadingOlder: false,
          olderError: null,
          isRefreshing: false,
          refreshError: null,
        },
      });
    } catch (error) {
      if (!accepts(get, ownerUserId, conversationId, requestId)) return;
      set({ phase: { kind: "failed", message: errorMessage(error) } });
    }
  },

  async loadOlder(port) {
    const current = get();
    if (!current.ownerUserId || !current.conversationId || current.phase.kind !== "ready") return;
    const beforeCursor = current.phase.snapshot.next_before_cursor;
    if (current.phase.isLoadingOlder || beforeCursor == null) return;
    const requestId = current.requestSequence + 1;
    const snapshot = current.phase.snapshot;
    set({
      requestSequence: requestId,
      requestId,
      phase: { ...current.phase, isLoadingOlder: true, olderError: null },
    });
    try {
      const older = await port.loadHistory(
        current.ownerUserId,
        current.conversationId,
        beforeCursor,
      );
      if (!accepts(get, current.ownerUserId, current.conversationId, requestId)) return;
      set({
        phase: {
          kind: "ready",
          snapshot: mergeOlderHistory(snapshot, older),
          isLoadingOlder: false,
          olderError: null,
          isRefreshing: false,
          refreshError: current.phase.refreshError,
        },
      });
    } catch (error) {
      if (!accepts(get, current.ownerUserId, current.conversationId, requestId)) return;
      set({
        phase: {
          kind: "ready",
          snapshot,
          isLoadingOlder: false,
          olderError: errorMessage(error),
          isRefreshing: false,
          refreshError: current.phase.refreshError,
        },
      });
    }
  },

  async refreshLatest(port, localTurnIds, refreshTranscript = false) {
    const current = get();
    if (!current.ownerUserId || !current.conversationId || current.phase.kind !== "ready") return false;
    if (current.phase.isRefreshing || current.phase.isLoadingOlder) return false;
    const requestId = current.requestSequence + 1;
    const snapshot = current.phase.snapshot;
    set({
      requestSequence: requestId,
      requestId,
      phase: { ...current.phase, isRefreshing: true, refreshError: null },
    });
    try {
      let merged = snapshot;
      // Match macOS live reconciliation. Memory owns pagination, SQLite owns
      // local writebacks. A missing turn ID requires the latest local page
      // plus all loaded turns, in batches bounded by the Host protocol.
      const batches = historyBatches(localTurnIds, snapshot.turns);
      let transcriptError: string | null = null;
      if (refreshTranscript && localTurnIds !== undefined) batches.unshift(undefined);
      for (const ids of batches) {
        let page: typeof snapshot;
        try {
          page = await port.loadHistory(current.ownerUserId, current.conversationId, undefined, ids);
        } catch (error) {
          // A transient Memory outage must not hide durable SQLite writebacks.
          if (ids !== undefined || localTurnIds === undefined) throw error;
          if (!accepts(get, current.ownerUserId, current.conversationId, requestId)) return false;
          transcriptError = errorMessage(error);
          continue;
        }
        if (!accepts(get, current.ownerUserId, current.conversationId, requestId)) return false;
        if (page.conversation.owner_user_id !== current.ownerUserId
          || page.conversation.conversation_id !== current.conversationId) {
          throw new Error("Host 返回了错误的会话历史。");
        }
        merged = mergeLatestHistory(merged, page);
      }
      set({
        phase: {
          kind: "ready",
          snapshot: merged,
          isLoadingOlder: false,
          olderError: current.phase.olderError,
          isRefreshing: false,
          refreshError: transcriptError,
        },
      });
      return transcriptError === null;
    } catch (error) {
      if (!accepts(get, current.ownerUserId, current.conversationId, requestId)) return false;
      set({
        phase: {
          kind: "ready",
          snapshot,
          isLoadingOlder: false,
          olderError: current.phase.olderError,
          isRefreshing: false,
          refreshError: errorMessage(error),
        },
      });
      return false;
    }
  },

  reset(ownerUserId = "") {
    set((state) => ({
      ownerUserId: ownerUserId.trim() || null,
      conversationId: null,
      requestSequence: state.requestSequence + 1,
      requestId: 0,
      phase: idleConversationHistory,
    }));
  },
}));

function accepts(
  get: () => ConversationHistoryState,
  ownerUserId: string,
  conversationId: string,
  requestId: number,
) {
  const state = get();
  return state.ownerUserId === ownerUserId
    && state.conversationId === conversationId
    && state.requestId === requestId;
}

function errorMessage(error: unknown) {
  if (error instanceof Error && error.message.trim()) return error.message;
  if (typeof error === "string" && error.trim()) return error;
  return "会话历史加载失败。";
}

function historyBatches(localTurnIds: string[] | undefined, turns: { turn_id: string }[]): (string[] | undefined)[] {
  if (localTurnIds === undefined) return [undefined];
  const reconcile = localTurnIds.length === 0;
  const ids = [...new Set(reconcile ? turns.map((turn) => turn.turn_id) : localTurnIds)];
  const batches: string[][] = reconcile ? [[]] : [];
  for (let i = 0; i < ids.length; i += 100) batches.push(ids.slice(i, i + 100));
  return batches;
}
