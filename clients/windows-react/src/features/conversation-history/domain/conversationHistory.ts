import type { ConversationHistoryPage } from "../../../contracts/conversationRunContract";

type TimelineMessage = ConversationHistoryPage["messages"][number] & {
  sourceMessageId?: string;
  requirementId?: string;
  replacementKey?: string;
  expectsTaskGraph?: boolean;
  taskReference?: NonNullable<ConversationHistoryPage["reply_task_references"]>[number];
};
type TimelineTurn = ConversationHistoryPage["turns"][number] & {
  revision?: number;
  probeRevision?: number;
  hasStoredTaskGraph?: boolean;
};

export type ConversationHistorySnapshot = Omit<ConversationHistoryPage, "messages" | "turns" | "visible_replies" | "task_graph_turn_ids" | "reply_task_references"> & {
  messages: TimelineMessage[];
  turns: TimelineTurn[];
  isLocalPreview?: boolean;
};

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

function visiblePending(page: ConversationHistoryPage) {
  if (!page.pending_turn_ids) return undefined;
  const turns = new Set(page.turns.map((turn) => turn.turn_id));
  return [...new Set(page.pending_turn_ids)].filter((id) => turns.has(id));
}

export function orderHistory(page: ConversationHistoryPage, isLocalPreview = false): ConversationHistorySnapshot {
  const { visible_replies, task_graph_turn_ids, reply_task_references, ...raw } = page;
  const graphs = task_graph_turn_ids && new Set(task_graph_turn_ids);
  return sortTimeline({
    ...raw,
    isLocalPreview,
    pending_turn_ids: visiblePending(page),
    next_before_cursor: isLocalPreview ? null : raw.next_before_cursor,
    turns: raw.turns.map((turn) => ({
      ...turn, revision: page.conversation.version, probeRevision: 1,
      hasStoredTaskGraph: graphs?.has(turn.turn_id),
    })),
    messages: visibleMessages(page),
  });
}

export function requirementAction(message: Pick<TimelineMessage, "role" | "metadata" | "content">) {
  const { metadata, content } = message;
  if (message.role !== "assistant" || !metadata || typeof metadata !== "object"
    || !("kind" in metadata) || metadata.kind !== "requirement_survey_status"
    || !("survey_id" in metadata) || typeof metadata.survey_id !== "string"
    || !content || typeof content !== "object" || !("type" in content) || content.type !== metadata.kind
    || !("status" in content) || !["open", "resolved", "plan_waiting", "plan_confirmed"].includes(String(content.status))) return;
  return metadata.survey_id.trim() || undefined;
}

function visibleMessages(page: ConversationHistoryPage): TimelineMessage[] {
  if (!page.visible_replies) return page.messages.map(message => ({ ...message, requirementId: requirementAction(message) }));
  const records = new Map(page.messages.map((message) => [message.message_id, message]));
  const tasks = new Map(page.reply_task_references?.map((reference) => [reference.display_id, reference]));
  const messages: TimelineMessage[] = page.messages.filter((message) => message.role === "user");
  for (const reply of page.visible_replies) {
    const source = records.get(reply.message_id);
    if (!source || source.role !== "assistant") continue;
    messages.push({
      ...source,
      message_id: reply.display_id,
      sourceMessageId: source.message_id,
      requirementId: requirementAction(source),
      replacementKey: reply.replacement_key,
      expectsTaskGraph: reply.expects_task_graph,
      taskReference: tasks.get(reply.display_id),
      content: reply.text ?? source.content,
    });
  }
  return messages;
}

export function mergeOlderHistory(current: ConversationHistorySnapshot, older: ConversationHistoryPage) {
  return mergePage(current, older, "older");
}

export function mergeLatestHistory(
  current: ConversationHistorySnapshot,
  latest: ConversationHistoryPage,
  localTurnIds?: string[],
) {
  return mergePage(current, latest, localTurnIds === undefined ? "latest" : "live", localTurnIds);
}

