# Graph patterns and dependencies

- `prerequisite_refs` is blocking. Use it only when a downstream Task needs an upstream artifact, decision, schema, or verified fact.
- `context_refs` is non-blocking metadata. It neither delays scheduling nor guarantees another Task's result is available.
- `prerequisite_task_ids` links to already persisted Tasks in the allowed scope.

Useful patterns are parallel specialists then synthesis; investigation then action; shared contract then parallel implementations; and implementation followed by independent review. Do not encode chronology as dependency: if two Tasks can start from the original request, leave them independent.

## Check possible shared-file writes before parallelizing

Independence of goals is not independence of mutations. Compare the files each Task may change, not just its title, role or declared primary output. When two Tasks may modify the same file, prefer a real sequential prerequisite. Two edits to different functions, paragraphs, cells or layers of the same file still share one write target. Do not invent disjoint `owned_paths` while actual commands/plugins can touch both ranges.

Include indirect writes: formatters, code generators, dependency installs/lockfiles, migrations, generated indexes, shared registries, design source files, document/deck workbooks and exported artifacts. If overlapping edits are tightly coupled, one Task should own the write; other Tasks may return read-only findings or proposals for that owner to integrate. If the second writer needs the first change, make that prerequisite explicit rather than relying on a runtime lock to choose the correct order.

When write scope is unknown, first inspect/establish ownership or serialize potentially conflicting writers. Read/read tasks may remain independent. A reader/reviewer that must assess a writer's finished version must depend on it; don't review a moving version as if it were the accepted result. Keep clearly disjoint work independent—do not serialize an entire project just because unrelated paths exist. Runtime overlap rejection/locks are a final safety net, not a substitute for this planning decision.

Give concurrent writers narrow, disjoint `owned_paths`, including known files or directories written indirectly by Plugins. Graph creation rejects unordered `CodeMaintainerWrite` Tasks when one path equals or contains another; an empty CodeMaintainerWrite list claims the whole project. The scheduler holds path locks while a Task has an active Run, so overlapping writers from other graphs in the same project or non-project conversation wait while unrelated readers and disjoint writers can proceed. Lock comparison conservatively includes case and Unicode normalization aliases. The native editor freezes the declared range into each Task edit session and rejects writes outside its exact paths or descendants, including ancestor deletion and symbolic-link parents. `TerminalController` and External MCP execution take the entire-project runtime lock. Plugin-only Tasks instead take a per-Plugin runtime lock plus their declared paths: different Plugins with disjoint outputs may execute in parallel, while Tasks using the same Plugin or the same declared file remain serialized. If a Plugin's mutation scope is uncertain, inspect first or add a prerequisite rather than pretending it is independent. Completion, cancellation, and expired-claim reconciliation release locks. Paths must be normalized and project-relative, using `/` without empty, `.` or `..` components. If two Tasks must edit the same source of truth or use potentially unbounded capabilities in a required order, serialize them with a prerequisite or give one ownership while the other returns a proposal or review.

## Progress and final delivery

Each Task writes its full final response to the source conversation with its own Task and Run identity. The notification policy controls status updates and graph summaries. The default `progress_summary` shows a short progress message at the first actual claim and updates it when the Run ends. `graph_summary` omits start messages, and `milestones` emphasizes marked progress. A retry has its own Run identity. Repeated writeback of the same Run updates the same message.

Add a synthesis Task when the user needs one combined deliverable. Declare prerequisites only for the specific upstream results the synthesis needs. Every upstream Task delivers its own response as it finishes.

Use stable `client_ref` values such as `api-contract`, `mac-implementation`, and `integration-qa`. Put original shared inputs in every Task that needs them. When a downstream Task needs an upstream result, use a prerequisite and state what it consumes. Remove unnecessary transitive edges.
