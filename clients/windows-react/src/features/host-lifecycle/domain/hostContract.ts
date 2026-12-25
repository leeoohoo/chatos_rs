import { z } from "zod";

export const LOCAL_AGENT_PROTOCOL_VERSION = 54 as const;
export const LOCAL_AGENT_MAX_FRAME_BYTES = 4 * 1024 * 1024;
export const LOCAL_AGENT_MAX_MESSAGE_BYTES = 64 * 1024 * 1024;

const healthResultSchema = z.object({
  type: z.literal("health"),
  service: z.literal("chatos-local-agent-host"),
  storage_ready: z.literal(true),
  recovered_claims: z.number().int().nonnegative(),
  max_frame_bytes: z.literal(LOCAL_AGENT_MAX_FRAME_BYTES),
  max_message_bytes: z.literal(LOCAL_AGENT_MAX_MESSAGE_BYTES),
  scheduler: z.object({
    maximum_concurrent_work_items: z.number().int().positive(),
    target_concurrent_work_items: z.number().int().positive(),
    effective_maximum_concurrent_work_items: z.number().int().positive(),
    pressure_level: z.enum(["normal", "elevated", "serious", "critical"]),
    active_work_items: z.number().int().nonnegative(),
    idle_workers: z.number().int().nonnegative(),
    queued_ready_work_items: z.number().int().nonnegative(),
    accepting_new_work: z.boolean().default(true),
    active_memory_sync_items: z.number().int().nonnegative().default(0),
    memory_worker_errors: z.number().int().nonnegative().default(0),
    admission_in_flight_work_items: z.number().int().nonnegative().default(0),
  }),
});

const hostErrorSchema = z.object({
  code: z.string().min(1),
  message: z.string().min(1),
  retryable: z.boolean(),
});

export const healthRequestSchema = z.object({
  protocol_version: z.literal(LOCAL_AGENT_PROTOCOL_VERSION),
  command_id: z.string().min(1),
  command: z.object({ type: z.literal("health") }),
});

export const healthResponseSchema = z.discriminatedUnion("ok", [
  z.object({
    protocol_version: z.literal(LOCAL_AGENT_PROTOCOL_VERSION),
    command_id: z.string().min(1),
    ok: z.literal(true),
    result: healthResultSchema,
    error: z.undefined().optional(),
  }),
  z.object({
    protocol_version: z.literal(LOCAL_AGENT_PROTOCOL_VERSION),
    command_id: z.string().min(1),
    ok: z.literal(false),
    result: z.undefined().optional(),
    error: hostErrorSchema,
  }),
]);

export type HealthRequest = z.infer<typeof healthRequestSchema>;
export type HealthResponse = z.infer<typeof healthResponseSchema>;

// A raw JSON number outside this range has already lost precision in JS.
// Only accept safe Host versions at this boundary.
const positiveVersion = z.number().int().positive().max(Number.MAX_SAFE_INTEGER);
const changeEnvelope = {
  protocol_version: z.literal(LOCAL_AGENT_PROTOCOL_VERSION),
  command_id: z.string().min(1),
};
export const projectChangeRequestSchema = z.object({
  ...changeEnvelope,
  command: z.object({
    type: z.literal("request_task_change"),
    owner_user_id: z.string().min(1),
    task_id: z.string().min(1),
    source_message_id: z.string().min(1),
    conversation_id: z.string().min(1),
    operation_id: z.string().min(1),
    expected_task_version: positiveVersion,
    expected_requirement_version: positiveVersion,
    expected_review_id: z.number().int().nonnegative().max(Number.MAX_SAFE_INTEGER),
    mode: z.enum(["record", "dispatch", "apply"]),
    content: z.string().trim().min(1).max(4000),
    room_id: z.null().optional(),
    pause_generation: z.null().optional(),
  }),
});

export const taskChangeResponseSchema = z.discriminatedUnion("ok", [
  z.object({
    ...changeEnvelope,
    ok: z.literal(true),
    result: z.object({
      type: z.literal("task_change"),
      receipt: z.object({
        task_id: z.string().min(1),
        project_id: z.string().nullable(),
        request_id: z.string().min(1),
        operation_id: z.string().min(1),
        task_version: positiveVersion,
        requirement_version: positiveVersion,
        review_id: z.number().int().nonnegative().max(Number.MAX_SAFE_INTEGER),
        pause_generation: positiveVersion.nullable(),
        state: z.enum(["recorded", "queued", "applied", "cancelled", "superseded"]),
        can_dispatch: z.boolean(),
      }),
    }),
    error: z.undefined().optional(),
  }),
  z.object({ ...changeEnvelope, ok: z.literal(false), error: hostErrorSchema, result: z.undefined().optional() }),
]);
