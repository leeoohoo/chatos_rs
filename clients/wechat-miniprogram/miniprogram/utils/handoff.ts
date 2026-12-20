// Only a digest and routing keys are persisted. An acknowledgement can be lost
// after the desktop has committed the user message and started the worker.
export type PendingHandoff = {
  digest: string
  clientMessageId: string
  turnId: string
  guidance: boolean
  createdAt: number
}

export function prepareHandoff(
  pending: PendingHandoff | undefined, digest: string, activeTurnId: string,
  id: string, now: number,
): PendingHandoff {
  if (pending && pending.digest === digest && pending.clientMessageId && pending.turnId &&
      typeof pending.guidance === 'boolean' && now - pending.createdAt < 86400000) return pending
  return { digest, clientMessageId: id, guidance: Boolean(activeTurnId), turnId: activeTurnId || id, createdAt: now }
}

export function matchesReceipt(pending: PendingHandoff, messages: { id: string, role: string }[]) {
  return messages.some(message => message.role === 'user' && message.id === 'message_companion_' + pending.clientMessageId)
}

export function needsRetarget(pending: PendingHandoff, activeTurnId: string) {
  return pending.guidance ? pending.turnId !== activeTurnId : Boolean(activeTurnId && pending.turnId !== activeTurnId)
}
