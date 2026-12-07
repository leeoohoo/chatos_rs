import { fireEvent, render, screen } from "@testing-library/react";
import { beforeEach, describe, expect, it } from "vitest";
import { aiModelSettingsPort } from "../../../test/aiModelSettingsFixture";
import { useAiModelSettingsStore } from "../application/aiModelSettingsStore";
import { AiModelSettingsView } from "./AiModelSettingsView";

describe("AiModelSettingsView", () => {
  beforeEach(() => useAiModelSettingsStore.getState().reset());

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
