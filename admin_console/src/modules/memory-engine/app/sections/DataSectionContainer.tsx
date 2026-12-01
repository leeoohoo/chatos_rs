// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
// Required Notice: Copyright (c) 2025 AI Chat Team

import { App } from 'antd';
import { useEffect, useState } from 'react';

import { userServiceApi } from '../../api/userService';
import { useAgentExplorer } from '../hooks/useAgentExplorer';
import { DataSection } from './DataSection';
import type { UserLabelMap } from './data/types';

type DataSectionContainerProps = {
  refreshNonce?: number;
};

export function DataSectionContainer(props: DataSectionContainerProps) {
  const { refreshNonce = 0 } = props;
  const { message } = App.useApp();
  const [tenantLabelsById, setTenantLabelsById] = useState<UserLabelMap>({});
  const agentExplorer = useAgentExplorer({
    onError: (error) => {
      message.error(error);
    },
  });

  useEffect(() => {
    if (refreshNonce > 0) {
      void agentExplorer.loadAgents();
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [refreshNonce]);

  useEffect(() => {
    const tenantIds = Array.from(
      new Set(
        agentExplorer.agents
          .map((agent) => agent.tenant_id?.trim())
          .filter((tenantId): tenantId is string => Boolean(tenantId)),
      ),
    );
    if (tenantIds.length === 0) {
      setTenantLabelsById({});
      return;
    }

    let cancelled = false;
    const tenantIdSet = new Set(tenantIds);

    const loadTenantLabels = async () => {
      try {
        const users = await userServiceApi.listUserOptions(tenantIds);
        if (cancelled) {
          return;
        }
        setTenantLabelsById(
          users.reduce<UserLabelMap>((acc, user) => {
            if (tenantIdSet.has(user.id)) {
              acc[user.id] = {
                username: user.username,
                display_name: user.display_name,
              };
            }
            return acc;
          }, {}),
        );
      } catch (error) {
        if (!cancelled) {
          console.warn('Failed to load memory tenant labels from user_service', error);
          setTenantLabelsById({});
        }
      }
    };

    void loadTenantLabels();

    return () => {
      cancelled = true;
    };
  }, [agentExplorer.agents]);

  const threadExplorer = agentExplorer.threadExplorer;

  return (
    <DataSection
      form={agentExplorer.filterForm}
      initialValues={agentExplorer.filters}
      loading={agentExplorer.agentsLoading}
      threadsLoading={threadExplorer.threadsLoading}
      threadDetailLoading={threadExplorer.threadDetailLoading}
      threadRecordsLoading={threadExplorer.threadRecordsLoading}
      onApplyFilters={() => void agentExplorer.applyFilters()}
      onResetFilters={() => void agentExplorer.resetFilters()}
      onReload={() => void agentExplorer.loadAgents()}
      agents={agentExplorer.agents}
      agentsLoading={agentExplorer.agentsLoading}
      agentPage={agentExplorer.agentPage}
      agentPageSize={agentExplorer.agentPageSize}
      agentHasMore={agentExplorer.agentHasMore}
      onAgentPageChange={(page, pageSize) =>
        void agentExplorer.handleAgentPageChange(page, pageSize)
      }
      selectedAgent={agentExplorer.selectedAgent}
      onSelectAgent={(agent) => void agentExplorer.selectAgent(agent)}
      onCloseAgent={agentExplorer.closeAgentDetails}
      onAgentTabChange={(tab) => void agentExplorer.loadAgentTab(tab)}
      projects={agentExplorer.projects}
      projectsLoading={agentExplorer.projectsLoading}
      conversations={agentExplorer.conversations}
      conversationsLoading={agentExplorer.conversationsLoading}
      conversationPage={agentExplorer.conversationPage}
      conversationPageSize={agentExplorer.conversationPageSize}
      conversationHasMore={agentExplorer.conversationHasMore}
      onConversationPageChange={(page, pageSize) =>
        void agentExplorer.handleConversationPageChange(page, pageSize)
      }
      selectedConversation={agentExplorer.selectedConversation}
      onSelectConversation={(conversation) => void agentExplorer.selectConversation(conversation)}
      onCloseConversation={agentExplorer.closeConversation}
      selectedProject={agentExplorer.selectedProject}
      onSelectProject={(project) => void agentExplorer.selectProject(project)}
      onCloseProject={agentExplorer.closeProject}
      agentMemories={agentExplorer.agentMemories}
      agentMemoriesLoading={agentExplorer.agentMemoriesLoading}
      agentMemoryPage={agentExplorer.agentMemoryPage}
      agentMemoryPageSize={agentExplorer.agentMemoryPageSize}
      agentMemoryHasMore={agentExplorer.agentMemoryHasMore}
      onAgentMemoryPageChange={(page, pageSize) =>
        void agentExplorer.handleAgentMemoryPageChange(page, pageSize)
      }
      projectMemories={agentExplorer.projectMemories}
      projectMemoriesLoading={agentExplorer.projectMemoriesLoading}
      projectMemoryPage={agentExplorer.projectMemoryPage}
      projectMemoryPageSize={agentExplorer.projectMemoryPageSize}
      projectMemoryHasMore={agentExplorer.projectMemoryHasMore}
      onProjectMemoryPageChange={(page, pageSize) =>
        void agentExplorer.handleProjectMemoryPageChange(page, pageSize)
      }
      threads={threadExplorer.threads}
      tenantLabelsById={tenantLabelsById}
      threadPage={threadExplorer.threadPage}
      threadPageSize={threadExplorer.threadPageSize}
      threadHasMore={threadExplorer.threadHasMore}
      threadMaxReachablePage={threadExplorer.threadMaxReachablePage}
      onThreadPageChange={(page, pageSize) =>
        void threadExplorer.handleThreadPageChange(page, pageSize)
      }
      selectedThread={threadExplorer.selectedThread}
      onSelectThread={(thread) =>
        void threadExplorer.loadThreadDetails(thread, { resetPage: true })
      }
      threadRecords={threadExplorer.threadRecords}
      threadRecordPage={threadExplorer.threadRecordPage}
      threadRecordPageSize={threadExplorer.threadRecordPageSize}
      threadRecordTotal={threadExplorer.threadRecordTotal}
      threadRecordMaxReachablePage={threadExplorer.threadRecordMaxReachablePage}
      onThreadRecordPageChange={(page, pageSize) =>
        void threadExplorer.handleThreadRecordPageChange(page, pageSize)
      }
      threadSummaries={threadExplorer.threadSummaries}
      threadSummariesLoaded={threadExplorer.threadSummariesLoaded}
      threadSummaryPage={threadExplorer.threadSummaryPage}
      threadSummaryPageSize={threadExplorer.threadSummaryPageSize}
      threadSummaryHasMore={threadExplorer.threadSummaryHasMore}
      threadSummaryMaxReachablePage={threadExplorer.threadSummaryMaxReachablePage}
      onThreadSummaryPageChange={(page, pageSize) =>
        void threadExplorer.handleThreadSummaryPageChange(page, pageSize)
      }
      subjectMemories={threadExplorer.subjectMemories}
      detailTab={threadExplorer.detailTab}
      onDetailTabChange={(detailTab) => threadExplorer.setDetailTab(detailTab)}
    />
  );
}
