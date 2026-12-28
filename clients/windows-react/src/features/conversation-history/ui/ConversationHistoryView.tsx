import { RequirementButton } from "../../requirement-surveys/ui/RequirementButton";
import { useRequirementNavigation } from "../../requirement-surveys/application/requirementNavigation";
import { useCallback, useEffect, useState, type ReactNode } from "react";
import { useAskUserStore } from "../../ask-user/application/askUserStore";
import {
  promptsForTurn,
  unattachedPendingPrompts,
  type AskUserPrompt,
} from "../../ask-user/domain/askUser";
import type { AskUserPort } from "../../ask-user/ports/AskUserPort";
import { AskUserPromptCard } from "../../ask-user/ui/AskUserPromptCard";
import {
  formatAttachmentSize,
  type ConversationAttachmentDraft,
} from "../../conversation-attachments/domain/conversationAttachment";
import type { ConversationAttachmentPort } from "../../conversation-attachments/ports/ConversationAttachmentPort";
import {
  AttachmentPreview,
  ConversationComposer,
} from "../../conversation-composer/ui/ConversationComposer";
import { useConversationComposerStore } from "../../conversation-composer/application/conversationComposerStore";
import type { ConversationComposerPort } from "../../conversation-composer/ports/ConversationComposerPort";
import { useConversationRealtimeStore } from "../../conversation-realtime/application/conversationRealtimeStore";
import type { ConversationRunActivity } from "../../conversation-realtime/domain/conversationRealtime";
import { ConversationRealtimeObserver } from "../../conversation-realtime/ui/ConversationRealtimeObserver";
import type { ConversationRealtimePort } from "../../conversation-realtime/ports/ConversationRealtimePort";
import type { ConversationRuntimeSettingsPort } from "../../conversation-runtime-settings/ports/ConversationRuntimeSettingsPort";
import { useRunInspectorStore } from "../../run-inspector/application/runInspectorStore";
import type { RunInspectorPort } from "../../run-inspector/ports/RunInspectorPort";
import { RunInspectorLauncher, RunInspectorSheet } from "../../run-inspector/ui/RunInspector";
import { TaskReplyInspector } from "../../run-inspector/ui/TaskReplyInspector";
import { SafeMarkdownPreview } from "../../notepad/ui/SafeMarkdownPreview";
import { useConversationHistoryStore } from "../application/conversationHistoryStore";
import type { ConversationHistorySnapshot } from "../domain/conversationHistory";
import type { ConversationHistoryPort } from "../ports/ConversationHistoryPort";
import { useHistoryPreviewRecovery } from "./useHistoryPreviewRecovery";
import { useConversationTimelineViewport } from "./conversationTimelineViewport";

const EMPTY_TIMELINE_MESSAGES: ConversationHistorySnapshot["messages"] = [];

