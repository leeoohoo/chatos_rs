import { z } from "zod";
import { LOCAL_AGENT_PROTOCOL_VERSION } from "../features/host-lifecycle/domain/hostContract";

const successEnvelope = <Result extends z.ZodType>(result: Result) =>
  z.object({
    protocol_version: z.literal(LOCAL_AGENT_PROTOCOL_VERSION),
    command_id: z.string().min(1),
    ok: z.literal(true),
    result,
    error: z.null().optional(),
  });

const conversationIdentitySchema = z.object({
  conversation_id: z.string().min(1),
  owner_user_id: z.string().min(1),
  title: z.string(),
  resource: z
    .object({
      kind: z.enum(["contact", "project"]),
      resource_id: z.string().min(1),
    })
    .nullable(),
  version: z.number().int().positive(),
  created_at_unix_ms: z.number().int().nonnegative(),
  updated_at_unix_ms: z.number().int().nonnegative(),
});

const turnSchema = z.object({
  turn_id: z.string().min(1),
  conversation_id: z.string().min(1),
  user_message_id: z.string().min(1),
  run_id: z.string().min(1),
  status: z.enum(["running", "succeeded", "failed", "cancelled"]),
  created_at_unix_ms: z.number().int().nonnegative(),
  updated_at_unix_ms: z.number().int().nonnegative(),
});

const messageSchema = z.object({
  message_id: z.string().min(1),
  conversation_id: z.string().min(1),
  turn_id: z.string().min(1),
  ordinal: z.number().int().positive(),
  role: z.enum(["user", "assistant"]),
  content: z.unknown(),
  metadata: z.unknown(),
  created_at_unix_ms: z.number().int().nonnegative(),
});

const attachmentSchema = z.object({
  attachment_id: z.string().min(1),
  conversation_id: z.string().min(1),
  turn_id: z.string().min(1),
  message_id: z.string().min(1),
  ordinal: z.number().int().positive(),
  display_name: z.string().min(1),
  media_type: z.string().min(1),
  byte_size: z.number().int().nonnegative(),
  sha256: z.string().regex(/^[a-f0-9]{64}$/),
  authorized_local_ref: z.string().startsWith("local-attachment:"),
  metadata: z.unknown(),
  created_at_unix_ms: z.number().int().nonnegative(),
});

export const conversationHistoryPageSchema = z.object({
  conversation: conversationIdentitySchema,
  turns: z.array(turnSchema),
  task_graph_turn_ids: z.array(z.string().min(1)).optional(),
  pending_turn_ids: z.array(z.string().min(1)).optional(),
  unavailable_turn_ids: z.array(z.string().min(1)).optional(),
  messages: z.array(messageSchema),
  visible_replies: z.array(z.object({
    message_id: z.string().min(1),
    display_id: z.string().min(1),
    replacement_key: z.string().min(1).optional(),
    text: z.string().optional(),
    task_index: z.number().int().nonnegative().optional(),
    expects_task_graph: z.boolean().optional(),
  })).optional(),
  reply_task_references: z.array(z.object({
    display_id: z.string().min(1),
    task_id: z.string().min(1),
    conversation_id: z.string().min(1),
    turn_id: z.string().min(1),
    user_message_id: z.string().min(1),
  })).optional(),
  attachments: z.array(attachmentSchema),
  next_before_cursor: z.string().min(1).nullable().default(null),
});

export const conversationHistoryResponseSchema = successEnvelope(
  z.object({
    type: z.literal("conversation_history"),
    page: conversationHistoryPageSchema,
  }),
);

export type ConversationHistoryPage = z.infer<typeof conversationHistoryPageSchema>;

export const taskDisplayStatusSchema = z.enum([
  "pending", "ready", "queued", "running", "succeeded", "failed", "cancelled", "blocked",
  "reviewing_followup", "waiting_confirmation",
  "execution_failed", "dependency_blocked", "result_blocked", "waiting_project_lock", "dependency_delivery_blocked",
  "acceptance_failed", "acceptance_passed", "evidence_incomplete",
]);

const taskSchema = z.object({
  graph_id: z.string().min(1),
  owner_user_id: z.string().min(1),
  source_entity_type: z.string().min(1),
  source_entity_id: z.string().min(1),
  task_id: z.string().min(1),
  title: z.string().min(1),
  model_config_ref: z.string().min(1),
  model_config_revision: z.string().min(1),
  input: z.unknown(),
  status: z.enum(["pending", "ready", "running", "succeeded", "failed", "cancelled", "blocked"]),
  display_status: taskDisplayStatusSchema.optional(),
  run_evidence_version: z.number().int().positive().optional(),
  active_run_id: z.string().min(1).nullable(),
  terminal_run_id: z.string().min(1).nullish(),
  terminal_run_status: z.string().min(1).nullish(),
  version: z.number().int().positive(),
  created_at_unix_ms: z.number().int().nonnegative(),
  updated_at_unix_ms: z.number().int().nonnegative(),
});

export const messageTaskGraphSchema = z.object({
      refresh_policy: z.object({
        has_active_tasks: z.boolean(),
        realtime_interval_ms: z.number().int().positive(),
        fallback_interval_ms: z.number().int().positive(),
        empty_retry_interval_ms: z.number().int().positive(),
        empty_retry_limit: z.number().int().nonnegative().max(255),
      }).optional(),
      root_task_ids: z.array(z.string().min(1)),
      nodes: z.array(
        z.object({
          task: taskSchema,
          presentation: z.object({
            status: taskDisplayStatusSchema,
            can_retry: z.boolean(),
            can_cancel: z.boolean(),
            can_force_restart: z.boolean(),
          }).optional(),
          latest_run: z.object({
            run_id: z.string().min(1),
            owner_entity_id: z.string().min(1),
            status: z.string().min(1),
            terminal_outcome: z.unknown().optional(),
            next_attempt_at_unix_ms: z.number().int().nonnegative().nullish(),
            created_at_unix_ms: z.number().int().nonnegative(),
            updated_at_unix_ms: z.number().int().nonnegative(),
          }).nullish(),
          depth: z.number().int().nonnegative(),
          is_root: z.boolean(),
          is_current_message: z.boolean(),
        }),
      ),
      edges: z.array(
        z.object({
          source_task_id: z.string().min(1),
          target_task_id: z.string().min(1),
          kind: z.string().min(1),
        }),
      ),
      source_conversation_id: z.string().min(1),
      source_turn_id: z.string().min(1),
      source_user_message_id: z.string().min(1).nullable(),
    });

export const messageTaskGraphResponseSchema = successEnvelope(
  z.object({
    type: z.literal("message_task_graph"),
    graph: messageTaskGraphSchema,
  }),
);

export type MessageTaskGraph = z.infer<typeof messageTaskGraphSchema>;

export const runEventSchema = z.object({
  cursor: z.number().int().nonnegative(),
  event_id: z.string().min(1),
  run_id: z.string().min(1),
  event_type: z.string().min(1),
  payload: z.unknown(),
  created_at_unix_ms: z.number().int().nonnegative(),
});

export const runEventsResponseSchema = successEnvelope(
  z.object({
    type: z.literal("events"),
    events: z.array(runEventSchema),
    next_cursor: z.number().int().nonnegative(),
  }),
);
