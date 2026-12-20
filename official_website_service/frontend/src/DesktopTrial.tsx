import { useEffect, useState } from 'react';
import { ArrowRight, Download, MonitorDown } from 'lucide-react';
import { macDownloads } from './downloads';

export function DesktopTrial({ registering }: { registering: boolean }) {
  const [files, setFiles] = useState<ReturnType<typeof macDownloads>>([]);
  const [status, setStatus] = useState<'loading' | 'ready' | 'error'>('loading');
  const [attempt, setAttempt] = useState(0);
  useEffect(() => {
    const controller = new AbortController();
    setStatus('loading');
    fetch('/api/site/downloads', { signal: controller.signal, cache: 'no-store' })
      .then(response => {
        if (!response.ok) throw Error('catalog');
        return response.json();
      }).then(payload => {
        if (controller.signal.aborted) return;
        setFiles(macDownloads(payload));
        setStatus('ready');
      }).catch(() => { if (!controller.signal.aborted) setStatus('error'); });
    return () => controller.abort();
  }, [attempt]);

  return <div className="download-panel">
    <div className="download-title">
      <span className="platform-icon"><MonitorDown size={26} /></span>
      <div><small>CHATTERFOX FOR MAC</small><strong>macOS 客户端</strong>
        <em>{files.length ? '当前版本 ' + files[0].version : '邀请测试'}</em>
      </div>
    </div>
    <div className="mac-releases" aria-live="polite">
      {status === 'loading' && <span>正在查询可用版本…</span>}
      {status === 'error' && <>
        <span>暂时无法获取安装包列表。</span>
        <button type="button" className="j-button ghost" onClick={() => setAttempt(n => n + 1)}>重新加载</button>
      </>}
      {files.map(file => <a key={file.url} className="j-button primary wide" href={file.url}>
        <Download size={17} /> 下载 · {file.label}
      </a>)}
      {status === 'ready' && (files.length
        ? <span>打开苹果菜单  → 关于本机，查看芯片类型。请使用对应的安装包。</span>
        : <span>Mac 安装包尚未公开下载。已获邀请的用户请向邀请人索取测试包。</span>)}
      {registering && <a className="trial-register" href="#register">使用邀请码注册 <ArrowRight size={15} /></a>}
    </div>
    <ol className="install-list">
      <li><span>1</span>登录桌面端，选择并授权一个项目文件夹</li>
      <li><span>2</span>选择模型，创建项目团队或直接提问</li>
      <li><span>3</span>打开交付中心，查看成果和待确认项</li>
    </ol>
    <p className="coming-soon">Windows 客户端正在重建，暂未开放下载。</p>
  </div>;
}
