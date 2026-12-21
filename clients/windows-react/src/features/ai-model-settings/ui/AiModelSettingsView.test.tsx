import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { aiModelSettingsPort, aiModelSettingsSnapshot } from "../../../test/aiModelSettingsFixture";
import { useAiModelSettingsStore } from "../application/aiModelSettingsStore";
import { AiModelSettingsView } from "./AiModelSettingsView";

describe("AiModelSettingsView", () => {
  afterEach(cleanup);
  beforeEach(() => useAiModelSettingsStore.getState().reset());

  it("creates a local connection using only the URL and key", async () => {
    const snapshot = aiModelSettingsSnapshot();
    const port = aiModelSettingsPort({
      load: vi.fn(async () => snapshot),
      createProvider: vi.fn(async () => snapshot),
      reloadDeviceHost: vi.fn(async () => {}),
    });
    render(<AiModelSettingsView ownerUserId="owner-1" port={port} />);
    fireEvent.click(await screen.findByRole("button", { name: "管理供应商" }));
    fireEvent.click(screen.getByRole("button", { name: /添加供应商/ }));
    fireEvent.change(screen.getByLabelText("Base URL"), { target: { value: "https://provider.test/v1" } });
    fireEvent.change(screen.getByLabelText("API Key"), { target: { value: "synthetic-key" } });
    expect(screen.queryByLabelText(/上下文窗口|输出预留|Model ID/)).not.toBeInTheDocument();
    expect(screen.queryByText(/协议与压缩|Prompt 模板|能力与状态|^高级设置$/)).not.toBeInTheDocument();
    expect(screen.getByLabelText("名称（选填）")).toBeInTheDocument();
    fireEvent.click(screen.getByRole("button", { name: "添加供应商" }));
    await waitFor(() => expect(port.reloadDeviceHost).toHaveBeenCalledWith("owner-1"));
    expect(port.createProvider).toHaveBeenCalledWith("owner-1", expect.objectContaining({
      name: "provider.test", apiKey: "synthetic-key",
    }));
  });

  it("edits only connection fields and leaves protocol and capabilities to the device", async () => {
    const snapshot = aiModelSettingsSnapshot();
    const provider = snapshot.providers[0]!;
    const port = aiModelSettingsPort({
      load: async () => snapshot,
      updateProvider: vi.fn(async () => snapshot),
      reloadDeviceHost: vi.fn(async () => {}),
    });
    render(<AiModelSettingsView ownerUserId="owner-1" port={port} />);
    fireEvent.click(await screen.findByRole("button", { name: "管理供应商" }));
    fireEvent.click(screen.getByRole("button", { name: "修改" }));
    expect(screen.queryByText(/协议与压缩|Prompt 模板|支持图片输入|支持推理模型|启用这个供应商|^高级设置$/)).toBeNull();
    fireEvent.change(screen.getByLabelText("名称（选填）"), { target: { value: "Renamed" } });
    fireEvent.click(screen.getByRole("button", { name: "保存修改" }));
    await waitFor(() => expect(port.updateProvider).toHaveBeenCalledWith("owner-1", {
      providerId: provider.id, baseUrl: provider.baseUrl, name: "Renamed", apiKey: "", clearApiKey: false,
    }));
  });

  it("only searches the local archive and has no legacy mode or import", async () => {
    const port = aiModelSettingsPort({
      load: async () => (aiModelSettingsSnapshot()),
      deviceHistory: vi.fn(async () => ({ total: 0, entries: [], more: false })),
    });
    render(<AiModelSettingsView ownerUserId="owner-1" port={port} />);
    fireEvent.click(await screen.findByRole("button", { name: "搜索归档" }));
    await screen.findByText("暂无匹配记录");
    expect(port.deviceHistory).toHaveBeenCalledWith("owner-1", "", 0);
    expect(screen.queryByText("导入旧历史")).toBeNull();
    expect(screen.queryByText(/下次启动使用本机记忆/)).toBeNull();
  });

  it("requires explicit consent after generating a recovery code", async () => {
    const port = aiModelSettingsPort({
      load: async () => (aiModelSettingsSnapshot()),
      syncMemory: vi.fn(async (_owner: string, action: { kind: string }) => ({
        enabled: action.kind === "enroll", code: action.kind === "generate" ? "test-code" : undefined,
      })),
    });
    render(<AiModelSettingsView ownerUserId="owner-1" port={port} />);
    fireEvent.click(await screen.findByText("生成恢复码"));
    expect(await screen.findByText("test-code")).toBeInTheDocument();
    expect(port.syncMemory).toHaveBeenCalledTimes(2);
    expect(port.syncMemory).toHaveBeenNthCalledWith(1, "owner-1", { kind: "inspect" });
    fireEvent.click(screen.getByText("已保存，启用同步"));
    expect(await screen.findByText("立即同步")).toBeInTheDocument();
    expect(screen.queryByText("test-code")).toBeNull();
    expect(port.syncMemory).toHaveBeenLastCalledWith("owner-1", { kind: "enroll", code: "test-code" });
  });

  it("renders defaults and provider management with model parameters collapsed", async () => {
    const port = aiModelSettingsPort();
    render(<AiModelSettingsView ownerUserId="owner-1" port={port} />);
    expect(await screen.findByText("统一模型配置")).toBeInTheDocument();
    expect(screen.getByText("Memory 总结")).toBeInTheDocument();
    expect(screen.queryByText("任务执行模型")).not.toBeInTheDocument();
    expect(screen.queryByLabelText(/用于任务/)).not.toBeInTheDocument();
    const advanced = screen.getByText("高级模型参数");
    expect(advanced.closest("details")).not.toHaveAttribute("open");
    fireEvent.click(advanced);
    expect(screen.getByLabelText("默认推理强度")).toHaveValue("medium");
    fireEvent.click(screen.getByRole("button", { name: "管理供应商" }));
    expect(screen.getByRole("dialog", { name: "模型供应商" })).toBeInTheDocument();
    expect(screen.getByText("凭据已保存")).toBeInTheDocument();
  });
});
