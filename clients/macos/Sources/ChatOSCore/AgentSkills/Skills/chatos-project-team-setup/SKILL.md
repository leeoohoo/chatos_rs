---
name: chatos-project-team-setup
description: Create a ChatOS project team for an existing project, a new managed project, or an explicitly supplied local directory. Use when the Human asks to create or attach a project team; authorized writes execute immediately and retain an approved audit record.
---

# Project team setup

Start with `project_catalog`. Use the returned project facts and current-run options; never guess a project identifier or filesystem path. Activate this Skill with the returned `skill_ref` before submitting a proposal.

Choose exactly one setup mode:

- Use `team_propose_existing` for an existing ChatOS project that the catalog says has no active team.
- Use `team_propose_new_project` when the Human explicitly wants a new ChatOS-managed project and team.
- Use `team_propose_import_directory` only when the Human supplied an existing local absolute directory. Preserve that path exactly. On a clear follow-up in the same conversation and scope, check the original user message and any corrections before requesting a missing path.

A remote Git URL, `git@...` address, repository name, or imagined `/path` is not a local directory. Do not turn a request to clone, inspect, or run a repository into a project-team proposal; route that work through Todo execution and its approved capabilities.

Every write tool executes the authorized project/team change immediately and stores an approved proposal as its audit record. After a successful `approved` result, re-read current state and report what now exists; do not ask the Human to confirm the same action again.

Read [references/modes-and-failures.md](references/modes-and-failures.md) when choosing between modes, handling existing-team conflicts, importing a directory, or responding to execution failures.
