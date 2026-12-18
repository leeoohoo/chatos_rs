// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

import { Form } from 'antd';
import { useEffect, useRef, useState } from 'react';

import { api } from '../../api';
import type {
  AgentDirectoryQuery,
  EngineAgentConversation,
  EngineAgentDirectoryItem,
  EngineAgentProject,
  EngineSubjectMemory,
} from '../../types';
import { textOrUndefined } from '../utils';
import { useThreadExplorer } from './useThreadExplorer';

const DEFAULT_AGENT_PAGE_SIZE = 20;
const DEFAULT_CONVERSATION_PAGE_SIZE = 20;
const DEFAULT_MEMORY_PAGE_SIZE = 10;

export const DEFAULT_AGENT_FILTERS: AgentDirectoryQuery = {
  tenant_id: '',
  source_id: '',
  agent_id: '',
  limit: DEFAULT_AGENT_PAGE_SIZE,
  offset: 0,
};

type AgentExplorerOptions = {
  onError?: (message: string) => void;
};

type AgentDetailTab = 'memories' | 'projects' | 'threads';

function agentScopeKey(agent?: EngineAgentDirectoryItem | null): string {
  if (!agent) return '';
  return `${agent.tenant_id}::${agent.source_id}::${agent.agent_subject_id}`;
}

export function buildAgentFilters(values: AgentDirectoryQuery): AgentDirectoryQuery {
  return {
    tenant_id: textOrUndefined(values.tenant_id),
    source_id: textOrUndefined(values.source_id),
    agent_id: textOrUndefined(values.agent_id),
    limit: Math.max(1, values.limit ?? DEFAULT_AGENT_PAGE_SIZE),
    offset: 0,
  };
}

