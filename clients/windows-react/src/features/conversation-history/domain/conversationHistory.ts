import type { ConversationHistoryPage } from "../../../contracts/conversationRunContract";

export type ConversationHistorySnapshot = ConversationHistoryPage;

export type ConversationHistoryPhase =
  | { kind: "idle" }
  | { kind: "loading" }
  | { kind: "failed"; message: string }
  | {
      kind: "ready";
      snapshot: ConversationHistorySnapshot;
      isLoadingOlder: boolean;
      olderError: string | null;
      isRefreshing: boolean;
      refreshError: string | null;
    };

export const idleConversationHistory: ConversationHistoryPhase = { kind: "idle" };

export function mergeOlderHistory(
  current: ConversationHistorySnapshot,
  older: ConversationHistorySnapshot,
): ConversationHistorySnapshot {
  return mergePage(current, older, older.next_before_cursor);
}

export function mergeLatestHistory(
  current: ConversationHistorySnapshot,
  latest: ConversationHistorySnapshot,
): ConversationHistorySnapshot {
  return mergePage(current, latest, current.next_before_cursor);
}

function mergePage(
  current: ConversationHistorySnapshot,
  incoming: ConversationHistorySnapshot,
  cursor: string | null,
): ConversationHistorySnapshot {
  const turns = mergeBy(current.turns, incoming.turns, (turn) => turn.turn_id);
  const messages = mergeBy(current.messages, incoming.messages, (message) => message.message_id);
  return orderHistory({
    conversation: incoming.conversation.version >= current.conversation.version
      ? incoming.conversation : current.conversation,
    turns,
    messages,
    attachments: mergeBy(
      current.attachments,
      incoming.attachments,
      (attachment) => attachment.attachment_id,
    ).sort((left, right) => left.ordinal - right.ordinal),
    next_before_cursor: cursor,
  });
}

// Keep late task results with their source turn as on macOS. Memory ordinals
// are timestamp-based and cannot be compared directly with SQLite ordinals.
export function orderHistory(page: ConversationHistorySnapshot): ConversationHistorySnapshot {
  const turns = [...page.turns].sort((a, b) =>
    a.created_at_unix_ms - b.created_at_unix_ms || a.turn_id.localeCompare(b.turn_id));
  const position = new Map(turns.map((turn, index) => [turn.turn_id, index]));
  const messages = [...page.messages].sort((a, b) =>
    (position.get(a.turn_id) ?? turns.length) - (position.get(b.turn_id) ?? turns.length)
    || a.created_at_unix_ms - b.created_at_unix_ms
    || localOrdinal(a) - localOrdinal(b)
    || a.message_id.localeCompare(b.message_id));
  return { ...page, turns, messages };
}

function localOrdinal(message: ConversationHistorySnapshot["messages"][number]) {
  const metadata = message.metadata;
  if (metadata && typeof metadata === "object" && "ui_history_local_ordinal" in metadata) {
    const local = Number(metadata.ui_history_local_ordinal);
    if (Number.isSafeInteger(local) && local > 0) return local;
  }
  return message.ordinal;
}

function mergeBy<T>(current: T[], incoming: T[], identity: (value: T) => string): T[] {
  const values = new Map(current.map((value) => [identity(value), value]));
  for (const value of incoming) values.set(identity(value), value);
  return [...values.values()];
}
