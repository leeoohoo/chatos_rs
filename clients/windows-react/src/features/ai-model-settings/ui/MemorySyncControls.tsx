import { useEffect, useState } from "react";
import type { AiModelSettingsPort, MemorySyncAction, MemorySyncState } from "../ports/AiModelSettingsPort";

export function MemorySyncControls({ owner, port, english }: {
  owner: string; port: AiModelSettingsPort; english: boolean;
}) {
  const [sync, setSync] = useState<MemorySyncState>();
  const [code, setCode] = useState("");
  const [confirm, setConfirm] = useState<MemorySyncAction>();
  const [busy, setBusy] = useState(false);
  const [failed, setFailed] = useState(false);

  useEffect(() => {
    let closed = false;
    void port.syncMemory?.(owner, { kind: "inspect" })
      .then(value => { if (!closed) setSync(value); })
      .catch(() => { if (!closed) setFailed(true); });
    return () => { closed = true; };
  }, [port, owner]);

  async function send(action: MemorySyncAction) {
    if (!port.syncMemory || busy) return;
    setFailed(false);
    setConfirm(undefined);
    setBusy(true);
    try {
      const next = await port.syncMemory(owner, action);
      setSync(next);
      setCode("");
    } catch {
      setFailed(true);
      if (action.kind === "enroll") {
        const check = await port.syncMemory(owner, { kind: "inspect" }).catch(() => undefined);
        if (check?.enabled) { setSync(check); setCode(""); }
      }
    } finally { setBusy(false); }
  }

  return <fieldset className="memory-sync-controls" disabled={busy}>
    {failed && <span role="alert">{english ? "Check your recovery code, device access and connection. Local data is safe." : "请检查恢复码、设备授权和服务连接。本机数据已保留。"}</span>}
    {confirm ? <div className="ai-model-actions">
      <span>{english ? "Disconnect device? Rejoining requires the recovery code." : "确认断开设备？本机记录会保留，重新加入需要恢复码。"}</span>
      <button type="button" onClick={() => setConfirm(undefined)}>{english ? "Cancel" : "取消"}</button>
      <button type="button" onClick={() => void send(confirm)}>{english ? "Confirm" : "确认"}</button>
    </div> : sync?.enabled ? <>
      <div className="ai-model-actions">
        <button type="button" onClick={() => void send({ kind: "exchange" })}>{english ? "Sync now" : "立即同步"}</button>
        {sync.status && <span>{sync.status.more ? (english ? "Syncing" : "同步中") : english ? "Up to date" : "已同步"}</span>}
        <button type="button" onClick={() => setConfirm({ kind: "disconnect" })}>{english ? "Disconnect" : "断开本机"}</button>
      </div>
      {sync.status?.devices.map(target => <div className="ai-model-actions" key={target}>
        <code>{target.slice(0, 12)}</code>
        {target === sync.status?.device ? (english ? "This device" : "本机") :
          <button type="button" onClick={() => setConfirm({ kind: "revoke", target })}>{english ? "Revoke" : "撤销"}</button>}
      </div>)}
    </> : sync ? <>
      <span>{english ? "Generate and save the recovery code before enabling. Use it to join another device. The server cannot recover it." : "首次启用请生成并妥善保存恢复码。其他设备用它加入，服务端无法找回。"}</span>
      {sync.code ? <code>{sync.code}</code> :
        <input aria-label={english ? "Recovery code" : "恢复码"} type="password" autoComplete="off" placeholder={english ? "Existing recovery code" : "已有恢复码"} value={code} onChange={event => setCode(event.target.value)} />}
      <div className="ai-model-actions">
        <button type="button" onClick={() => void send({ kind: sync.code ? "inspect" : "generate" })}>
          {sync.code ? (english ? "Cancel" : "取消") : english ? "Generate code" : "生成恢复码"}
        </button>
        <button type="button" disabled={!sync.code && !code.trim()} onClick={() => void send({ kind: "enroll", code: sync.code || code.trim() })}>
          {sync.code ? (english ? "Saved, enable sync" : "已保存，启用同步") : english ? "Join sync" : "加入同步"}
        </button>
      </div>
    </> : failed && <button type="button" onClick={() => void send({ kind: "inspect" })}>{english ? "Retry" : "重试"}</button>}
  </fieldset>;
}
