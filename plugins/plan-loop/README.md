# Plan Loop

Plan Loop guides the agent to execute clear, authorized requests, check existing
work, or prepare a proposal when the request calls for one. Independent work can
continue while a draft awaits approval. When the user authorizes execution from
a saved plan, the Host provides the confirmed revision.

## Included components

- `plan-loop`: planning and execution guidance.
- `plan-loop-planner`: planning-task research and plan publication.
- `plan-loop-recovery`: blocker recovery and focused replanning.
- Native ChatOS session and prompt hooks that keep the workflow active while
  the plugin is enabled. A separate Codex Hook manifest is included only for
  Codex-compatible installation.

Version `0.1.8` supports macOS.
