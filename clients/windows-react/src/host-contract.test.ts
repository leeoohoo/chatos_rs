import { describe, expect, it } from "vitest";
import changeRequest from "../../contracts/local-agent/v54/fixtures/request-task-change.json";
import changeSuccess from "../../contracts/local-agent/v54/fixtures/task-change-success.json";
import changeConflict from "../../contracts/local-agent/v54/fixtures/task-change-conflict.json";
import healthFailure from "../../contracts/local-agent/v54/fixtures/health-failure.json";
import healthRequest from "../../contracts/local-agent/v54/fixtures/health-request.json";
import healthSuccess from "../../contracts/local-agent/v54/fixtures/health-success.json";
import {
  projectChangeRequestSchema,
  taskChangeResponseSchema,
  healthRequestSchema,
  healthResponseSchema,
  LOCAL_AGENT_MAX_FRAME_BYTES,
  LOCAL_AGENT_MAX_MESSAGE_BYTES,
} from "./features/host-lifecycle/domain/hostContract";

describe("Local Agent Host v54 shared fixtures", () => {
  it("keeps task changes bound to a specific source and operation", () => {
    const { command } = projectChangeRequestSchema.parse(changeRequest);
    const success = taskChangeResponseSchema.parse(changeSuccess);
    expect(success.ok && success.result.receipt.operation_id).toBe(command.operation_id);
    expect(success.ok && success.result.receipt.task_id).toBe(command.task_id);
    const conflict = taskChangeResponseSchema.parse(changeConflict);
    expect(!conflict.ok && conflict.error.code).toBe("conflict");
    expect(projectChangeRequestSchema.safeParse({ ...changeRequest, protocol_version: 53 }).success).toBe(false);
    expect(projectChangeRequestSchema.safeParse({
      ...changeRequest, command: { ...command, expected_task_version: 2 ** 63 },
    }).success).toBe(false);
  });

  it("parses the canonical health request", () => {
    expect(healthRequestSchema.parse(healthRequest).command.type).toBe("health");
  });

  it("parses success with the bounded transport limits", () => {
    const response = healthResponseSchema.parse(healthSuccess);
    expect(response.ok).toBe(true);
    if (response.ok) {
      expect(response.result.max_frame_bytes).toBe(LOCAL_AGENT_MAX_FRAME_BYTES);
      expect(response.result.max_message_bytes).toBe(LOCAL_AGENT_MAX_MESSAGE_BYTES);
      expect(response.result.scheduler).toEqual({
        maximum_concurrent_work_items: 4,
        target_concurrent_work_items: 4,
        effective_maximum_concurrent_work_items: 3,
        pressure_level: "elevated",
        active_work_items: 2,
        idle_workers: 2,
        queued_ready_work_items: 3,
        accepting_new_work: true,
        active_memory_sync_items: 0,
        memory_worker_errors: 0,
        admission_in_flight_work_items: 0,
      });
    }
  });

  it("rejects a stale protocol or a missing scheduler target", () => {
    expect(healthRequestSchema.safeParse({ ...healthRequest, protocol_version: 52 }).success).toBe(false);
    const scheduler = { ...healthSuccess.result.scheduler, target_concurrent_work_items: undefined };
    expect(healthResponseSchema.safeParse({
      ...healthSuccess, result: { ...healthSuccess.result, scheduler },
    }).success).toBe(false);
  });

  it("preserves retryability on typed failures", () => {
    const response = healthResponseSchema.parse(healthFailure);
    expect(response.ok).toBe(false);
    if (!response.ok) expect(response.error.retryable).toBe(true);
  });
});
