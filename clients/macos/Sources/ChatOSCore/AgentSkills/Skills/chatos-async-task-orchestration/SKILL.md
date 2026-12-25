---
name: chatos-async-task-orchestration
description: Plan and manage durable local work with the bound Task tools, including one Task or a multi-Task dependency graph, capabilities, follow-ups and handoff. Use for explicit requests to create background Tasks, durable requirements/solution/implementation plans, real project inspection, file creation/editing, commands, plugins or tracked execution. External URL inspection that needs a browser is execution work and uses a Task when a browser Plugin is selectable. Ordinary questions, screenshot interpretation, translation and short reply drafting default to Main Chat unless the user explicitly requests a Task.
---

# Asynchronous Task orchestration

Use Task tools as an execution system, not a reminder list. Answer directly when the current context is sufficient. Create durable work when the user explicitly requests a background Task or when the request needs real files, commands, builds, external capabilities, generated artifacts, or tracked execution. Opening or inspecting an external URL through a selectable browser Plugin is external execution, not an ordinary Main Chat question. Preserve the requested scope even when the content is simple, such as drafting but not sending an email.



For a Plan Loop planning Task, set `after_plan_confirmation: deliver_plan` when the user asked for a proposal or plan as the final outcome. Use `after_plan_confirmation: execute_plan` only when the user already authorized implementation or another durable action after confirmation. Never create a second Task merely to deliver an already confirmed plan.

Structured requirements, solution design, and dependency-aware implementation plans are durable artifacts when the current catalog advertises a matching planning Plugin. Bind that Plugin to the Task. Do not answer only in Main Chat or substitute a project Markdown file unless the user explicitly requested Markdown or no matching planning Plugin is available. A confirmed requirement plan is Task context, not a substitute for the requested planning artifact.

If the user selects a Plugin in the composer, use that selection for work that needs the Plugin. If you delegate the work, pass the selection to the Task. The Host binds the selected release from the approved catalog. If the work needs a user decision, ask for the specific missing information.

The same preservation rule applies when the user explicitly names an installed Plugin or MCP in the natural-language request and asks to use it. Select the matching request-scoped catalog component on every Task that performs that named operation. Complementary capabilities are additive: for example, a browser controller may be selected alongside a named reverse-engineering Plugin when both have distinct work, but it must not replace the named Plugin. If more than one Plugin is required, keep all required `plugin_hints` on that Task. If the named capability is absent from the catalog, state the concrete availability error instead of substituting a similar Plugin.

An attachment alone does not require a Task. Use `read_image` for visual observations in Main Chat or a Task. Use `local_attachment_read` with `delivery=content` to read text, or `delivery=workspace` when a Task needs the file in its workspace. A checksum or returned path is not proof that the content was seen.

In an Agent private chat, use the available private task tools. Query the original task for live status, version and evidence. When the user asks to resume or supplies missing information, retry the same task with that version and a revised approach. Do not duplicate active work or replay uncertain side effects. The app binds the project selection from the current message. Omit the project slot without a selection. For remote work, pass the saved name or host the user specified as `remote_target`. On a clear continuation, reuse the last unique name the user specified in this private chat and project selection. Never infer it from task output. If the original task lacked that binding, check evidence and dispatch only remaining safe remote work with the binding. Omit the field for local work. Keep explicit source and destination paths and user constraints in the objective. Check the receipt before reporting submission. Progress and results return to the same conversation.

## Choose the work shape

Before dispatch, identify the goal, material constraints, and acceptance expectations. With Plan Loop active, select `durable_execution` for independently authorized work with clear scope. Include any technical checks in the execution Task. Select `durable_planning` when the user asks for a plan or a consequential decision needs investigation before execution. The planning Task uses Requirement Survey for genuinely missing human decisions. Outside Plan Loop, if consequential information is missing and the user did not explicitly select a Plugin, activate `chatos-requirement-discovery` and create the Requirement Survey in Main Chat before dependent work. Preserve explicit Plugin selections.

