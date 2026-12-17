export interface ConversationRealtimeCursor {
  nextCursor: number;
  conversationVersion: number;
  affected: boolean;
  localTurnIds?: string[] | null;
  refreshTranscript?: boolean;
}

export interface ConversationRealtimeSnapshot {
  cursor: number | null;
  conversationVersion: number;
  error: string | null;
}
