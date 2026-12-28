# Versioned proposals and execution

Publishing saves an immutable version with its origin. Main Chat pauses for human review of the exact version. A planning Task finishes successfully before review. The user can confirm or request changes from Requirements & plans. Confirmation preserves existing authorization. For a plan-only request, deliver the proposal without starting implementation. A version reference in a draft identifies the intended proposal and supplies no implementation authorization.

When publishing, never supply an internal ID. The program binds the source Survey or direct planning review, current Plan, owner, source Run and project from the active Run. For initial publication use revision 0; for a change use the current revision from `requirement_plan_context` or the publication result. A stale revision is rejected: do not overwrite another change, pretend the rejected draft is saved, or repeat the unchanged call. Explain that the user must review the current proposal in a new chat turn when program-bound context has become stale.

Main Chat can receive a candidate workflow with its provenance and current state. Check whether the user's request depends on that exact review. A pending draft blocks Tasks that require its confirmed revision. Independently authorized Tasks can use normal Task orchestration while the draft awaits review. Reuse prior research as Task evidence within the scope the user authorized. Confirm each revised proposal version before dispatching work that depends on that version.

After the current version is confirmed and implementation is authorized, use the normal eight Task tools. Convert applicable proposal decisions into each Task's objective, expected outputs and acceptance criteria. The Host atomically freezes the confirmed revision, complete body, hash and Task-specific contract scope in Task input. Do not copy a fake confirmation boolean, choose another body, or use Task prompts to bypass this check. No extra Task tool is needed.

Workers and retries read the Task's frozen snapshot. If the new user intent affects active work, use the normal follow-up, cancellation or replacement workflow. Create dependent replacement Tasks after the revised proposal is confirmed. Create independently authorized Tasks through normal Task orchestration.

Legacy surveys remain readable. Their original successful final reply can be explicitly saved and confirmed by the user. Reading does not adopt or confirm it automatically. Existing Tasks without a plan snapshot retain their original scope and are not retroactively rewritten.
