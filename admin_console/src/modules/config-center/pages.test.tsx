import { App as AntdApp } from 'antd';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { fireEvent, render, screen, waitFor } from '@testing-library/react';
import { MemoryRouter, Route, Routes } from 'react-router-dom';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { api } from './api';
import { ConfigEditor } from './pages';
import type { ConfigDefinition } from './types';

vi.mock('./api', () => ({ api: {
  catalog: vi.fn(), effective: vi.fn(), draft: vi.fn(), saveDraft: vi.fn(),
  validateDraft: vi.fn(), publishDraft: vi.fn(),
} }));

const published = { 'test-common': {
  context_window_tokens: 9137, output_reserve_tokens: 1137,
  protocol_overhead_estimator_id: 'responses-json-v1',
} };
const definition: ConfigDefinition = {
  id: 'common', key: 'shared.ai.model_capabilities', display_name: '已发布模型请求预算',
  description: '正式发布的共同预算', category: 'AI / Model Capabilities', scope: 'shared',
  value_type: 'json', default_value: {}, nullable: false, enum_options: [],
  sensitivity: 'public', reload_mode: 'restart_required', criticality: 'normal',
  env_aliases: [], owner_team: 'platform', ui_order: 1, deprecated: false,
};

function mount(path = '/config/definitions?area=platform-shared&search=shared.ai.') {
  return render(
    <AntdApp><QueryClientProvider client={new QueryClient({ defaultOptions: { queries: { retry: false } } })}>
      <MemoryRouter initialEntries={[path]}><Routes>
        <Route path="/config/definitions" element={<ConfigEditor environment="production" />} />
      </Routes></MemoryRouter>
    </QueryClientProvider></AntdApp>,
  );
}

