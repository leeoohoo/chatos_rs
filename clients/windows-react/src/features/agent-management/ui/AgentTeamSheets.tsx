import { useEffect, useMemo, useState } from "react";
import type { AgentTeamMemberMutation } from "../application/agentTeamStore";
import {
  type AgentProfileSummary,
  type AgentTeamDetail,
  type CreateAgentTeamInput,
} from "../domain/agentManagement";

export function AgentTeamMemberSheet({
  error,
  isMutating,
  member,
  profile,
  onCancel,
  onMutate,
}: {
  error: string | null;
  isMutating: boolean;
  member: AgentTeamDetail["members"][number];
  profile: AgentProfileSummary | null;
  onCancel(): void;
  onMutate(mutation: AgentTeamMemberMutation): Promise<void>;
}) {
  return (
    <div className="agent-editor-backdrop" role="presentation">
      <section aria-label="移出群聊" aria-modal="true" className="agent-editor agent-team-member-editor" role="dialog">
        <header><h2>将 {profile?.name ?? member.agentId} 移出群聊？</h2></header>
        <div className="agent-editor__body">
          {error && <div className="agent-editor__error" role="alert">{error}</div>}
          <p>该成员将不再接收本群消息。已有聊天记录会保留。</p>
        </div>
        <footer>
          <button disabled={isMutating} onClick={onCancel} type="button">取消</button>
          <button className="danger-button" disabled={isMutating}
            onClick={() => void onMutate({ kind: "remove" })} type="button">确认移出</button>
        </footer>
      </section>
    </div>
  );
}

export function InviteAgentToTeamSheet({
  detail,
  error,
  isInviting,
  profiles,
  onCancel,
  onInvite,
}: {
  detail: AgentTeamDetail;
  error: string | null;
  isInviting: boolean;
  profiles: AgentProfileSummary[];
  onCancel(): void;
  onInvite(agentId: string): Promise<void>;
}) {
  const availableProfiles = useMemo(() => {
    const memberIds = new Set(detail.members.map((member) => member.agentId));
    return profiles.filter((profile) => !memberIds.has(profile.id));
  }, [detail.members, profiles]);
  const [agentId, setAgentId] = useState(availableProfiles[0]?.id ?? "");

  useEffect(() => {
    if (!availableProfiles.some((profile) => profile.id === agentId)) {
      setAgentId(availableProfiles[0]?.id ?? "");
    }
  }, [agentId, availableProfiles]);

  return (
    <div className="agent-editor-backdrop" role="presentation">
      <section aria-label="邀请 Agent" aria-modal="true" className="agent-editor agent-team-invite" role="dialog">
        <header>
          <h2>邀请 Agent</h2>
          <button aria-label="关闭邀请 Agent" disabled={isInviting} onClick={onCancel} type="button">×</button>
        </header>
        <div className="agent-editor__body">
          <p className="agent-team-creator__intro">选择一个已有 Agent 加入“{detail.team.name}”。</p>
          {error && <div className="agent-editor__error" role="alert">{error}</div>}
          {availableProfiles.length === 0 ? (
            <div className="agent-team-creator__empty">所有已有 Agent 都已加入当前群聊，或尚未创建 Agent。</div>
          ) : (
            <div aria-label="可邀请 Agent" className="agent-team-invite__list" role="listbox">
              {availableProfiles.map((profile) => (
                <button
                  aria-selected={profile.id === agentId}
                  key={profile.id}
                  onClick={() => setAgentId(profile.id)}
                  role="option"
                  type="button"
                >
                  <span aria-hidden="true">{profile.name.slice(0, 1).toUpperCase()}</span>
                  <div><strong>{profile.name}</strong>{profile.description && <small>{profile.description}</small>}</div>
                  {profile.id === agentId && <em aria-hidden="true">✓</em>}
                </button>
              ))}
            </div>
          )}
        </div>
        <footer>
          <button disabled={isInviting} onClick={onCancel} type="button">取消</button>
          <button
            className="primary-button"
            disabled={isInviting || !agentId}
            onClick={() => void onInvite(agentId)}
            type="button"
          >{isInviting ? "正在邀请…" : "邀请"}</button>
        </footer>
      </section>
    </div>
  );
}

export function CreateAgentTeamSheet({ error, isCreating, onCancel, onCreate }: {
  error: string | null;
  isCreating: boolean;
  onCancel(): void;
  onCreate(input: CreateAgentTeamInput): Promise<void>;
}) {
  const [name, setName] = useState("");
  return (
    <div className="agent-editor-backdrop" role="presentation">
      <section aria-label="创建群聊" aria-modal="true" className="agent-editor agent-team-creator" role="dialog">
        <header><h2>创建群聊</h2></header>
        <div className="agent-editor__body">
          {error && <div className="agent-editor__error" role="alert">{error}</div>}
          <label>群聊名称<input autoFocus maxLength={160} value={name} onChange={(event) => setName(event.target.value)} /></label>
          <small>建群后可以邀请成员，发送消息时可以选择多个项目。</small>
        </div>
        <footer>
          <button disabled={isCreating} type="button" onClick={onCancel}>取消</button>
          <button className="primary-button" disabled={isCreating || !name.trim()} type="button"
            onClick={() => void onCreate({ name: name.trim() })}>创建</button>
        </footer>
      </section>
    </div>
  );
}
