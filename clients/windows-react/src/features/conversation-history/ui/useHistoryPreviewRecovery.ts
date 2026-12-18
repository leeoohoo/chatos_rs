import { useEffect } from "react";
import { useConversationHistoryStore } from "../application/conversationHistoryStore";
import type { ConversationHistoryPort } from "../ports/ConversationHistoryPort";

// Keep the automatic attempts bounded to the macOS retry schedule. An online
// event or manual retry remains available after the last scheduled attempt.
const retryDelays = [2000, 5000, 10000, 20000];

export function useHistoryPreviewRecovery(
  preview: boolean | undefined, ownerUserId: string, conversationId: string, port: ConversationHistoryPort,
) {
  useEffect(() => {
    if (!preview) return;
    let timer: number | undefined;
    let disposed = false;
    const retry = async () => {
      const state = useConversationHistoryStore.getState();
      if (disposed || state.ownerUserId !== ownerUserId || state.conversationId !== conversationId
        || state.phase.kind !== "ready" || !state.phase.snapshot.isLocalPreview) return true;
      return state.refreshLatest(port);
    };
    const schedule = (attempt: number) => {
      const delay = retryDelays[attempt];
      if (disposed || delay === undefined) return;
      timer = window.setTimeout(async () => {
        if (!await retry()) schedule(attempt + 1);
      }, delay);
    };
    const online = () => { void retry(); };
    window.addEventListener("online", online);
    schedule(0);
    return () => {
      disposed = true;
      window.clearTimeout(timer);
      window.removeEventListener("online", online);
    };
  }, [preview, port, ownerUserId, conversationId]);
}