describe('configuration JSON editing and service navigation', () => {
  beforeEach(() => {
    vi.resetAllMocks();
    localStorage.clear();
    vi.mocked(api.catalog).mockResolvedValue([
      definition,
      { ...definition, id: 'other', key: 'user_service.other', display_name: '其他服务参数',
        category: 'User Service / Runtime', service_name: 'user-service', value_type: 'string', default_value: '' },
    ]);
    vi.mocked(api.effective).mockResolvedValue({ environment: 'production', revision: 14,
      values: { [definition.key]: published } });
    vi.mocked(api.draft).mockResolvedValue({ environment: 'production', active_revision: 14 });
  });

  it('only requests policies after the deployment settings have been migrated', async () => {
    vi.mocked(api.catalog).mockResolvedValue([
      { ...definition, key: 'user_service.wechat_mini_program.app_id', display_name: '旧版凭证' },
    ]);
    mount('/config/definitions');
    await screen.findByText('请先完成配置中心升级');
    expect(screen.queryByText('旧版凭证')).toBeNull();
    expect(api.effective).not.toHaveBeenCalled();
    expect(api.draft).not.toHaveBeenCalled();
  });

  it('explains where WeChat credentials live and when a session policy applies', async () => {
    vi.mocked(api.catalog).mockResolvedValue([{
      ...definition, key: 'user_service.wechat_mini_program.client_session_ttl_seconds',
      display_name: '微信小程序会话有效期', category: 'User Service / 微信小程序',
      service_name: 'user-service', value_type: 'integer', default_value: 604800,
    }]);
    mount('/config/definitions');
    await screen.findByText('微信小程序会话有效期');
    expect(screen.getByText(/微信 AppID.*由部署文件提供/)).toBeTruthy();
    expect(screen.getByText('重启服务后生效')).toBeTruthy();
    expect(screen.queryByText('新增开发参数')).toBeNull();
  });

  it('links directly to the published JSON even with a different saved service', async () => {
    localStorage.setItem('chatos.configuration-center.config-area', 'user-service');
    mount();
    const input = await screen.findByRole('textbox', { name: definition.display_name });
    expect(JSON.parse((input as HTMLTextAreaElement).value)).toEqual(published);
    expect(screen.queryByText('其他服务参数')).toBeNull();
    expect((screen.getByRole('button', { name: /保\s*存\s*草\s*稿/ }) as HTMLButtonElement).disabled).toBe(false);
  });

  it('ignores retired memory definitions, stale tabs and draft keys during upgrades', async () => {
    const oldKey = 'memory_engine.worker.enabled';
    vi.mocked(api.catalog).mockResolvedValue([
      definition, { ...definition, service_name: 'memory-engine', key: oldKey },
      { ...definition, service_name: 'configuration-center', key: 'configuration_center.downstream.memory_engine_base_url' },
    ]);
    vi.mocked(api.draft).mockResolvedValue({
      environment: 'production', active_revision: 14, draft: { changes: { [oldKey]: true } },
    } as never);
    vi.mocked(api.saveDraft).mockResolvedValue({} as never);
    mount('/config/definitions?area=memory-engine');
    await screen.findByRole('textbox', { name: definition.display_name });
    expect(screen.getAllByRole('tab')).toHaveLength(1);
    fireEvent.click(screen.getByRole('button', { name: /保\s*存\s*草\s*稿/ }));
    await waitFor(() => expect(api.saveDraft).toHaveBeenCalledWith('production', {}));
  });

  it('drops unused plugin and task settings from old catalogs and drafts, preserving adjacent keys', async () => {
    const retired = [
      'plugin_management.local_connector.check_ttl_seconds',
      'plugin_management.local_connector.max_tool_snapshot_bytes',
      'local_agent.task_execution.review_checkpoint.read_only_iterations',
      'local_agent.task_execution.review_checkpoint.missing_read_failures',
      'local_agent.task_execution.review_checkpoint.repeat_interval_iterations',
      'local_agent.task_execution.prompt_cache.enabled',
      'local_agent.task_execution.prompt_cache.retention_enabled',
    ];
    const retained = {
      'local_agent.task_execution.max_iterations': 680,
      'plugin_management.local_connector.custom': 12,
    };
    vi.mocked(api.catalog).mockResolvedValue([...retired, ...Object.keys(retained)].map((key) => ({
      ...definition, id: key, key, display_name: key, value_type: 'integer', default_value: 1,
      service_name: key.startsWith('plugin_management.') ? 'plugin-management-service' : null,
    })));
    vi.mocked(api.draft).mockResolvedValue({
      environment: 'production', active_revision: 15, draft: {
        id: 'old', environment: 'production', base_revision: 15, validation_status: 'pending',
        validation_errors: [], updated_by: 'test', created_at: 'now', updated_at: 'now',
        changes: { ...Object.fromEntries(retired.map((key) => [key, 1])), ...retained },
      },
    });
    vi.mocked(api.saveDraft).mockResolvedValue({} as never);
    mount('/config/definitions?area=platform-shared');
    await screen.findByText('草稿变更 2 项');
    expect(screen.getByText(/当前共 2 项/)).toBeTruthy();
    expect(screen.getByRole('tab', { name: /平台与共享\s*1/ })).toBeTruthy();
    fireEvent.click(screen.getByRole('tab', { name: /插件管理\s*1/ }));
    fireEvent.click(screen.getByRole('button', { name: /保\s*存\s*草\s*稿/ }));
    await waitFor(() => expect(api.saveDraft).toHaveBeenCalledWith('production', retained));
  });

  it('blocks saving and publishing invalid JSON, then saves corrected JSON as an object', async () => {
    vi.mocked(api.saveDraft).mockResolvedValue({} as never);
    mount();
    const input = await screen.findByRole('textbox', { name: definition.display_name });
    const save = screen.getByRole('button', { name: /保\s*存\s*草\s*稿/ }) as HTMLButtonElement;
    const publish = screen.getByRole('button', { name: /发\s*布/ }) as HTMLButtonElement;
    const changed = { ...published, 'test-common': { ...published['test-common'], context_window_tokens: 17137 } };
    fireEvent.change(input, { target: { value: JSON.stringify(changed) } });
    expect(publish.disabled).toBe(false);
    fireEvent.change(input, { target: { value: '{"test-common":' } });
    expect(save.disabled).toBe(true);
    expect(publish.disabled).toBe(true);
    expect(input.getAttribute('aria-invalid')).toBe('true');
    fireEvent.click(save);
    expect(api.saveDraft).not.toHaveBeenCalled();
    fireEvent.change(input, { target: { value: JSON.stringify(changed) } });
    expect(save.disabled).toBe(false);
    fireEvent.click(save);
    await waitFor(() => expect(api.saveDraft).toHaveBeenCalledWith('production', { [definition.key]: changed }));
  });

  it('retains an unfinished JSON edit and its validation when switching categories', async () => {
    mount();
    const input = await screen.findByRole('textbox', { name: definition.display_name });
    fireEvent.change(input, { target: { value: '{"unfinished":' } });
    fireEvent.click(screen.getByRole('tab', { name: /用户服务/ }));
    await screen.findByText('其他服务参数');
    fireEvent.click(screen.getByRole('tab', { name: /平台与共享/ }));
    const restored = await screen.findByRole('textbox', { name: definition.display_name });
    expect((restored as HTMLTextAreaElement).value).toBe('{"unfinished":');
    expect((screen.getByRole('button', { name: /保\s*存\s*草\s*稿/ }) as HTMLButtonElement).disabled).toBe(true);
  });
});
