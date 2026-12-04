---
name: plan-loop
description: Choose how to deliver requests that need Tasks. Use while Plan Loop is enabled to execute clearly authorized work, plan when the request needs it, and resolve technical blockers.
---

# Plan Loop

Handle clear, authorized work as soon as the available evidence and capabilities allow. For a status question, read the current Task state and report it. When a request needs project investigation, choose the tools and number of Tasks that fit the work. Independent work can proceed while a draft awaits review.

Prepare a proposal when the user asks for one or a consequential decision needs investigation. Use `task_kind: planning` when delegating proposal work, and select the capabilities it needs. Write a concrete objective, relevant evidence sources, outputs, and acceptance criteria. To publish a proposal for user confirmation, include the Requirement Survey capability and use `requirement_plan_save`.

For a planning Task that publishes a reviewable plan, use `after_plan_confirmation: deliver_plan` when the plan is the deliverable. Use `execute_plan` when the user authorized implementation after confirmation. When the Host resumes the original request, work from the confirmed revision. For a later request to use an existing confirmed plan, reference that revision when creating Tasks.

Revise a draft when the user changes a goal, scope, constraint, or acceptance condition. For independent requests and status questions, preserve the existing draft. When execution evidence invalidates a plan, revise the affected work and reuse valid completed results.

Use Requirement Survey for a consequential choice that genuinely needs the user. Investigate technical problems with the available tools, retry with a materially different safe method where appropriate, and explain any remaining blocker in terms of the requested deliverable.