export function ConversationHistoryView({
  ownerUserId,
  conversationId,
  title,
  assistantName,
  port,
  composerPort,
  attachmentPort,
  realtimePort,
  runtimeSettingsPort,
  runInspectorPort,
  askUserPort,
  agentBound = false,
}: {
  ownerUserId: string;
  conversationId: string;
  title?: string;
  assistantName: string;
  port: ConversationHistoryPort;
  composerPort: ConversationComposerPort;
  attachmentPort: ConversationAttachmentPort;
  realtimePort: ConversationRealtimePort;
  runtimeSettingsPort: ConversationRuntimeSettingsPort;
  runInspectorPort: RunInspectorPort;
  askUserPort: AskUserPort;
  agentBound?: boolean;
}) {
  const phase = useConversationHistoryStore((state) =>
    state.ownerUserId === ownerUserId && state.conversationId === conversationId ? state.phase : null);
  const load = useConversationHistoryStore((state) => state.load);
  const loadOlder = useConversationHistoryStore((state) => state.loadOlder);
  const refreshLatest = useConversationHistoryStore((state) => state.refreshLatest);
  const resetComposer = useConversationComposerStore((state) => state.reset);
  const resetInspector = useRunInspectorStore((state) => state.reset);
  const inspectingReply = useRunInspectorStore((state) => state.phase.kind === "open"
    && Boolean(state.phase.inlineReplyId) && state.phase.lookup.ownerUserId === ownerUserId
    && state.phase.lookup.conversationId === conversationId);
  const realtime = useConversationRealtimeStore((state) => state.routesRuns
    && state.ownerUserId === ownerUserId && state.conversationId === conversationId);
  const onRuns = useCallback((activity: ConversationRunActivity) => {
    useRunInspectorStore.getState().invalidateRuns(ownerUserId, conversationId, activity);
  }, [ownerUserId, conversationId]);
  const askUserOwner = useAskUserStore((state) => state.ownerUserId);
  const askUserConversation = useAskUserStore((state) => state.conversationId);
  const askUserPrompts = useAskUserStore((state) => state.prompts);
  const askUserLoading = useAskUserStore((state) => state.isLoading);
  const askUserError = useAskUserStore((state) => state.loadError);
  const activateAskUser = useAskUserStore((state) => state.activate);
  const refreshAskUser = useAskUserStore((state) => state.refresh);
  const timelineViewport = useConversationTimelineViewport({
    active: phase?.kind === "ready",
    suspendAutoScroll: inspectingReply,
    conversationKey: `${ownerUserId}:${conversationId}`,
    isLoadingOlder: phase?.kind === "ready" && phase.isLoadingOlder,
    messages: phase?.kind === "ready" ? phase.snapshot.messages : EMPTY_TIMELINE_MESSAGES,
    onLoadOlder: () => loadOlder(port),
  });

  useEffect(() => {
    void load(port, ownerUserId, conversationId);
  }, [conversationId, load, ownerUserId, port]);

  useEffect(() => {
    resetComposer(ownerUserId, conversationId, attachmentPort);
  }, [attachmentPort, conversationId, ownerUserId, resetComposer]);

  const hasRequirements = useRequirementNavigation(s => s.owner === ownerUserId && s.visibleConversation === conversationId);
  const destination = useRequirementNavigation(s => s.owner === ownerUserId ? s.destination : null);
  useEffect(() => {
    if (destination?.conversation !== conversationId) return;
    const composer = useConversationComposerStore.getState();
    if (composer.ownerUserId !== ownerUserId || composer.conversationId !== conversationId) return;
    if (destination.reference) composer.setDraft(composer.draft + (composer.draft ? "\n" : "") + destination.reference);
    useRequirementNavigation.setState({ destination: null });
  }, [destination, ownerUserId, conversationId]);

  useEffect(() => () => resetInspector(), [ownerUserId, conversationId, resetInspector]);

  useEffect(() => {
    void activateAskUser(askUserPort, ownerUserId, conversationId);
  }, [activateAskUser, askUserPort, conversationId, ownerUserId]);

  useEffect(() => () => {
    const composer = useConversationComposerStore.getState();
    if (composer.ownerUserId === ownerUserId && composer.conversationId === conversationId) {
      composer.reset("", "", attachmentPort);
    }
  }, [attachmentPort, conversationId, ownerUserId]);

  const reconcile = useCallback(
    async (localTurnIds?: string[] | null, refreshTranscript = false) => {
      const [applied] = await Promise.all([
        localTurnIds === null && !refreshTranscript
          ? true : refreshLatest(port, localTurnIds ?? undefined, refreshTranscript),
        localTurnIds === undefined ? useRunInspectorStore.getState().refresh(runInspectorPort) : undefined,
        refreshAskUser(askUserPort),
      ]);
      if (localTurnIds !== undefined && !applied) {
        throw new Error("会话历史尚未同步，将重试本次更新。");
      }
    },
    [askUserPort, port, refreshAskUser, refreshLatest, runInspectorPort],
  );

  const preview = phase?.kind === "ready" && phase.snapshot.isLocalPreview;
  useHistoryPreviewRecovery(preview, ownerUserId, conversationId, port);

  if (!phase || phase.kind === "idle" || phase.kind === "loading"
    || (phase.kind === "ready" && (phase.snapshot.conversation.owner_user_id !== ownerUserId
      || phase.snapshot.conversation.conversation_id !== conversationId))) {
    return <div className="conversation-loading"><span className="spinner" /><span>正在加载会话记录…</span></div>;
  }
  if (phase.kind === "failed") {
    return (
      <div className="conversation-error">
        <strong>会话记录加载失败</strong>
        <span>{phase.message}</span>
        <button className="primary-button" type="button" onClick={() => void load(port, ownerUserId, conversationId, "retry")}>重试</button>
        <button className="history-more" type="button" onClick={() => void load(port, ownerUserId, conversationId, "localPreview")}>查看本地记录</button>
      </div>
    );
  }

  const pending = phase.snapshot.pending_turn_ids?.length ?? 0;
  const scopedPrompts = askUserOwner === ownerUserId && askUserConversation === conversationId
    ? askUserPrompts
    : [];
  const lastMessageByTurn = new Map<string, string>();
  const taskTurns = new Set<string>();
  for (const message of phase.snapshot.messages) {
    lastMessageByTurn.set(message.turn_id, message.message_id);
    if (message.expectsTaskGraph) taskTurns.add(message.turn_id);
  }
  const turns = new Map(phase.snapshot.turns.map((turn) => [turn.turn_id, turn]));
  const loadedTurnIds = new Set(turns.keys());
  const attachmentsByMessage = new Map<string, PersistedAttachment[]>();
  for (const attachment of phase.snapshot.attachments) {
    const items = attachmentsByMessage.get(attachment.message_id) ?? [];
    items.push(attachment);
    attachmentsByMessage.set(attachment.message_id, items);
  }
  const unattached = unattachedPendingPrompts(scopedPrompts, loadedTurnIds);
  return (
    <section className="conversation-screen">
      <ConversationRealtimeObserver
        ownerUserId={ownerUserId}
        conversationId={conversationId}
        conversationVersion={phase.snapshot.conversation.version}
        port={realtimePort}
        onAffected={reconcile}
        onRuns={onRuns}
      />
      {title?.trim() ? (
        <header className="conversation-title-bar">
          <h1>{title}</h1>
          {hasRequirements && <RequirementButton scope={{ source_conversation_id: conversationId }} />}
        </header>
      ) : null}
      {(preview || pending > 0) && (
        <div className="history-sync" role="status">
          {preview && <span>仅显示本机最近记录</span>}
          {pending > 0 && <span>有 {pending} 轮待同步</span>}
          <button className="history-more" type="button" disabled={phase.isRefreshing || phase.isLoadingOlder}
            onClick={() => void refreshLatest(port)}>{phase.isRefreshing ? "正在同步…" : "重新同步"}</button>
        </div>
      )}
      <div className="conversation-timeline">
        <div
          aria-label="会话记录"
          className="conversation-history"
          onScroll={timelineViewport.onScroll}
          ref={timelineViewport.scrollRef}
        >
          <div className="conversation-history__content" ref={timelineViewport.contentRef}>
            {phase.snapshot.next_before_cursor != null && (
              <button className="history-more" type="button" disabled={phase.isLoadingOlder} onClick={timelineViewport.requestOlder}>
                {phase.isLoadingOlder ? "正在加载…" : "加载更早消息"}
              </button>
            )}
            {phase.olderError && <p className="history-error">{phase.olderError}</p>}
            {phase.refreshError && <p className="history-error">{phase.refreshError}</p>}
            {!!phase.snapshot.unavailable_turn_ids?.length && (
              <p className="history-error" role="status">有 {phase.snapshot.unavailable_turn_ids.length} 轮对话未能完整加载。</p>
            )}
            <div className="message-list">
              {phase.snapshot.messages.map((message) => (
                <ConversationMessage
                  after={lastMessageByTurn.get(message.turn_id) === message.message_id ? (
                    <AskUserPromptList
                      prompts={promptsForTurn(scopedPrompts, message.turn_id)}
                      port={askUserPort}
                      onResolved={reconcile}
                    />
                  ) : null}
                  assistantName={assistantName}
                  content={message.content}
                  createdAtUnixMs={message.created_at_unix_ms}
                  key={message.message_id}
                  role={message.role}
                >
                  <MessageAttachments
                    attachmentPort={attachmentPort}
                    attachments={attachmentsByMessage.get(message.sourceMessageId ?? message.message_id) ?? []}
                    conversationId={conversationId}
                    ownerUserId={ownerUserId}
                  />
                  {message.requirementId && <RequirementButton scope={{ survey_id: message.requirementId }} />}
                  {message.role === "assistant" && message.taskReference ? (
                    <TaskReplyInspector
                      lookup={{ ownerUserId, conversationId: message.taskReference.conversation_id,
                        turnId: message.taskReference.turn_id, userMessageId: message.taskReference.user_message_id }}
                      taskId={message.taskReference.task_id} replyId={message.message_id}
                      revision={turns.get(message.turn_id)?.probeRevision} port={runInspectorPort}
                      realtime={realtime && message.taskReference.conversation_id === conversationId}
                    />
                  ) : null}
                  {message.role === "user" && turns.get(message.turn_id)?.user_message_id === message.message_id && (
                    <RunInspectorLauncher
                      realtime={realtime}
                      expectsGraph={taskTurns.has(message.turn_id)}
                      revision={turns.get(message.turn_id)?.probeRevision}
                      hasStoredTaskGraph={turns.get(message.turn_id)?.hasStoredTaskGraph}
                      lookup={{
                        ownerUserId,
                        conversationId,
                        turnId: message.turn_id,
                        userMessageId: message.message_id,
                      }}
                      port={runInspectorPort}
                    />
                  )}
                </ConversationMessage>
              ))}
            </div>
            {unattached.length > 0 && (
              <section className="ask-user-unattached" aria-label="等待回复的任务">
                <header><strong>等待你的回复</strong><small>对应消息尚未加载，仍可直接处理</small></header>
                <AskUserPromptList prompts={unattached} port={askUserPort} onResolved={reconcile} />
              </section>
            )}
            {askUserLoading && <span className="ask-user-loading"><span className="mini-spinner" />正在检查交互请求…</span>}
            {askUserError && <p className="history-error">交互请求刷新失败：{askUserError}</p>}
            {phase.snapshot.messages.length === 0 && !phase.snapshot.unavailable_turn_ids?.length && <p className="conversation-empty">
              {preview ? "本机暂无历史记录，重连后可查看云端记录。" : "还没有消息"}
            </p>}
          </div>
        </div>
        {timelineViewport.unreadNewerCount > 0 ? (
          <button
            aria-live="polite"
            className="conversation-newer"
            onClick={timelineViewport.jumpToLatest}
            type="button"
          >
            ↓ {timelineViewport.unreadNewerCount} 条新任务动态
          </button>
        ) : null}
      </div>
      <ConversationComposer
        ownerUserId={ownerUserId}
        conversationId={conversationId}
        history={phase.snapshot}
        port={composerPort}
        attachmentPort={attachmentPort}
        runtimeSettingsPort={runtimeSettingsPort}
        availableCapabilities={agentBound ? [] : undefined}
        showRuntimeControls={!agentBound}
        onAccepted={reconcile}
      />
      <RunInspectorSheet port={runInspectorPort} realtime={realtime} />
    </section>
  );
}

