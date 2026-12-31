---
name: chatos-terminal-command-execution
description: Start commands in a bound ChatOS workspace safely and choose foreground versus background execution. Use for builds, tests, package commands, diagnostics, and other shell work; not for observing or controlling an already-started process.
---

# Terminal command execution

Before `execute_command`, identify the intended result, workspace-relative working directory, expected duration, side effects, and observable success signal.

Use the optional `purpose` argument for a concise, user-facing explanation of why the command is needed and what result it should produce. Do not copy the shell command into `purpose`, use vague text such as “run a command”, or hide material side effects.

- Use foreground execution when the command should finish within the requested timeout and its final exit status is needed immediately.
- Use `background=true` for servers, watchers, interactive programs, and work whose normal duration could exceed the foreground timeout. Preserve the returned `terminal_id` and continue with the observation Skill.
- For a local service that must outlive an Agent task, use background=true with service_name when the tool offers it. Run the server in the foreground, redirect logs into the project if needed and verify readiness. Managed services have no interactive stdin. Ordinary background commands are temporary.
- Set a custom timeout only from evidence about expected runtime. A timeout is not proof that the underlying task failed; inspect the returned status and logs before deciding whether to retry.
- Quote or encode dynamic arguments as data. Never interpolate untrusted text into shell syntax without validating it.
- Do not hide failure with unconditional success operators. Report the actual command, scope, exit status, and the output that supports the conclusion.
- Do not rerun a side-effecting or expensive command merely because output was delayed. First determine whether the earlier process is still running or completed.

For a generated script that makes significant changes in a batch, give planning, mutation, and verification independently callable entry points. Persist the pre-change evidence needed for verification before mutating. Record each durable batch with its actual changes, and report progress at meaningful boundaries. On recovery, reconcile any incomplete batch and continue at the unfinished stage. If evidence needed to verify an earlier state is unavailable, report the verified facts and the remaining uncertainty.

Read [references/scenarios.md](references/scenarios.md) when choosing a mode for a long-running, interactive, retry-sensitive, or ambiguous command.
