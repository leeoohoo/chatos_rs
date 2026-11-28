# Plan Loop

Plan Loop is a persistent ChatOS workflow plugin for macOS. It routes simple
read-only project investigations to one constrained evidence Task, requires a
requirement-aware planning Task before mutable execution work, binds execution
Tasks to the confirmed plan, and recovers technical blockers autonomously.

## Included components

- `plan-loop`: plan-first orchestration instructions.
- `plan-loop-planner`: planning-task research and plan publication.
- `plan-loop-recovery`: blocker recovery and focused replanning.
- Native ChatOS session and prompt hooks that keep the workflow active while
  the plugin is enabled. A separate Codex Hook manifest is included only for
  Codex-compatible installation.

Version `0.1.6` supports macOS. Windows support is intentionally deferred.
