import type { ConversationHistoryPage } from "../../../contracts/conversationRunContract";

export interface ConversationHistoryPort {
  loadHistory(
    ownerUserId: string,
    conversationId: string,
    beforeCursor?: string,
    localTurnIds?: string[],
  ): Promise<ConversationHistoryPage>;
}