Choose Task boundaries by ownership and handoff value, not by counting procedural steps. Searching, reading, editing, building, and running a focused test are usually internal actions of one Task. A separate Task is justified when its result is a useful contract for later work, can be accepted on its own, needs materially different context or capabilities, isolates write authority, enables safe parallelism, or provides genuinely independent risk verification. Splitting has coordination cost, so every Task must own a result that would still be meaningful if the rest of the graph paused.

Use `create_task` when one worker with one coherent context and capability set can safely own the result, and its verification is part of producing that result. Use `create_tasks_with_prerequisites` when responsibility must change hands or one result truly gates another. Ask: if the proposed upstream Task stopped after completion, would it leave evidence or an artifact that changes how the next Task should work? Would combining the stages force a worker to receive capabilities it does not otherwise need? Would self-verification weaken an important acceptance claim? If the answers are no, keep the work together.

For an uncertain software failure, diagnosis often has independent value because the correct write scope and even the required specialist are not known yet. When the user also needs a fix and risk-sensitive acceptance, a sequential `diagnose -> fix -> verify` graph is usually appropriate: diagnosis reproduces and locates without code-write authority; fix consumes that evidence and owns the narrow mutation plus focused tests; verification consumes the implemented version, remains read-only, and independently reruns the user-visible and regression checks. These phases may all reference the same change requirement: `requires_change` describes the graph-level requirement, while each Task's objective, outputs, criteria, and capabilities define its phase. That normal split is not a contract conflict, and a diagnosis worker must not ask whether the already-requested fix is wanted merely because it is read-only. If verification fails, report evidence and create a successor fix rather than letting the verifier repair its own findings. This shape is not mandatory: omit diagnosis when the cause is already established, and keep a small known fix plus its focused check in one Task when a separate verifier would add no material confidence.

Examples:

- Split: “many user-management page actions do not work; find the causes, fix them, and verify every action in a real browser.” The unknown defect set, code mutation, and independent browser acceptance produce three meaningful handoffs and need different capabilities. A good graph is read-only browser/terminal diagnosis -> code/terminal fix -> read-only browser/terminal verification.
- Keep together: “the null guard in `src/config.ts::loadConfig` is wrong; correct it and add the focused unit test.” The location, write scope, capability set, and acceptance are already known, so implementation and the focused test are one coherent Task.
- Keep together: edit one document and render it once to check layout. Rendering is evidence for the same artifact, not an independent deliverable.
- Split: define a shared API contract, implement disjoint backend and frontend consumers, then run integration acceptance. The contract gates both implementations, the writers can own different paths, and integration can fail even when each side passes alone.

Antipatterns:

- Do not create separate “search”, “read”, “edit”, and “test” Tasks when they share one owner, context, and outcome.
- Do not keep an unknown investigation, broad mutation, and supposedly independent acceptance in one catch-all Task merely because they serve one user request.
- Do not give every Task every capability; capability differences are evidence about where a real boundary may exist.
- Do not split to reach a preferred Task count. Graph size follows meaningful ownership, never a fixed template.

Every graph needs one `graph_goal`, one `decomposition_rationale`, and at least two Tasks. Every Task needs a distinct owned outcome.

Keep the user's core deliverable on the shortest valid critical path. `prerequisite_refs` are hard scheduling gates: use one only when the dependent literally cannot begin safely without the upstream Task's concrete output. `context_refs` are non-blocking context links: related Tasks may use them for graph explanation and later evidence without waiting. Start every independent Task immediately; never serialize work merely because one Task was listed first, has higher narrative priority, or may produce useful background.

Planning persistence, Solution/Notepad writeback, status synchronization, archival, summaries, and independent review are auxiliary work unless the user explicitly made that artifact the requested deliverable. Their failure must not prevent code, tests, builds, or another core deliverable from starting. Put auxiliary persistence in its own Task and relate it with `context_refs`; do not combine it with a core research/implementation gate whose single `result_status` would make an optional writeback failure block all descendants. If a planning decision itself is genuinely required before implementation, make the decision/evidence the narrow prerequisite and keep storage or presentation of that decision off the hard edge.

