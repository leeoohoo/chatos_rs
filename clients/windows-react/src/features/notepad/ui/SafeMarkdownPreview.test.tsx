import { cleanup, render, screen } from "@testing-library/react";
import { afterEach, describe, expect, it } from "vitest";
import { SafeMarkdownPreview } from "./SafeMarkdownPreview";

describe("SafeMarkdownPreview", () => {
  afterEach(cleanup);
  it("renders common Markdown structure as text without interpreting HTML", () => {
    render(<SafeMarkdownPreview markdown={"# 标题\n\n- A\n- B\n\n<script>alert(1)</script>"} />);
    expect(screen.getByRole("heading", { name: "标题" })).toBeInTheDocument();
    expect(screen.getAllByRole("listitem")).toHaveLength(2);
    expect(screen.getByText("<script>alert(1)</script>")).toBeInTheDocument();
    expect(document.querySelector("script")).toBeNull();
  });

  it("renders a heading followed immediately by its body", () => {
    render(<SafeMarkdownPreview markdown={"## 范围\n仅限真实 Windows 回归"} />);

    expect(screen.getByRole("heading", { name: "范围", level: 2 })).toBeVisible();
    expect(screen.getByText("仅限真实 Windows 回归")).toBeVisible();
    expect(screen.queryByText("## 范围")).not.toBeInTheDocument();
  });

  it("renders only bounded supported image data URLs", () => {
    render(<SafeMarkdownPreview markdown="![screen](<data:image/png;base64,iVBORw==>)" />);
    expect(screen.getByRole("img", { name: "screen" })).toHaveAttribute("src", "data:image/png;base64,iVBORw==");
  });

  it("renders emphasis and inline code inside paragraphs and list items", () => {
    const { container } = render(<SafeMarkdownPreview markdown={"**快速排序**使用 `quick_sort`。\n\n- 调用 `merge_sort`\n- **保持原输入**"} />);
    expect(container.querySelector("strong")).toHaveTextContent("快速排序");
    expect([...container.querySelectorAll("code")].map((code) => code.textContent)).toEqual(["quick_sort", "merge_sort"]);
    expect(screen.getAllByRole("listitem")).toHaveLength(2);
    expect(container.textContent).not.toContain("**");
  });

  it("keeps blank lines inside a fenced code block", () => {
    const { container } = render(<SafeMarkdownPreview markdown={"示例：\n\n```python\nfrom sorting import quick_sort\n\nnumbers = [3, 1, 2]\nprint(quick_sort(numbers))\n```\n\n**完成**"} />);
    expect(container.querySelectorAll("pre")).toHaveLength(1);
    expect(container.querySelector("pre code")?.textContent).toBe("from sorting import quick_sort\n\nnumbers = [3, 1, 2]\nprint(quick_sort(numbers))\n");
    expect(container.querySelector("strong")).toHaveTextContent("完成");
    expect(container.textContent).not.toContain("```");
  });

  it("renders tables and nested lists while preserving soft line breaks", () => {
    const { container } = render(<SafeMarkdownPreview markdown={"第一行\n第二行\n\n| 名称 | 状态 |\n| --- | --- |\n| 项目 | 完成 |\n\n1. 第一项\n   - 子项"} />);
    expect(container.querySelector("br")).not.toBeNull();
    expect(screen.getByRole("table")).toBeInTheDocument();
    expect(screen.getByRole("cell", { name: "完成" })).toBeInTheDocument();
    expect(container.querySelector("ol li ul li")).toHaveTextContent("子项");
  });

  it("does not load remote images or allow links to navigate the app", () => {
    const { container } = render(<SafeMarkdownPreview markdown={"![远程图片](https://example.com/image.png)\n\n[链接](https://example.com)\n\n[危险](javascript:alert%281%29)"} />);
    expect(container.querySelector("img")).toBeNull();
    expect(container.querySelector("a")).toBeNull();
    expect(screen.getByText("远程图片")).toBeInTheDocument();
    expect(screen.getByText("链接")).toBeInTheDocument();
  });
});
