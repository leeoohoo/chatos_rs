import { fireEvent, render, screen, waitFor } from "@testing-library/react";
import { describe, expect, it, vi } from "vitest";
import type { AgentMemoryReviewInput, AgentMemoryReviewObservation } from "../domain/agentMemoryReview";
import { AgentMemoryReviewButton } from "./AgentMemoryReview";

describe("Agent memory review", () => {
  it("uses the selected native scope and retries edits with the same UUID and exact revision", async () => {
    const fact: AgentMemoryReviewObservation = {
      factId: "release-fact", factKey: "release.status", value: "Awaiting certification",
      observedAt: null, state: "active", conflictsWith: [], sourceRefs: ["record-1"],
      revision: "9007199254740993", pinned: false, corrected: false, deprioritized: false,
    };
    const review = vi.fn(async (input: AgentMemoryReviewInput) => {
      if (!input.mutation) return [fact];
      if (review.mock.calls.filter(([call]) => call.mutation).length === 1) throw new Error("Response timed out");
      return null;
    });
    const target = { kind: "team", team_id: "team-a", agent_id: "agent-a" } as const;
    const showModal = HTMLDialogElement.prototype.showModal;
    HTMLDialogElement.prototype.showModal = function () { this.setAttribute("open", ""); };
    try {
      render(<AgentMemoryReviewButton ownerUserId="owner-a" target={target} review={review} />);
      fireEvent.click(screen.getByRole("button", { name: "记忆" }));
      expect(await screen.findByText("Awaiting certification")).toBeVisible();
      expect(review).toHaveBeenNthCalledWith(1, { ownerUserId: "owner-a", target, scope: "project" });
      fireEvent.click(screen.getByRole("button", { name: "固定" }));
      expect(await screen.findByRole("alert")).toHaveTextContent("Response timed out");
      fireEvent.click(screen.getByRole("button", { name: "重试操作" }));
      await waitFor(() => expect(review).toHaveBeenCalledTimes(4));
      const original = review.mock.calls[1][0];
      expect(original.mutation).toMatchObject({
        factId: "release-fact", revision: "9007199254740993", action: { kind: "pin" },
      });
      expect(review.mock.calls[2][0]).toEqual(original);

      fireEvent.click(await screen.findByRole("button", { name: "更正" }));
      const editor = screen.getByRole("textbox", { name: "更正内容" });
      expect(editor).not.toHaveAttribute("maxlength");
      const replacement = "更正后的项目规范。".repeat(300);
      fireEvent.change(editor, { target: { value: replacement } });
      fireEvent.click(screen.getByRole("button", { name: "保存更正" }));
      await waitFor(() => expect(screen.queryByRole("textbox")).toBeNull());
      expect(review.mock.calls[4][0].mutation?.action).toEqual({ kind: "correct", replacement });
    } finally {
      HTMLDialogElement.prototype.showModal = showModal;
    }
  });
});