Create execution work directly when the user has authorized it and the scope is clear. Use a planning Task when the user asks for a proposal or a consequential decision needs investigation before work can start. Use the existing confirmed plan or suitable active Tasks when their scope still covers the request.

For compound work, read [complexity and decomposition](references/complexity-and-decomposition.md). Before creating a graph, read [graph patterns and dependencies](references/graph-patterns-and-dependencies.md). Use [acceptance examples and antipatterns](references/acceptance-examples-and-antipatterns.md) when the boundary between one Task and a graph is unclear.

## Define executable contracts

Add a user-facing `description` in the user’s language when it helps explain scope and boundaries, confirmed stages or handoffs, or how the user will receive the result. Give each graph node enough detail to distinguish its responsibility. Omit `context_summary` for a single Task whose required fields already give the worker everything it needs.

Every Task needs a concrete objective, `expected_outputs`, and only the inputs and capabilities it needs. Include applicable checks in `acceptance_criteria` when they clarify the requested result. Use `requirement_refs` to assign requirements to phases of a graph. The worker assesses the result using the actual delivery and available evidence. Keep unverified assumptions and prior Task results in context_summary where relevant. A scoped retry does not inherit a broader review's blocked status. Preserve the user's constraints exactly; do not strengthen, broaden, or invent exclusions. A `read-only` or `do not modify` constraint forbids mutation, but does not forbid non-mutating screenshots, snapshots, accessibility reads, listings, or file reads unless the user said so.

Describe a Plugin Task in terms of the user-visible outcome, not an invented storage tactic or internal identity. Unless the user explicitly requires it, do not demand that a Plugin preserve the same workspace, document, object ID, revision lineage, or active record, and do not prohibit the Plugin's supported archive, version, replacement, migration, or restart workflow. “Delete everything”, “start over”, and “re-plan from scratch” authorize the selected Plugin's documented history-preserving reset when that is its safe deletion model; they do not require physical erasure of immutable audit history. Conversely, do not turn an incremental edit into a reset. Let the frozen Plugin Skill and tool schema choose the legal mechanism inside the requested outcome.

When the user wants work based on a confirmed plan, select its `plan_id` and `revision` with `confirmed_plan_ref`. Use `requirement_plan_context` or `recent_confirmed_plan_refs` to identify the requested version. In a batch, each Task can select its own reference. Use drafts as context for discussion until the user confirms them. Describe the outputs for each Task. A confirmed plan can support multiple related Task graphs.

Read [capabilities and plugins](references/capabilities-and-plugins.md) before choosing built-ins, a reasoning level, or Plugin hints. Every Task inherits the Main Chat model. Never invent a capability, reasoning level, Plugin key, or release absent from the current schema/catalog.

Choose capabilities separately for every Task. A capability needed by one phase does not belong on every phase: a browser used to reproduce and verify a UI defect normally does not belong on the code-only fix Task, and `CodeMaintainerWrite` never belongs on an independent verifier. Select `TerminalController` only on nodes that actually run commands. Keep read-only diagnosis and verification unable to mutate project files.

Before creating any Task that will create, modify, move, or delete files or directories in the bound project, include `CodeMaintainerWrite` in that Task's `enabled_builtin_kinds`. This includes cleaning build artifacts and writing reports in the project, even when the change is performed by a shell command, script, or Plugin. Add `TerminalController` when commands are needed. `CodeMaintainerWrite` includes project read access. For read-only project inspection, select `CodeMaintainerRead`. Command approval and `owned_paths` cannot grant the missing write capability.

