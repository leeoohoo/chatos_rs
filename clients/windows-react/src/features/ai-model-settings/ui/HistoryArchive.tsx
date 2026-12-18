import { useState } from "react";
import type { AiModelSettingsPort, DeviceHistory } from "../ports/AiModelSettingsPort";

export function HistoryArchive({ owner, port, english }: {
  owner: string; port: AiModelSettingsPort; english: boolean;
}) {
  const [query, setQuery] = useState("");
  const [applied, setApplied] = useState("");
  const [page, setPage] = useState<DeviceHistory>();
  const [offsets, setOffsets] = useState([0]);
  const [busy, setBusy] = useState(false);
  const [confirm, setConfirm] = useState(false);
  const [failed, setFailed] = useState(false);

  async function load(migrate: boolean, term: string, pages = [0]) {
    if (!port.deviceHistory || busy) return;
    setBusy(true);
    setConfirm(false);
    setFailed(false);
    try {
      const result = await port.deviceHistory(owner, migrate, term, pages[pages.length - 1]);
      setQuery(term);
      setApplied(term);
      setOffsets(pages);
      setPage(result);
    } catch { setFailed(true); }
    finally { setBusy(false); }
  }

  return <fieldset className="memory-sync-controls" disabled={busy}>
    {failed && <span role="alert">{english ? "Unable to read history. Check the legacy service and retry." : "读取失败，请检查旧服务后重试。原归档已保留。"}</span>}
    {confirm ? <div className="ai-model-actions">
      <span>{english ? "Replace the local archive after verification? The original server history will stay intact." : "校验通过后替换本机归档，旧服务上的历史会保留。确认导入？"}</span>
      <button type="button" onClick={() => setConfirm(false)}>{english ? "Cancel" : "取消"}</button>
      <button type="button" onClick={() => void load(true, "")}>{english ? "Import" : "确认导入"}</button>
    </div> : <div className="ai-model-actions">
      <button type="button" onClick={() => setConfirm(true)}>{english ? "Import legacy history" : "导入旧历史"}</button>
      <input aria-label={english ? "Search archive" : "搜索归档"} value={query} maxLength={240}
        onChange={event => setQuery(event.target.value)} />
      <button type="button" onClick={() => void load(false, query)}>{english ? "Search archive" : "搜索归档"}</button>
    </div>}
    {busy && <span role="status">{english ? "Loading…" : "正在读取…"}</span>}
    {page && <>
      <div className="ai-model-actions">
        <span>{english ? "Archived messages" : "归档消息"} {page.total}</span>
        {offsets.length > 1 && <button type="button" onClick={() => void load(false, applied, offsets.slice(0, -1))}>{english ? "Previous" : "上一页"}</button>}
        {page.more && <button type="button" onClick={() => void load(false, applied, [...offsets, offsets[offsets.length - 1] + page.entries.length])}>{english ? "Next" : "下一页"}</button>}
        <button type="button" onClick={() => { setPage(undefined); setQuery(""); }}>{english ? "Close" : "收起"}</button>
      </div>
      {!page.entries.length && <span>{english ? "No results" : "暂无匹配记录"}</span>}
      {page.entries.map(entry => <details key={entry.id}>
        <summary>{entry.created_at} · {entry.role} · {entry.text.slice(0, 52)}</summary>
        <code>{entry.conversation}</code>
        <div style={{ whiteSpace: "pre-wrap", overflowWrap: "anywhere", userSelect: "text" }}>{entry.text}</div>
      </details>)}
    </>}
  </fieldset>;
}
