import type { CompanionApproval } from '../../models/api'

export type ApprovalView = CompanionApproval & {
  riskLabel: string
  createdLabel: string
  canAccept: boolean
  canAcceptForSession: boolean
  canDecline: boolean
  resolving: boolean
}

export function approvalView(
  approval: CompanionApproval,
  resolving: boolean,
): ApprovalView {
  const risk = approval.risk.toLowerCase()
  return {
    ...approval,
    riskLabel: risk === 'high' ? '高风险' : risk === 'medium' ? '中风险' : risk === 'low' ? '低风险' : approval.risk,
    createdLabel: approval.created_at ? new Date(approval.created_at).toLocaleTimeString() : '',
    canAccept: approval.available_decisions.includes('accept'),
    canAcceptForSession: approval.available_decisions.includes('acceptForSession'),
    canDecline: approval.available_decisions.includes('decline'),
    resolving,
  }
}