export function ConversationMessage({
  after,
  assistantName,
  content,
  createdAtUnixMs,
  role,
  children,
}: {
  after?: ReactNode;
  assistantName: string;
  content: unknown;
  createdAtUnixMs: number;
  role: "user" | "assistant";
  children?: ReactNode;
}) {
  const timestamp = conversationMessageTimestamp(createdAtUnixMs);
  const senderName = role === "user" ? "你" : assistantName.trim() || "叽咕狸";
  const messageText = displayText(content);
  return (
    <div className={`message-row message-row--${role}`}>
      <span className={`message-avatar message-avatar--${role}`} aria-hidden="true">
        {role === "user" ? "●" : "✦"}
      </span>
      <div className="message-column">
        <article className={`message-bubble message-bubble--${role}`}>
          <header className="message-meta">
            <strong>{senderName}</strong>
            {timestamp.dateTime ? (
              <time dateTime={timestamp.dateTime}>{timestamp.label}</time>
            ) : (
              <span>{timestamp.label}</span>
            )}
          </header>
          {role === "assistant" && messageText.trim() ? (
            <div className="message-markdown">
              <SafeMarkdownPreview markdown={messageText} />
            </div>
          ) : (
            <span className="message-content">{messageText}</span>
          )}
          {children}
        </article>
        {after}
      </div>
    </div>
  );
}

