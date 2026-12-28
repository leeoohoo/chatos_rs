import type { ConversationAttachmentPort } from "../../conversation-attachments/ports/ConversationAttachmentPort";
import type {
  AgentProfileSummary,
  AgentTeamDetail,
  AgentTeamSummary,
} from "../domain/agentManagement";
import type { AgentManagementPort } from "../ports/AgentManagementPort";
import { AgentTeamConversationView } from "./AgentTeamConversationView";

export function AgentTeamCatalog({
  attachmentPort,
  detail,
  error,
  isDetailLoading,
  isInviting,
  isMutatingMember,
  isLoading,
  profiles,
  ownerUserId,
  port,
  projects,
  selectedTeamId,
  teams,
  onCreate,
  onInvite,
  onManageMember,
  onRetry,
  onSelect,
}: {
  attachmentPort?: ConversationAttachmentPort;
  detail: AgentTeamDetail | null;
  error: string | null;
  isDetailLoading: boolean;
  isInviting: boolean;
  isMutatingMember: boolean;
  isLoading: boolean;
  profiles: AgentProfileSummary[];
  ownerUserId: string;
  port: AgentManagementPort;
  projects: Array<{ id: string; title: string }>;
  selectedTeamId: string | null;
  teams: AgentTeamSummary[];
  onCreate(): void;
  onInvite(): void;
  onManageMember(agentId: string): void;
  onRetry(): void;
  onSelect(teamId: string): void;
}) {
  return (
    <div className={selectedTeamId ? "agent-team-catalog agent-team-catalog--selected" : "agent-team-catalog"}>
      {error && (
        <div className="agent-management__error" role="alert">
          <span>{error}</span>
          <button onClick={onRetry} type="button">重试</button>
        </div>
      )}
      {isLoading && teams.length === 0 ? (
        <div className="agent-management__state">正在读取群聊…</div>
      ) : teams.length === 0 ? (
        <div className="agent-management__state">
          <h2>还没有群聊</h2>
          <button className="primary-button" onClick={onCreate} type="button">创建群聊</button>
        </div>
      ) : !selectedTeamId ? (
        <div className="agent-team-grid" aria-label="群聊">
          {teams.map((team) => (
            <button className="agent-team-card" key={team.id} onClick={() => onSelect(team.id)} type="button">
              {team.name} · {team.memberCount} 位成员
            </button>
          ))}
        </div>
      ) : !detail || detail.team.id !== selectedTeamId ? (
        <div className="agent-management__state">{isDetailLoading ? "正在读取群聊…" : "群聊不可用"}</div>
      ) : (
        <section aria-label="群聊消息" className="agent-team-members agent-team-members--conversation">
          <header><h3>{detail.team.name}</h3></header>
          <div className="agent-team-workspace__body">
            <div className="agent-team-workspace__content">
              <AgentTeamConversationView key={JSON.stringify([ownerUserId, detail.team.id])}
                attachmentPort={attachmentPort} detail={detail} ownerUserId={ownerUserId}
                port={port} profiles={profiles} projects={projects} />
            </div>
            <section aria-label="群成员" className="agent-team-member-rail">
              <header><h4>群成员</h4><strong>{detail.members.length}</strong></header>
              <div className="agent-team-member-rail__list">
                {detail.members.map((member) => {
                  const label = profiles.find((profile) => profile.id === member.agentId)?.name ?? member.role;
                  return (
                    <article key={member.agentId}>
                      <div className="agent-team-member-rail__summary">
                        <span aria-hidden="true">{label.slice(0, 1).toUpperCase()}</span>
                        <div><strong>{label}</strong></div>
                      </div>
                      <button disabled={isMutatingMember} onClick={() => onManageMember(member.agentId)} type="button" aria-label={"移出 " + label}>移出</button>
                    </article>
                  );
                })}
                {detail.members.length === 0 && <p>邀请成员开始聊天</p>}
              </div>
              <button disabled={isInviting || detail.members.length >= profiles.length} onClick={onInvite} type="button">邀请 Agent</button>
            </section>
          </div>
        </section>
      )}
    </div>
  );
}
