import { useEffect } from "react";
import { useConversationRealtimeStore } from "../application/conversationRealtimeStore";
import type { ConversationRunActivity } from "../domain/conversationRealtime";
import type { ConversationRealtimePort } from "../ports/ConversationRealtimePort";

const POLL_INTERVAL_MILLISECONDS = 850;
const RETRY_INTERVAL_MILLISECONDS = 1_500;

export function ConversationRealtimeObserver({
  ownerUserId,
  conversationId,
  conversationVersion,
  port,
  onAffected,
  onRuns,
}: {
  ownerUserId: string;
  conversationId: string;
  conversationVersion: number;
  port: ConversationRealtimePort;
  onAffected(localTurnIds: string[] | null, refreshTranscript: boolean): Promise<void>;
  onRuns?(activity: ConversationRunActivity): void;
}) {
  const activate = useConversationRealtimeStore((state) => state.activate);
  const poll = useConversationRealtimeStore((state) => state.poll);

  useEffect(() => {
    activate(ownerUserId, conversationId, conversationVersion);
  }, [activate, conversationId, conversationVersion, ownerUserId]);

  useEffect(() => {
    let cancelled = false;
    let timer: ReturnType<typeof setTimeout> | undefined;
    const run = async () => {
      await poll(port, onAffected, onRuns);
      if (cancelled) return;
      const failed = useConversationRealtimeStore.getState().snapshot.error != null;
      timer = setTimeout(run, failed ? RETRY_INTERVAL_MILLISECONDS : POLL_INTERVAL_MILLISECONDS);
    };
    void run();
    return () => {
      cancelled = true;
      if (timer) clearTimeout(timer);
    };
  }, [conversationId, onAffected, onRuns, ownerUserId, poll, port]);

  useEffect(() => () => {
    const current = useConversationRealtimeStore.getState();
    if (current.ownerUserId === ownerUserId && current.conversationId === conversationId) current.reset();
  }, [conversationId, ownerUserId]);

  return null;
}
