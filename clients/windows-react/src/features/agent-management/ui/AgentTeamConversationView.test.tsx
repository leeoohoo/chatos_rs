import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, expect, it, vi } from "vitest";
import { AgentTeamConversationView } from "./AgentTeamConversationView";
import { profile, stubPort } from "./AgentManagementViewFixtures";

afterEach(cleanup);

function setup(loadTeamConversation = vi.fn().mockResolvedValue({ teamId: "room", messages: [], deliveries: [] })) {
  const profiles = ["小李", "小李-设计", "小周"].map((name, i) => ({ ...profile(), name, id: String(i) }));
  const queueTeamMessage = vi.fn().mockResolvedValue({ teamId: "room" });
  const port = stubPort({
    queueTeamMessage,
    loadTeamConversation,
    dispatchNextTeamDelivery: vi.fn().mockResolvedValue(null),
    loadTeamMemberActivity: vi.fn(),
  });
  const view = (list = profiles) => (
    <AgentTeamConversationView
      port={port} profiles={list} ownerUserId="owner" projects={[]}
      detail={{
        team: {
          id: "room", projectId: "group:room", name: "Test", goal: "", defaultAgentId: null,
          projectManagerAgentId: null, memberCount: list.length, createdAtUnixMs: 1, updatedAtUnixMs: 1,
        },
        members: list.map(({ id }) => ({ agentId: id, role: "", responsibility: "", joinedAtUnixMs: 1 })),
      }}
    />
  );
  const { rerender } = render(view());
  const input = screen.getByLabelText("输入群消息");
  return {
    queueTeamMessage, input, button: screen.getByLabelText("发送群聊消息"),
    type: (value: string) => fireEvent.change(input, { target: { value } }),
    removeFirst: () => rerender(view(profiles.slice(1))),
  };
}

it("previews and queues only the longest match", async () => {
  const { queueTeamMessage, type, button } = setup();
  type("@小李-设计 请处理");
  expect(screen.getByText("@小李-设计")).toBeVisible();
  await waitFor(() => expect(button).toBeEnabled());
  fireEvent.click(button);
  expect(queueTeamMessage).toHaveBeenCalledWith("owner", "room", "@小李-设计 请处理", ["1"], []);
});

it("requires an explicit literal choice, invalidated on edit, before broadcasting", async () => {
  const { queueTeamMessage, input, type, button } = setup();
  type("@小李帮我看看");
  await screen.findByRole("alert");
  expect(button).toBeDisabled();
  fireEvent.keyDown(input, { key: "Enter" });
  expect(queueTeamMessage).not.toHaveBeenCalled();
  fireEvent.click(screen.getByText(/仅作文本/));
  await waitFor(() => expect(button).toBeEnabled());
  type("@小李帮我看看这条");
  expect(button).toBeDisabled();
  fireEvent.click(screen.getByText(/仅作文本/));
  fireEvent.click(button);
  await waitFor(() => expect(queueTeamMessage).toHaveBeenCalledWith("owner", "room", "@小李帮我看看这条", [], []));
});

it("keeps an invalidated chip visible instead of dropping its recipient", async () => {
  const { queueTeamMessage, removeFirst, type, button } = setup();
  type("@小李");
  fireEvent.click(screen.getAllByRole("option")[0]!);
  type("处理一下");
  await waitFor(() => expect(button).toBeEnabled());
  removeFirst();
  expect(button).toBeDisabled();
  expect(screen.getByRole("alert")).toHaveTextContent("移除后重选");
  expect(queueTeamMessage).not.toHaveBeenCalled();
});

it("preserves the first visible row when new messages also increase the transcript height", async () => {
  const message = (id: string) => ({
    id, content: id, senderKind: "human", senderId: "owner", createdAtUnixMs: Number(id),
    attachments: [], mentionedAgentIds: [],
  });
  const snapshot = (ids: string[], hasOlder: boolean) => ({
    teamId: "room", messages: ids.map(message), deliveries: [], hasOlder,
  });
  const load = vi.fn().mockResolvedValueOnce(snapshot(["2"], true)).mockResolvedValueOnce(snapshot(["1"], false));
  setup(load);
  const button = await screen.findByText(/加载更早消息/);
  const transcript = button.parentElement!;
  const row = transcript.lastElementChild!;
  Object.defineProperty(transcript, "scrollHeight", { get: () => load.mock.calls.length === 1 ? 300 : 500 });
  vi.spyOn(row, "getBoundingClientRect").mockImplementation(() =>
    new DOMRect(0, load.mock.calls.length === 1 ? 30 : 100, 80, 20));
  transcript.scrollTop = 10;
  fireEvent.click(button);
  await waitFor(() => expect(transcript.scrollTop).toBe(80));
});