export function useAgentExplorer(options?: AgentExplorerOptions) {
  const [filterForm] = Form.useForm<AgentDirectoryQuery>();
  const [filters, setFilters] = useState<AgentDirectoryQuery>(DEFAULT_AGENT_FILTERS);
  const [agents, setAgents] = useState<EngineAgentDirectoryItem[]>([]);
  const [agentPage, setAgentPage] = useState(1);
  const [agentPageSize, setAgentPageSize] = useState(DEFAULT_AGENT_PAGE_SIZE);
  const [agentHasMore, setAgentHasMore] = useState(false);
  const [selectedAgent, setSelectedAgent] = useState<EngineAgentDirectoryItem | null>(null);
  const [projects, setProjects] = useState<EngineAgentProject[]>([]);
  const [conversations, setConversations] = useState<EngineAgentConversation[]>([]);
  const [conversationPage, setConversationPage] = useState(1);
  const [conversationPageSize, setConversationPageSize] = useState(DEFAULT_CONVERSATION_PAGE_SIZE);
  const [conversationHasMore, setConversationHasMore] = useState(false);
  const [selectedConversation, setSelectedConversation] = useState<EngineAgentConversation | null>(null);
  const [selectedProject, setSelectedProject] = useState<EngineAgentProject | null>(null);
  const [agentMemories, setAgentMemories] = useState<EngineSubjectMemory[]>([]);
  const [agentMemoryPage, setAgentMemoryPage] = useState(1);
  const [agentMemoryPageSize, setAgentMemoryPageSize] = useState(DEFAULT_MEMORY_PAGE_SIZE);
  const [agentMemoryHasMore, setAgentMemoryHasMore] = useState(false);
  const [projectMemories, setProjectMemories] = useState<EngineSubjectMemory[]>([]);
  const [projectMemoryPage, setProjectMemoryPage] = useState(1);
  const [projectMemoryPageSize, setProjectMemoryPageSize] = useState(DEFAULT_MEMORY_PAGE_SIZE);
  const [projectMemoryHasMore, setProjectMemoryHasMore] = useState(false);
  const [agentsLoading, setAgentsLoading] = useState(false);
  const [agentMemoriesLoading, setAgentMemoriesLoading] = useState(false);
  const [projectsLoading, setProjectsLoading] = useState(false);
  const [conversationsLoading, setConversationsLoading] = useState(false);
  const [projectMemoriesLoading, setProjectMemoriesLoading] = useState(false);
  const [agentMemoriesLoaded, setAgentMemoriesLoaded] = useState(false);
  const [projectsLoaded, setProjectsLoaded] = useState(false);
  const [conversationsLoaded, setConversationsLoaded] = useState(false);
  const directoryRequestRef = useRef(0);
  const detailRequestRef = useRef(0);
  const projectRequestRef = useRef(0);
  const conversationRequestRef = useRef(0);
  const selectedAgentKeyRef = useRef('');
  const threadExplorer = useThreadExplorer('data', {
    autoLoad: false,
    onError: options?.onError,
  });

  const reportError = (message: string) => options?.onError?.(message);

  const clearConversation = () => {
    conversationRequestRef.current += 1;
    setSelectedConversation(null);
    threadExplorer.clearThreadDetails();
  };

  const clearProject = () => {
    projectRequestRef.current += 1;
    setSelectedProject(null);
    setProjectMemories([]);
    setProjectMemoryPage(1);
    setProjectMemoryHasMore(false);
    setProjectMemoriesLoading(false);
  };

  const clearAgentDetails = () => {
    detailRequestRef.current += 1;
    projectRequestRef.current += 1;
    conversationRequestRef.current += 1;
    selectedAgentKeyRef.current = '';
    threadExplorer.clearThreadDetails();
    setSelectedAgent(null);
    setProjects([]);
    setConversations([]);
    setSelectedConversation(null);
    setSelectedProject(null);
    setAgentMemories([]);
    setAgentMemoryPage(1);
    setAgentMemoryHasMore(false);
    setProjectMemories([]);
    setProjectMemoryPage(1);
    setProjectMemoryHasMore(false);
    setAgentMemoriesLoaded(false);
    setProjectsLoaded(false);
    setConversationsLoaded(false);
    setAgentMemoriesLoading(false);
    setProjectsLoading(false);
    setConversationsLoading(false);
    setProjectMemoriesLoading(false);
    setConversationPage(1);
    setConversationHasMore(false);
  };

  const loadAgentMemories = async (
    agent: EngineAgentDirectoryItem,
    ownerAgentKey = selectedAgentKeyRef.current,
    page = 1,
    pageSize = agentMemoryPageSize,
  ) => {
    const requestId = detailRequestRef.current + 1;
    detailRequestRef.current = requestId;
    setAgentMemoriesLoading(true);
    try {
      const memories = await api.listSubjectMemories(agent.agent_subject_id, {
        tenant_id: agent.tenant_id,
        source_id: agent.source_id,
        memory_type: 'agent_memory',
        limit: pageSize + 1,
        offset: (page - 1) * pageSize,
      });
      if (detailRequestRef.current !== requestId || selectedAgentKeyRef.current !== ownerAgentKey) return;
      setAgentMemories(memories.slice(0, pageSize));
      setAgentMemoryPage(page);
      setAgentMemoryPageSize(pageSize);
      setAgentMemoryHasMore(memories.length > pageSize);
      setAgentMemoriesLoaded(true);
    } catch (error) {
      if (detailRequestRef.current === requestId) reportError(`加载 Agent 记忆失败：${String(error)}`);
    } finally {
      if (detailRequestRef.current === requestId) setAgentMemoriesLoading(false);
    }
  };

  const loadProjects = async (
    agent: EngineAgentDirectoryItem,
    ownerAgentKey = selectedAgentKeyRef.current,
  ) => {
    const requestId = projectRequestRef.current + 1;
    projectRequestRef.current = requestId;
    setProjectsLoading(true);
    try {
      const items = await api.listAgentProjects(agent.agent_subject_id, {
        tenant_id: agent.tenant_id,
        source_id: agent.source_id,
      });
      if (projectRequestRef.current !== requestId || selectedAgentKeyRef.current !== ownerAgentKey) return;
      setProjects(items);
      setProjectsLoaded(true);
    } catch (error) {
      if (projectRequestRef.current === requestId) reportError(`加载 Agent 项目失败：${String(error)}`);
    } finally {
      if (projectRequestRef.current === requestId) setProjectsLoading(false);
    }
  };

  const loadConversations = async (
    agent: EngineAgentDirectoryItem,
    page = 1,
    pageSize = conversationPageSize,
    ownerAgentKey = selectedAgentKeyRef.current,
  ) => {
    const requestId = conversationRequestRef.current + 1;
    conversationRequestRef.current = requestId;
    setConversationsLoading(true);
    try {
      const items = await api.listAgentConversations(agent.agent_subject_id, {
        tenant_id: agent.tenant_id,
        source_id: agent.source_id,
        limit: pageSize + 1,
        offset: (page - 1) * pageSize,
      });
      if (conversationRequestRef.current !== requestId || selectedAgentKeyRef.current !== ownerAgentKey) return;
      setConversations(items.slice(0, pageSize));
      setConversationPage(page);
      setConversationPageSize(pageSize);
      setConversationHasMore(items.length > pageSize);
      setConversationsLoaded(true);
    } catch (error) {
      if (conversationRequestRef.current === requestId) reportError(`加载 Agent 线程失败：${String(error)}`);
    } finally {
      if (conversationRequestRef.current === requestId) setConversationsLoading(false);
    }
  };

  const selectConversation = async (
    conversation: EngineAgentConversation,
    ownerAgentKey = selectedAgentKeyRef.current,
  ) => {
    const requestId = conversationRequestRef.current + 1;
    conversationRequestRef.current = requestId;
    setSelectedConversation(conversation);
    try {
      const thread = await api.getThread(conversation.thread_id, {
        tenant_id: conversation.tenant_id,
        source_id: conversation.source_id,
      });
      if (conversationRequestRef.current !== requestId || selectedAgentKeyRef.current !== ownerAgentKey) return;
      if (!thread) {
        reportError('该会话对应的原始线程不存在');
        return;
      }
      threadExplorer.setDetailTab('records');
      const isExecutionThread = ['agent_task', 'todo_execution', 'agent_team_run'].includes(conversation.thread_kind);
      const isCommunicationThread = conversation.thread_kind === 'agent_conversation';
      const usesConversationScope = !isExecutionThread && !isCommunicationThread;
      await threadExplorer.loadThreadDetails(thread, {
        resetPage: true,
        recordScope: isCommunicationThread
          ? {}
          : {
              projectId: conversation.project_subject_id ?? undefined,
              projectIdMissing: !conversation.project_subject_id,
              conversationId: usesConversationScope ? conversation.conversation_id ?? undefined : undefined,
              conversationIdMissing: usesConversationScope && !conversation.conversation_id,
            },
      });
    } catch (error) {
      if (conversationRequestRef.current === requestId) reportError(`加载会话详情失败：${String(error)}`);
    }
  };

  const loadProjectMemories = async (
    project: EngineAgentProject,
    ownerAgentKey = selectedAgentKeyRef.current,
    page = 1,
    pageSize = projectMemoryPageSize,
  ) => {
    const requestId = projectRequestRef.current + 1;
    projectRequestRef.current = requestId;
    setSelectedProject(project);
    setProjectMemories([]);
    setProjectMemoriesLoading(true);
    try {
      const memories = await api.listSubjectMemories(project.project_subject_id, {
        tenant_id: project.tenant_id,
        source_id: project.source_id,
        memory_type: 'project_summary',
        limit: pageSize + 1,
        offset: (page - 1) * pageSize,
      });
      if (projectRequestRef.current === requestId && selectedAgentKeyRef.current === ownerAgentKey) {
        setProjectMemories(memories.slice(0, pageSize));
        setProjectMemoryPage(page);
        setProjectMemoryPageSize(pageSize);
        setProjectMemoryHasMore(memories.length > pageSize);
      }
    } catch (error) {
      if (projectRequestRef.current === requestId) reportError(`加载项目总结失败：${String(error)}`);
    } finally {
      if (projectRequestRef.current === requestId) setProjectMemoriesLoading(false);
    }
  };

  const selectAgent = async (agent: EngineAgentDirectoryItem) => {
    clearAgentDetails();
    const key = agentScopeKey(agent);
    selectedAgentKeyRef.current = key;
    setSelectedAgent(agent);
    await loadAgentMemories(agent, key);
  };

  const loadAgentTab = async (tab: AgentDetailTab) => {
    if (!selectedAgent) return;
    if (tab === 'memories' && !agentMemoriesLoaded && !agentMemoriesLoading) await loadAgentMemories(selectedAgent);
    if (tab === 'projects' && !projectsLoaded && !projectsLoading) await loadProjects(selectedAgent);
    if (tab === 'threads' && !conversationsLoaded && !conversationsLoading) {
      await loadConversations(selectedAgent, 1, conversationPageSize);
    }
  };

  const loadAgents = async (
    nextFilters = filters,
    page = agentPage,
    pageSize = nextFilters.limit ?? agentPageSize,
  ) => {
    const normalizedPageSize = Math.max(1, pageSize);
    const requestId = directoryRequestRef.current + 1;
    directoryRequestRef.current = requestId;
    setAgentsLoading(true);
    try {
      const items = await api.listAgents({
        ...nextFilters,
        limit: normalizedPageSize + 1,
        offset: (page - 1) * normalizedPageSize,
      });
      if (directoryRequestRef.current !== requestId) return;
      setAgents(items.slice(0, normalizedPageSize));
      setAgentPage(page);
      setAgentPageSize(normalizedPageSize);
      setAgentHasMore(items.length > normalizedPageSize);
      clearAgentDetails();
    } catch (error) {
      if (directoryRequestRef.current === requestId) reportError(`加载 Agent 列表失败：${String(error)}`);
    } finally {
      if (directoryRequestRef.current === requestId) setAgentsLoading(false);
    }
  };

  useEffect(() => {
    void loadAgents(DEFAULT_AGENT_FILTERS, 1, DEFAULT_AGENT_PAGE_SIZE);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);

  const applyFilters = async () => {
    try {
      const nextFilters = buildAgentFilters(await filterForm.validateFields());
      const pageSize = nextFilters.limit ?? DEFAULT_AGENT_PAGE_SIZE;
      setFilters(nextFilters);
      await loadAgents(nextFilters, 1, pageSize);
    } catch (error) {
      const text = String(error);
      if (!text.includes('validate')) reportError(`应用 Agent 筛选失败：${text}`);
    }
  };

  const resetFilters = async () => {
    filterForm.setFieldsValue(DEFAULT_AGENT_FILTERS);
    setFilters(DEFAULT_AGENT_FILTERS);
    await loadAgents(DEFAULT_AGENT_FILTERS, 1, DEFAULT_AGENT_PAGE_SIZE);
  };

  const handleAgentPageChange = async (page: number, pageSize: number) => {
    const nextFilters = { ...filters, limit: pageSize, offset: 0 };
    filterForm.setFieldValue('limit', pageSize);
    setFilters(nextFilters);
    await loadAgents(nextFilters, pageSize === agentPageSize ? page : 1, pageSize);
  };

  const handleConversationPageChange = async (page: number, pageSize: number) => {
    if (!selectedAgent) return;
    clearConversation();
    await loadConversations(selectedAgent, pageSize === conversationPageSize ? page : 1, pageSize);
  };

  const handleAgentMemoryPageChange = async (page: number, pageSize: number) => {
    if (!selectedAgent) return;
    await loadAgentMemories(
      selectedAgent,
      selectedAgentKeyRef.current,
      pageSize === agentMemoryPageSize ? page : 1,
      pageSize,
    );
  };

  const handleProjectMemoryPageChange = async (page: number, pageSize: number) => {
    if (!selectedProject) return;
    await loadProjectMemories(
      selectedProject,
      selectedAgentKeyRef.current,
      pageSize === projectMemoryPageSize ? page : 1,
      pageSize,
    );
  };

  return {
    filterForm,
    filters,
    agents,
    agentPage,
    agentPageSize,
    agentHasMore,
    selectedAgent,
    projects,
    conversations,
    conversationPage,
    conversationPageSize,
    conversationHasMore,
    selectedConversation,
    selectedProject,
    agentMemories,
    agentMemoryPage,
    agentMemoryPageSize,
    agentMemoryHasMore,
    projectMemories,
    projectMemoryPage,
    projectMemoryPageSize,
    projectMemoryHasMore,
    agentsLoading,
    agentMemoriesLoading,
    projectsLoading,
    conversationsLoading,
    projectMemoriesLoading,
    loadAgents,
    selectAgent,
    closeAgentDetails: clearAgentDetails,
    loadAgentTab,
    selectProject: loadProjectMemories,
    closeProject: clearProject,
    selectConversation,
    closeConversation: clearConversation,
    handleAgentPageChange,
    handleConversationPageChange,
    handleAgentMemoryPageChange,
    handleProjectMemoryPageChange,
    applyFilters,
    resetFilters,
    threadExplorer,
  };
}
