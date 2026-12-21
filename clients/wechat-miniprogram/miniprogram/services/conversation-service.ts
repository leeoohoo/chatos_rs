import type {
  CompactHistoryPage,
  CompanionTaskListResponse,
  CompanionResource,
  Conversation,
  ConversationRuntimeContext,
  GuidanceResponse,
  SendMessageResponse,
} from '../models/api'
import { apiRequest } from './api-client'

export const conversationService = {
  resources(deviceId: string): Promise<CompanionResource[]> {
    return apiRequest({
      surface: 'local',
      path: `/companion/devices/${encodeURIComponent(deviceId)}/resources`,
    })
  },

  resolveResource(deviceId: string, resourceId: string): Promise<CompanionResource> {
    return apiRequest({
      surface: 'local',
      path: `/companion/devices/${encodeURIComponent(deviceId)}/resources/resolve`,
      method: 'POST',
      data: { resource_id: resourceId },
    })
  },

  get(deviceId: string, id: string): Promise<Conversation> {
    return apiRequest({ surface: 'local', path: `${base(deviceId)}/conversations/${encodeURIComponent(id)}` })
  },

  history(deviceId: string, id: string, before?: string): Promise<CompactHistoryPage> {
    const query = before ? `?limit=20&before=${encodeURIComponent(before)}` : '?limit=10'
    return apiRequest({
      surface: 'local',
      path: `${base(deviceId)}/conversations/${encodeURIComponent(id)}/history${query}`,
    })
  },

  runtimeContext(deviceId: string, id: string): Promise<ConversationRuntimeContext | null> {
    return apiRequest({
      surface: 'local',
      path: `${base(deviceId)}/conversations/${encodeURIComponent(id)}/state`,
    })
  },

  tasks(
    deviceId: string,
    conversationId: string,
    messageId: string,
    taskId?: string,
  ): Promise<CompanionTaskListResponse> {
    const query = taskId ? `?task_id=${encodeURIComponent(taskId)}` : ''
    return apiRequest({
      surface: 'local',
      path: `${base(deviceId)}/conversations/${encodeURIComponent(conversationId)}/messages/${encodeURIComponent(messageId)}/tasks${query}`,
      clearSessionOnUnauthorized: false,
    })
  },

  send(deviceId: string, id: string, content: string, turnId: string, clientMessageId: string, reviewTaskId?: string): Promise<SendMessageResponse> {
    return apiRequest({
      surface: 'local',
      path: `${base(deviceId)}/conversations/${encodeURIComponent(id)}/messages`,
      method: 'POST',
      data: { content, turn_id: turnId, client_message_id: clientMessageId, ...(reviewTaskId ? { review_task_id: reviewTaskId } : {}) },
    })
  },

  guidance(deviceId: string, id: string, turnId: string, content: string, clientMessageId: string, reviewTaskId?: string): Promise<GuidanceResponse> {
    return apiRequest({
      surface: 'local',
      path: `${base(deviceId)}/conversations/${encodeURIComponent(id)}/guidance`,
      method: 'POST',
      data: { turn_id: turnId, content, client_message_id: clientMessageId, ...(reviewTaskId ? { review_task_id: reviewTaskId } : {}) },
    })
  },

  stop(deviceId: string, id: string, turnId?: string): Promise<{ success: boolean }> {
    return apiRequest({
      surface: 'local',
      path: `${base(deviceId)}/conversations/${encodeURIComponent(id)}/stop`,
      method: 'POST',
      data: { turn_id: turnId },
    })
  },
}

function base(deviceId: string): string {
  return `/companion/devices/${encodeURIComponent(deviceId)}`
}
