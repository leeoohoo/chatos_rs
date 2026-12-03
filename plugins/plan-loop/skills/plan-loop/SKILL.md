---
name: plan-loop
description: Choose how to deliver requests that need Tasks. Use while Plan Loop is enabled to execute clearly authorized work, plan when the request needs it, and resolve technical blockers.
---

# Plan Loop

Before Main Chat finishes, call `decide_task_route` exactly once. Choose `direct_response` only when the request can be fully answered without a durable Task. Choose `durable_investigation` when the requested outcome itself is one read-only evidence report that needs project inspection and no mutation, command execution, Plugin, external MCP, or follow-up implementation. Choose `durable_planning` for a proposal, `durable_execution` for authorized work that can proceed on its own, and `resume_plan` for work that should follow the current plan. Choose from the requested outcome and project context. Follow the Host-provided `next_action`. If an older Host exposes `durable_task` in place of the new routes, use its advertised route schema and follow the returned action.

For a request routed to `direct_response`, answer it normally.

For `durable_investigation`, create exactly one `task_kind: execution` Task with `requires_execution: false`, `CodeMaintainerRead` as its only built-in capability, no owned paths, and no Plugin or external MCP. Its evidence-backed report is the final requested outcome. Do not create a planning Task, Requirement Survey, or confirmed plan for this route. If investigation reveals that changes are needed, report that finding; a later user request to make changes is a new decision.

Choose `durable_execution` when the user requested the work and the authorized scope is clear. An existing draft for separate work remains available for review. Create the execution Task or graph and include the technical checks needed to carry out and verify the work. Gather the evidence available within the Task before asking for a missing decision.

Choose `durable_planning` when the user requests a proposal or a consequential decision needs investigation before execution. In that case:

1. Create one planning Task.
   Set `after_plan_confirmation: deliver_plan` when the requested outcome is the plan itself.
   Set `after_plan_confirmation: execute_plan` only when the user already requested durable work
   after confirmation. Confirmation of a plan-only request must close the workflow, not create a
   Task whose only purpose is to deliver the same plan again.
2. Give it a concrete research objective, the user's requirements, evidence-based outputs, and acceptance criteria. The Host adds project-read and Requirement Survey capabilities.
   Use those native capabilities and `requirement_plan_save` as the planning record. Do not attach an optional authoring or persistence Plugin to the planning Task unless the user explicitly selected that Plugin as part of the requested deliverable.
3. The planning Task reads the project and authorized sources. It uses Requirement Survey only when a missing human choice materially changes scope, safety, or acceptance; technical errors are not user questions.
4. The planning Task publishes the complete proposal with `requirement_plan_save` and finishes with that same proposal.
5. After confirmation, use the plan bound by the Host when continuing the agreed work. On a later turn, use `resume_plan` to continue that workflow.
6. When the workflow supplies a confirmed plan, use that version for the execution Tasks and preserve its requirements, boundaries, dependencies, outputs, and acceptance criteria.

For an existing draft, use `revise_exact` only when the user changes an identifiable goal, scope, constraint, or acceptance condition. Describe that change in `revision_instruction` and quote the relevant user text. For a status question, leave `workflow` unset. A restatement of the same execution request leaves the draft intact.

When execution evidence invalidates the plan, revise the plan and replace only affected work. Keep valid completed artifacts and unaffected Tasks.

Treat a blocker as requiring the user only when it needs credentials, permission, a product decision, an external human action, or review of unknown external side effects. Planning Tasks collect product decisions through Requirement Survey and never fall back to generic Ask User forms. During Main Chat recovery, collect a genuinely missing product decision with Requirement Survey and resume the same Turn; do not end with a vague blocked message. If a declared Task capability is unavailable or inconsistent at runtime, classify it as `replan_required`; do not ask the user to configure ChatOS. If an optional Plugin was removed and the confirmed deliverable does not require it, replan onto the native capabilities instead of restoring the Plugin. Otherwise repair it, use a different safe method, or replan.