export function formatConversationMessageTime(unixMs: number, locale?: string): string {
  const date = new Date(unixMs);
  if (!Number.isFinite(unixMs) || Number.isNaN(date.getTime())) return "时间未知";
  return new Intl.DateTimeFormat(locale, {
    hour: "2-digit",
    minute: "2-digit",
  }).format(date);
}

function conversationMessageTimestamp(unixMs: number): { label: string; dateTime: string | null } {
  const date = new Date(unixMs);
  if (!Number.isFinite(unixMs) || Number.isNaN(date.getTime())) {
    return { label: "时间未知", dateTime: null };
  }
  return {
    label: formatConversationMessageTime(unixMs),
    dateTime: date.toISOString(),
  };
}

function AskUserPromptList({
  prompts,
  port,
  onResolved,
}: {
  prompts: AskUserPrompt[];
  port: AskUserPort;
  onResolved(): Promise<void>;
}) {
  if (prompts.length === 0) return null;
  return (
    <div className="ask-user-prompt-list">
      {prompts.map((prompt) => (
        <AskUserPromptCard
          key={`${prompt.sessionId}:${prompt.id}`}
          prompt={prompt}
          port={port}
          onResolved={onResolved}
        />
      ))}
    </div>
  );
}

type PersistedAttachment = ConversationHistorySnapshot["attachments"][number];

