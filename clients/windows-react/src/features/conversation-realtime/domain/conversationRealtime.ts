export interface ConversationRealtimeCursor {
  nextCursor: number;
  conversationVersion: number;
  affected: boolean;
  localTurnIds?: string[] | null;
  runIds?: string[];
  taskTurnIds?: string[];
  refreshTranscript?: boolean;
}

export interface ConversationRealtimeSnapshot {
  cursor: number | null;
  conversationVersion: number;
  error: string | null;
}

export interface ConversationRunActivity {
  runIds: string[];
  taskTurnIds: string[];
  refreshedTurnIds: string[];
  reconcile: boolean;
}
