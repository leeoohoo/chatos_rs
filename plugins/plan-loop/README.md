# Plan Loop

Plan Loop is a persistent ChatOS workflow plugin for macOS. It routes simple
read-only project investigations to one constrained evidence Task. Its guidance
helps the agent choose direct execution for clearly authorized requests or
planning when a proposal or a consequential decision is needed. When execution
follows a confirmed plan, it uses that exact version.

## Included components

- `plan-loop`: planning and execution guidance.
- `plan-loop-planner`: planning-task research and plan publication.
- `plan-loop-recovery`: blocker recovery and focused replanning.
- Native ChatOS session and prompt hooks that keep the workflow active while
  the plugin is enabled. A separate Codex Hook manifest is included only for
  Codex-compatible installation.

Version `0.1.7` supports macOS. Windows support is intentionally deferred.