function MessageAttachments({
  attachments,
  attachmentPort,
  ownerUserId,
  conversationId,
}: {
  attachments: PersistedAttachment[];
  attachmentPort: ConversationAttachmentPort;
  ownerUserId: string;
  conversationId: string;
}) {
  const [drafts, setDrafts] = useState<ConversationAttachmentDraft[]>([]);
  const [error, setError] = useState<string | null>(null);
  const [preview, setPreview] = useState<{
    draft: ConversationAttachmentDraft;
    authorizedLocalRef: string;
  } | null>(null);
  const references = attachments.map((attachment) => attachment.authorized_local_ref);
  const referenceKey = references.join("|");

  useEffect(() => {
    let disposed = false;
    setDrafts([]);
    setError(null);
    if (references.length === 0) return () => { disposed = true; };
    void attachmentPort.loadPersisted({
      ownerUserId,
      conversationId,
      draftGeneration: 0,
    }, references).then((loaded) => {
      if (!disposed) setDrafts(loaded);
    }).catch((reason: unknown) => {
      if (!disposed) setError(errorMessage(reason));
    });
    return () => { disposed = true; };
  // referenceKey is the stable identity for this message's immutable attachment records.
  // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [attachmentPort, conversationId, ownerUserId, referenceKey]);

  if (attachments.length === 0) return null;
  return (
    <>
      <div className="message-attachments" aria-label="消息附件">
        {drafts.map((draft) => {
          const record = attachments.find((attachment) => attachment.attachment_id === draft.id);
          if (!record) return null;
          return (
            <button
              className="message-attachment"
              key={draft.id}
              onClick={() => setPreview({
                draft,
                authorizedLocalRef: record.authorized_local_ref,
              })}
              type="button"
            >
              <span aria-hidden="true">{draft.kind === "image" ? "▧" : draft.kind === "audio" ? "♪" : "▤"}</span>
              <strong>{draft.name}</strong>
              <small>{formatAttachmentSize(draft.byteSize)}</small>
            </button>
          );
        })}
        {drafts.length === 0 && !error ? <span className="mini-spinner" aria-label="正在加载消息附件" /> : null}
        {error ? <small className="message-attachments__error">{error}</small> : null}
      </div>
      {preview ? (
        <AttachmentPreview
          attachment={preview.draft}
          attachmentPort={attachmentPort}
          authorizedLocalRef={preview.authorizedLocalRef}
          conversationId={conversationId}
          onClose={() => setPreview(null)}
          ownerUserId={ownerUserId}
        />
      ) : null}
    </>
  );
}

function displayText(content: unknown): string {
  if (typeof content === "string") return content;
  if (content && typeof content === "object") {
    const value = content as Record<string, unknown>;
    for (const key of ["text", "content", "report", "answer", "error", "message"]) {
      if (typeof value[key] === "string" && value[key].trim()) return value[key];
    }
  }
  return "";
}

function errorMessage(error: unknown) {
  if (error instanceof Error && error.message.trim()) return error.message;
  if (typeof error === "string" && error.trim()) return error;
  return "无法读取消息附件。";
}
