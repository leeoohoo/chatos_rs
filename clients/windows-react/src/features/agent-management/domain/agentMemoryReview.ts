import { z } from "zod";

export type AgentMemoryReviewTarget =
  | { kind: "direct"; room_id: string }
  | { kind: "team"; team_id: string; agent_id: string };

export const memoryReviewScopes = ["thread", "project", "agent"] as const;
export type AgentMemoryReviewScope = typeof memoryReviewScopes[number];

export type AgentMemoryReviewAction =
  | { kind: "correct"; replacement: string }
  | { kind: "pin" | "unpin" | "deprioritize" | "restore_priority" | "clear_correction" | "forget" };

export type AgentMemoryReviewMutation = {
  factId: string;
  revision: string;
  operationId: string;
  action: AgentMemoryReviewAction;
};

export const memoryReviewObservationSchema = z.object({
  factId: z.string(),
  factKey: z.string(),
  value: z.json(),
  observedAt: z.string().nullable(),
  state: z.string(),
  conflictsWith: z.array(z.string()),
  sourceRefs: z.array(z.string()),
  revision: z.string().regex(/^\d+$/),
  pinned: z.boolean(),
  corrected: z.boolean(),
  deprioritized: z.boolean(),
});

export type AgentMemoryReviewObservation = z.infer<typeof memoryReviewObservationSchema>;

export type AgentMemoryReviewInput = {
  ownerUserId: string;
  target: AgentMemoryReviewTarget;
  scope: AgentMemoryReviewScope;
  mutation?: AgentMemoryReviewMutation;
};
