import { useEffect, useRef, useState } from "react";
import type { WorkspaceIndexSnapshot } from "../../workspace-index/domain/workspaceIndex";
import { useGeneralSettingsStore } from "../../general-settings/application/generalSettingsStore";
import { resetRequirements, useRequirementNavigation } from "../application/requirementNavigation";
import { describeItem, type RequirementCursor, type RequirementItem, type RequirementScope } from "../domain/requirementInbox";
import type { RequirementInboxPort } from "../ports/RequirementSurveyPort";
import { RequirementRecord } from "./RequirementRecord";
import "./requirementInbox.css";

interface Props {
  owner: string;
  ready: boolean;
  conversation?: string | null;
  workspace: WorkspaceIndexSnapshot;
  port: RequirementInboxPort;
  legacy(): void;
  openConversation(project: string, conversation: string, reference?: string): boolean;
  openTeam(room: string, todo: string): void;
}

export function RequirementInbox(props: Props) {
  const { owner, ready, port } = props;
  const target = useRequirementNavigation(s => s.owner === owner ? s.target : null);
  const [epoch, setEpoch] = useState(0);
  const [manual, setManual] = useState(0);
  useEffect(() => {
    resetRequirements(owner);
    let live = true;
    const listener = port.onPet(owner, id => {
      if (live) useRequirementNavigation.setState({ target: { survey_id: id } });
    }).catch(() => undefined);
    return () => {
      live = false;
      void listener.then(dispose => dispose?.());
      resetRequirements();
    };
  }, [port, owner]);

  useEffect(() => {
    if (!ready) return;
    let stopped = false;
    let cursor: number | null = null;
    let timer: number;
    let last = 0;
    async function monitor() {
      let fast = false;
      try {
        const [next, changed, more] = await port.changes(owner, cursor);
        if (stopped) return;
        cursor = next;
        fast = more;
        if (changed || Date.now() - last >= 300_000) {
          const page = await port.inbox(owner, { pending_only: true }, null, 1);
          if (stopped) return;
          useRequirementNavigation.setState({ count: page.pending_count });
          last = Date.now();
          setEpoch(current => current + 1);
        }
      } catch {
        cursor = null;
      } finally {
        if (!stopped) timer = window.setTimeout(monitor, fast ? 100 : cursor === null ? 15000 : 3500);
      }
    }
    void monitor();
    return () => { stopped = true; window.clearTimeout(timer); };
  }, [port, owner, ready, manual]);

  const conversation = props.conversation;
  useEffect(() => {
    if (!ready || !conversation) return;
    let live = true;
    void port.inbox(owner, { source_conversation_id: conversation }, null, 1).then(page => {
      if (live) useRequirementNavigation.setState({ visibleConversation: page.items.length ? conversation : null });
    }).catch(() => undefined);
    return () => { live = false; };
  }, [ready, port, owner, conversation, epoch]);

  return target && ready ? <Panel key={JSON.stringify(target)} {...props} target={target} epoch={epoch}
    refresh={() => { setEpoch(current => current + 1); setManual(current => current + 1); }} /> : null;
}

function Panel(props: Props & { target: RequirementScope; epoch: number; refresh(): void }) {
  const { owner, target, port, epoch, workspace, refresh } = props;
  const english = useGeneralSettingsStore(s => s.settings.interfaceLanguage === "en-US");
  const tr = (zh: string, en: string) => english ? en : zh;
  const [all, setAll] = useState(false);
  const [selected, setSelected] = useState(target.survey_id);
  const [items, setItems] = useState<RequirementItem[]>([]);
  const [next, setNext] = useState<RequirementCursor | null>(null);
  const [failed, setFailed] = useState(false);
  const [loading, setLoading] = useState(true);
  const dialog = useRef<HTMLDialogElement>(null);
  const generation = useRef(0);
  const autoOpened = useRef(false);
  const close = () => useRequirementNavigation.setState({ target: null });

  useEffect(() => {
    const node = dialog.current!;
    node.showModal?.();
    if (!node.open) node.open = true;
    return () => { node.close?.(); };
  }, []);

  async function load(after: RequirementCursor | null = null) {
    const token = ++generation.current;
    setLoading(true);
    try {
      const scope = all ? { include_removed: true } : target;
      const page = { ...await port.inbox(owner, scope, after) };
      while (!after && page.next_cursor && page.items.length < items.length && token === generation.current) {
        const following = await port.inbox(owner, scope, page.next_cursor);
        page.items = [...page.items, ...following.items];
        page.next_cursor = following.next_cursor;
      }
      if (token !== generation.current) return;
      setNext(page.next_cursor);
      setItems(current => {
        const combined = after ? [...current, ...page.items] : page.items;
        return Array.from(new Map(combined.map(row => [row.survey_id, row])).values());
      });
      if (target.source_task_id && !autoOpened.current && page.items.length === 1 && !after) {
        autoOpened.current = true;
        setSelected(page.items[0].survey_id);
      }
      setFailed(false);
    } catch {
      if (token === generation.current) setFailed(true);
    } finally {
      if (token === generation.current) setLoading(false);
    }
  }

  useEffect(() => {
    if (!selected) void load();
    return () => { generation.current++; };
  }, [owner, target, all, epoch, selected]);

  const retry = <div role="alert">
    <p>{tr("暂时无法读取，请检查任务服务版本或重试。", "Could not load. Check the host version or retry.")}</p>
    <button onClick={refresh}>{tr("重试", "Retry")}</button>
    <button onClick={() => { close(); props.legacy(); }}>{tr("打开旧版列表", "Open legacy list")}</button>
  </div>;
  return <dialog ref={dialog} className="requirement-inbox" aria-label={tr("需求与方案", "Requirements & plans")}
    onCancel={close}>
    <header>
      {selected && !target.survey_id && <button onClick={() => setSelected(undefined)}>‹ {tr("返回", "Back")}</button>}
      <strong>{tr("需求与方案", "Requirements & plans")}</strong>
      <button aria-label={tr("刷新", "Refresh")} onClick={refresh}>↻</button>
      <button aria-label={tr("关闭", "Close")} onClick={close}>✕</button>
    </header>
    <div className="requirement-inbox__body" hidden={!!selected}>
      {target.pending_only && <nav>
        <button aria-pressed={!all} onClick={() => { if (all) { setItems([]); setNext(null); setAll(false); } }}>{tr("待我处理", "Needs me")}</button>
        <button aria-pressed={all} onClick={() => { if (!all) { setItems([]); setNext(null); setAll(true); } }}>{tr("全部记录", "All records")}</button>
      </nav>}
      {failed && retry}
      {!failed && !loading && !items.length && <p>{tr("暂无记录", "No items here")}</p>}
      {items.map(item => {
        const origin = workspace.projects.find(p => p.id === item.project_resource_id)
          ?? workspace.contacts.find(c => c.conversationId === item.source_conversation_id);
        return <button className="requirement-inbox__row" key={item.survey_id} onClick={() => setSelected(item.survey_id)}>
          <strong>{item.title}</strong>
          <span data-pending={item.pending}>{describeItem(item, english)}</span>
          <small>{origin?.title ?? tr("历史来源", "Archived source")} · {new Date(item.updated_at_unix_ms).toLocaleDateString()}</small>
        </button>;
      })}
      {loading ? <span className="mini-spinner" /> : next && <button onClick={() => void load(next)}>{tr("加载更多", "Load more")}</button>}
    </div>
    {selected && <RequirementRecord {...props} key={selected} id={selected} retry={retry} english={english} close={close} />}
  </dialog>;
}