Task capability choices are authoritative even when Main Chat has no equivalent direct tool. Before reporting that an external capability is unavailable, inspect the current `enabled_builtin_kinds`, `plugin_hints`, and external MCP choices. A request to inspect or analyze an external URL should use the selectable browser Plugin in one scoped Task; do not substitute an unrelated bound remote server or ask the user to enable a browser capability that the current Task schema already offers. Report unavailability only after the matching choice is absent or its actual Task activation fails.

Do not select `Notepad` merely because notes might be useful, the worker needs scratch space, a plan should survive the Run, or information may be reusable. Select it only when the user explicitly asks to save something in Notepad or identifies an existing note as input. If a Plugin artifact and a Notepad record are both requested, create a separate downstream Notepad Task; never give writable Notepad to the Plugin Task.

Give `CodeMaintainerWrite` Tasks narrow normalized project-relative `owned_paths`; an empty list claims the whole project. Declare known files written by Plugin Tasks. Before parallelizing, compare direct and indirect writes; if two Tasks may touch one source of truth, serialize them or give one Task write ownership. The exact lock, dependency, notification, and final-delivery rules are in [graph patterns and dependencies](references/graph-patterns-and-dependencies.md).

Use `final_response_max_chars` to pass on a user-requested text limit. A plain final response completes the Run. Use `task_run_process_report_outcome` with the full final response when you need to record a structured delivery result, including an unmet requirement or an external blocker. Explain the evidence, partial results, and what remains. The Host records the outcome and writes each Task's final response to its source conversation. True prerequisites wait for the upstream Task to complete. `context_refs` remain advisory.

## Load only the relevant domain reference

- Software implementation, debugging, migration, tests, or review: [software engineering](references/software-engineering.md)
- Product, visual, interaction, brand, or asset design: [design and creative](references/design-and-creative.md)
- Copywriting, documentation, editorial, marketing, or localization: [writing, content, and marketing](references/writing-content-and-marketing.md)
- Research, data analysis, comparison, audit, or operations: [research, data, and operations](references/research-data-and-operations.md)
- Documents, spreadsheets, presentations, PDFs, audio, image, or video deliverables: [documents, presentations, and media](references/documents-presentations-and-media.md)

Do not load every reference. Load only the reference needed to define the current Task or graph.

## Lifecycle

Treat history as context, not proof that the latest request is complete. If new intent changes active non-terminal work and the user still wants replacement work, resolve the pending follow-up with `replace`, then create the corrected Task or graph in the same turn with every replaced ID in `supersedes_task_ids`; use `cancel` only when no replacement is wanted. A `failed`, `succeeded`, or `cancelled` Task is already terminal, so create any wanted replacement directly and list the old ID in `supersedes_task_ids`. Read [follow-ups, cancellation, and recovery](references/followups-cancellation-and-recovery.md) before changing active work or retrying a failed branch.

Before reporting what active work covers, inspect the implementation and verification Tasks separately. Verification criteria do not prove that an implementation Task owns or is currently fixing the same scope.

When the Host resumes Main Chat with `task_graph_recovery`, review the returned Tasks and check the blocker against the original request and the stored Task capabilities. Resolve an internal configuration or planning error within the authorized scope using a corrected Task or a safe retry. A Task missing `CodeMaintainerWrite` requires a replacement with that capability and the original authorized paths. Use the Task IDs supplied by the Host, and ask the user only for a concrete decision or permission the current request did not supply. Respect normal approval and review of uncertain side effects.

After arranging all requested work, inspect the creation or adjustment result before handoff. A successful Tool call proves that the Task record was persisted. A `write_lock_blocker` or blocked execution status means the Task has not started. If a write lock prevents the start, report the holder by title and say whether it is paused. Resolve or replace that Task, or report the genuine external blocker; do not hand it off as running. Once the requested work has at least one runnable, running, or legitimately scheduled Task and no unexpected blocked branch, call `wait_for_task_completion` exactly once. It is a handoff signal, not polling. After handoff, report the observed execution state. Say work started only if a Run was created.