function mergePage(
  current: ConversationHistorySnapshot,
  incoming: ConversationHistoryPage,
  origin: "older" | "latest" | "live",
  localTurnIds?: string[],
): ConversationHistorySnapshot {
  const revision = incoming.conversation.version;
  const turns = new Map(current.turns.map((turn) => [turn.turn_id, turn]));
  const targeted = new Set(localTurnIds);
  const graphs = incoming.task_graph_turn_ids && new Set(incoming.task_graph_turn_ids);
  const accepted = new Set<string>();
  for (const turn of incoming.turns) {
    const old = turns.get(turn.turn_id);
    const previous = old?.revision ?? current.conversation.version;
    if (old && (revision < previous || (origin === "older" && revision === previous && incoming.visible_replies))) {
      continue;
    }
    accepted.add(turn.turn_id);
    // A writeback can arrive after another event page already observed this version.
    const hasStoredTaskGraph = graphs?.has(turn.turn_id);
    const invalidate = revision > previous || targeted.has(turn.turn_id)
      || hasStoredTaskGraph !== old?.hasStoredTaskGraph;
    turns.set(turn.turn_id, {
      ...turn,
      revision,
      hasStoredTaskGraph,
      probeRevision: old ? (old.probeRevision ?? 1) + Number(invalidate) : 1,
    });
  }

  // A Memory page supplies complete turns. Live PostgreSQL overlays can omit
  // remote-only replies. Match the Host's keys only within the same turn.
  const replaceTurn = origin !== "live" && incoming.visible_replies !== undefined;
  const incomingMessages = visibleMessages(incoming).filter((message) => accepted.has(message.turn_id));
  const replacementKeys = new Map<string, Set<string>>();
  for (const message of incomingMessages) {
    if (!message.replacementKey) continue;
    const keys = replacementKeys.get(message.turn_id) ?? new Set<string>();
    keys.add(message.replacementKey);
    replacementKeys.set(message.turn_id, keys);
  }
  const messages = new Map<string, TimelineMessage>();
  for (const message of current.messages) {
    if (replaceTurn && accepted.has(message.turn_id)) continue;
    if (message.replacementKey && replacementKeys.get(message.turn_id)?.has(message.replacementKey)) continue;
    messages.set(message.message_id, message);
  }
  for (const message of incomingMessages) messages.set(message.message_id, message);

  const attachments = new Map(current.attachments
    .filter((item) => !replaceTurn || !accepted.has(item.turn_id))
    .map((item) => [item.attachment_id, item]));
  for (const item of incoming.attachments) {
    if (accepted.has(item.turn_id)) attachments.set(item.attachment_id, item);
  }
  const unavailable = new Set(current.unavailable_turn_ids);
  if (origin !== "live") {
    for (const turn of incoming.turns) unavailable.delete(turn.turn_id);
    for (const id of incoming.unavailable_turn_ids ?? []) unavailable.add(id);
  }
  return sortTimeline({
    ...(unavailable.size ? { unavailable_turn_ids: [...unavailable] } : {}),
    conversation: revision >= current.conversation.version ? incoming.conversation : current.conversation,
    turns: [...turns.values()],
    messages: [...messages.values()],
    attachments: [...attachments.values()].sort((a, b) => a.ordinal - b.ordinal),
    isLocalPreview: origin !== "latest" && current.isLocalPreview,
    pending_turn_ids: origin === "older" || (origin === "live" && !incoming.pending_turn_ids)
      || revision < current.conversation.version ? current.pending_turn_ids : visiblePending(incoming),
    next_before_cursor: origin === "older" || (origin === "latest" && current.isLocalPreview)
      ? incoming.next_before_cursor : current.next_before_cursor,
  });
}

// ConversationTimelineItem.build on macOS orders all messages globally.
// A Memory-only row switches the entire comparison to time first.
function sortTimeline(page: ConversationHistorySnapshot): ConversationHistorySnapshot {
  const turns = [...page.turns].sort((a, b) =>
    a.created_at_unix_ms - b.created_at_unix_ms || a.turn_id.localeCompare(b.turn_id));
  const position = new Map(turns.map((turn, index) => [turn.turn_id, index]));
  const rows = page.messages.map((message) => ({ message, ordinal: localOrdinal(message) }));
  const allLocal = rows.every((row) => row.ordinal !== null);
  rows.sort((a, b) => {
    const ordinal = (a.ordinal ?? Infinity) - (b.ordinal ?? Infinity);
    return (allLocal ? ordinal : 0)
      || a.message.created_at_unix_ms - b.message.created_at_unix_ms
      || ordinal
      || (position.get(a.message.turn_id) ?? turns.length) - (position.get(b.message.turn_id) ?? turns.length)
      || Number(a.message.role === "assistant") - Number(b.message.role === "assistant");
  });
  return { ...page, turns, messages: rows.map((row) => row.message) };
}

function localOrdinal(message: TimelineMessage) {
  const metadata = message.metadata;
  if (metadata && typeof metadata === "object" && "ui_history_local_ordinal" in metadata) {
    const value = metadata.ui_history_local_ordinal;
    if (typeof value !== "string" || !/^\d+$/.test(value)) return null;
    const ordinal = Number(value);
    return Number.isSafeInteger(ordinal) ? ordinal : null;
  }
  return message.ordinal;
}
