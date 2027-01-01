# Project.Read

Read a UTF-8 text file in the current local project.

# Project.Range

Read a range of text in the current project using 1-based line numbers.

# Project.List

List a project directory. An omitted, empty or dot path means the bound project root. Do not infer another root from the returned child names.

# Project.Search

Recursively search the current local project for literal text with the bundled ripgrep.

# Project.ReadAlias

Compatibility alias for read_file_raw or read_file_range.

# Project.SearchAlias

Compatibility alias for search_text. query maps to pattern.

# Project.Open

Only when the user explicitly asks to open, view or edit a project file, open it in the desktop pet file viewer. Supports text, code and images.

# Project.RemoteTarget

Use the saved connection name or host the user specified. For an explicit continuation of the same operation, reuse only the most recent unambiguous user-selected target in this chat and project scope. Follow any updated choice. Omit for local tasks.

# Project.Objective

Describe the desired outcome, explicit constraints, evidence and remaining work. Specify a method only when the user or project requires it.

# Project.Suggestion

Optional approach and previous attempts. The executor may choose a different method using available tools.

# Project.Capabilities

Terminal and selected project read access are included. Choose project_write explicitly for project changes.

# Project.TaskStart

Only pending, ready or running work from earlier messages in this chat and target project belongs in replaces or keep_task_refs. Omit blocked, ended and same-message tasks.
Create a background task and optionally replace earlier work. Delegate the requested outcome with its scope and delivery method. The background task reports automatically. When remaining work depends on the result, call agent_cycle_complete. Check existing work with {{get_task}}.

Tasks resumed by this message and verified independent project reads are kept automatically. For remaining potential conflicts, list retained references in keep_task_refs. Provide task_ref and version in replaces for work superseded by the latest instruction. Replacement cancels the old tasks and creates the new one atomically. Reuse the returned task_ref for the same work, even on result wakes. Title changes and explicit defaults refer to the same task. Dispatch a new task only for a distinct next step.

# Project.LocalTask

For commands and file operations use terminal with the goal, scope and full paths. A project is optional.

# Project.ReadTask

Project access is read-only for this request. Choose one selected project by number and use project_read.

# Project.BoundTask

For multiple projects, choose one target with the current project_slot. Other projects are excluded by default. Use project_read for file access and terminal for commands. Also select project_write for file changes, deployment and container state changes.

# Project.TaskGet

Inspect your tasks in this chat. With control_only, check status or cancel. Reselect the original project for results or retries. Use task_ref from the receipt for status, version and blockers. Omit it to list tasks newest first, including those with no progress yet. For the next page pass only next_before_task_ref as before_task_ref.

# Project.TaskCancel

Cancel a running, queued or blocked task in this chat when the current message explicitly requests it. Fetch its task_ref and latest version first. Cancellation stops scheduling and cannot undo issued commands.

# Project.TaskRetry

Verify authorization and side effects. Resume a retryable task with the latest task_ref and version and a new approach or missing information. Resume once per new request to continue. On a result wake only resume if requires_replan is also true and you have an untried concrete fix and retest plan. Never duplicate the task.

# Project.Markdown

Reading Markdown also returns project_file_ref for attaching the complete original through chat_document_create.

# Project.Slot

Use this turn’s project number for project_slot. If omitted, search and listing span the selection. File reads require one unambiguous project.

# Project.Option

Select one project using the options provided by the client for this run. Available choices are {{labels}}

# Project.Path

Use the exact existing local absolute directory supplied by the user, starting with /. Never supply a Git repository URL. No directory will be created, moved, copied or linked.

# Project.All

all active projects in this account

# Project.Selected

the selected active projects only, excluding unselected projects

# Project.Catalog

Inspect {{scope}}. Returns an exact count for this scope, display names, temporary team_propose_existing options and the required Skill directory. Requires permission to view projects and create groups. Internal IDs and paths stay private. Inspect before answering questions about counts, lists or missing teams.

# Project.Existing

With permission to view projects and create groups, immediately create a standalone group for an existing project from project_catalog. The user selects projects per message. Provide only project_option, team_name and team_goal. Omit project creation fields, absolute_path and URLs. An approved audit record is retained.

# Project.New

With permission to view projects and create groups, act immediately when the user explicitly requests a new ChatOS project and standalone group. ChatOS creates a directory in the default workspace. Supply only new project and team fields. Omit project_option, absolute_path and URLs. An approved audit record is retained.

# Project.Import

With permission to view projects and create groups, register the existing local absolute directory explicitly supplied by the user and create a standalone group. Use the exact absolute_path starting with /. For a clear continuation in this chat and scope you may reuse the unique path the user supplied. Never guess a path or invent /. GitHub/GitLab URLs, git@ and remote repository addresses are not local paths. The directory must be within the authorized workspace and cannot be a symlink. Do not create, move, copy or link directories. This takes effect immediately and retains the approved audit record.
