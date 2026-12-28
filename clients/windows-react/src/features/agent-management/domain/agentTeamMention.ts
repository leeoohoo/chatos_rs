export interface AgentTeamMentionCandidate {
  id: string;
  name: string;
  subtitle?: string | null;
}

export interface AgentTeamMentionQuery {
  start: number;
  value: string;
}

export function trailingAgentTeamMentionQuery(text: string): AgentTeamMentionQuery | null {
  const start = text.lastIndexOf("@");
  if (start < 0) return null;
  if (start > 0 && !/[\s\p{P}\p{S}\p{Script=Han}]$/u.test(text.slice(0, start))) return null;
  const value = text.slice(start + 1);
  if (value.length > 80 || /\s/u.test(value)) return null;
  return { start, value };
}

export function visibleAgentTeamMentionCandidates(
  text: string,
  candidates: AgentTeamMentionCandidate[],
) {
  const query = trailingAgentTeamMentionQuery(text);
  if (!query) return [];
  const value = normalize(query.value);
  return candidates
    .filter((candidate) => !value || normalize(candidate.name).includes(value))
    .sort((left, right) => {
      const leftPrefix = normalize(left.name).startsWith(value);
      const rightPrefix = normalize(right.name).startsWith(value);
      if (leftPrefix !== rightPrefix) return leftPrefix ? -1 : 1;
      return left.name.localeCompare(right.name, "zh-CN");
    })
    .slice(0, 6);
}

export function removeTrailingAgentTeamMentionQuery(text: string) {
  const query = trailingAgentTeamMentionQuery(text);
  return query ? text.slice(0, query.start) : text;
}

export function resolveAgentTeamMentionIds(
  text: string,
  selectedIds: string[],
  candidates: AgentTeamMentionCandidate[],
): { ids: string[]; error: string | null } {
  const validIds = new Set(candidates.map((candidate) => candidate.id));
  if (selectedIds.some((id) => !validIds.has(id))) {
    return { ids: [], error: "已选成员已离群或资料不可用，请移除后重选。" };
  }
  const resolved = new Set(selectedIds);
  if (!text.includes("@")) return { ids: [...resolved].sort(), error: null };
  const names = new Map<string, AgentTeamMentionCandidate[]>();
  for (const candidate of candidates) {
    const key = normalize(candidate.name.trim());
    if (!key) continue;
    names.set(key, [...(names.get(key) ?? []), candidate]);
  }
  // Consume a name once per @. A punctuation mark may also be part of a longer name.
  const ordered = candidates.map(({ name }) => name.trim()).filter(Boolean)
    .sort((a, b) => b.length - a.length);
  const starts = /(?<![^\s\p{P}\p{S}\p{Script=Han}])@/gu;
  while (starts.exec(text)) {
    const start = starts.lastIndex;
    const name = ordered.find((candidate) =>
      text.slice(start, start + candidate.length).toLowerCase() === candidate.toLowerCase());
    const end = start + (name?.length ?? 0);
    // Do not resolve a partial handle after a member has been renamed or removed.
    const suffix = text.slice(end, end + 3);
    if (!name || (suffix && !isMentionBoundary(suffix)) || /^[-_.][\p{L}\p{N}]/u.test(suffix)) {
      return { ids: [], error: "无法确定 @ 的成员，请从候选列表选择或在名字后加空格。" };
    }
    const group = names.get(normalize(name))!;
    if (group.length === 1) resolved.add(group[0]!.id);
    else if (!group.some((candidate) => resolved.has(candidate.id))) {
      return { ids: [], error: `群聊中有多个 Agent 名为“${name}”，请从 @ 候选列表选择具体成员。` };
    }
    starts.lastIndex = end;
  }
  return { ids: [...resolved].sort(), error: null };
}

function isMentionBoundary(value: string) {
  return /^[\s\p{P}\p{S}]/u.test(value);
}

function normalize(value: string) {
  return value.normalize("NFD").replace(/\p{M}/gu, "").toLocaleLowerCase();
}
