# Tool.agent_workspace_snapshot

Inspect active Agents and teams. team_scope selects joined_teams, joined_and_created_teams, selected_projects or account. Check is_current_agent_member for membership. Use conversation_ref for history, team_ref for invitations and project_ref for surveys. For direct contact pass agent_ref as chat_send_message.target_agent_ref. Use only references returned in this run, never internal IDs.

# Tool.chat_read_all_unread

Read unread messages across this Agent’s conversations at startup or retry. Check the latest chatos-runtime-state after each tool. Refresh on new messages or unavailable status. Repeated reads page past returned messages. Only agent_cycle_complete commits the read boundary. Decide whether to reply, ignore or schedule work. To reply, pass message_ref as chat_send_message.reply_to_message_ref.

# Tool.chat_read_attachment

Read an attachment using message_ref and attachment_ref from this run. Supports plain text, DOC and DOCX, plus XLSX, PPTX and PDF when the Document plugin is available in direct chat. Pass next_offset as offset to continue. extraction_truncated=true means only part of the document was extracted. image_attached=true confirms a historical image is attached.

# Tool.chat_document_create

Create a UTF-8 Markdown draft in this run. The client sanitizes the filename, computes size and SHA-256, and returns a temporary document_ref. Include it in document_refs on the next send in this run.

# Tool.agent_propose_member

Create an Agent using existing staffing permission and retain the approval record. In a direct chat create an independent Agent, in a team also add it to that team. The client supplies the model configuration. Omit thinking_level to inherit the current Agent’s level.

# Tool.agent_propose_existing_member

Use staffing permission to add an existing Agent to the specified team and retain the approval record. Get team_ref and agent_ref from agent_workspace_snapshot in this run. One Agent can belong to several teams. Never guess IDs.

# Tool.agent_propose_member_removal

Use staffing permission to remove one Agent from this team. Give a factual reason and optional handoff plan. This keeps the reusable profile. Transfer management before removing the project manager.

# Tool.agent_delete

Use staffing permission to permanently delete another Agent. Pass agent_ref from agent_workspace_snapshot as target_agent_ref. Stops runs and heartbeats, removes memberships and archives direct chats. History and audit records remain. Cannot delete yourself. Repeating a successful deletion is safe.

# Tool.chat_send_message

Provide nonblank content or nonempty document_refs. Skip this tool when there is nothing to say.
Send text or attachments. Use chat_media_create for images, SVG, HTML, Mermaid or video. Put the returned document_ref in document_refs. With attachments, content is optional. Omit the target to reply to the trigger. Otherwise choose one of reply_to_message_ref (message_ref), target_agent_ref (agent_ref) or team_ref. Never supply conversation_ref. Sending does not end the cycle. Finish this turn with agent_cycle_complete alone.

# Tool.chat_heartbeat_complete

For periodic checks only. After inspecting unread messages and tasks, finish quietly if no action or report is needed.

# Tool.agent_cycle_complete

Finish a message, periodic check or Todo update cycle after necessary replies and task adjustments. Confirm work is running, todo_start_next was called, or no ready task remains. This sends no chat message.

# Tool.todo_list

Inspect shared team tasks, owners, sources, dependencies and assignments. Pass the source message_ref as chat_send_message.reply_to_message_ref or contact the manager using agent_ref as target_agent_ref. Only the designated manager edits tasks. Completed and cancelled tasks are hidden by default.

# Tool.todo_schedule_state

Inspect this Agent’s running tasks and highest-priority ready task with satisfied prerequisites. Check before finishing a cycle. Internal IDs stay private.

# Tool.todo_start_next

Atomically start your highest-priority ready task with a free team executor. Different teams may run in parallel. Returns executor_busy for occupied teams or no_ready_todo when none is ready. The scheduler chooses the task and enforces priorities and dependencies.

# Tool.todo_execution_options

Only the project manager can inspect managed teams, assignable members, built-in capabilities and temporary plugin references. For a task, assignment or remote Git repository request, inspect options here before todo_add. Do not use team_propose_* for those requests. Internal IDs stay private.

# Tool.todo_dependency_options

Managers can list possible prerequisite Todo references in a team before creating or updating dependencies. Dependencies must be within one team. Self-links, duplicates and cycles are rejected.

# Tool.todo_add

Managers create a team Todo for assigned work, including cloning, inspecting or running a remote Git repository. Preserve repository URLs in objective, scope or detail and choose terminal for commands. Explicit surveys or unresolved material business choices require a separate requirement_survey_write Todo in the formal survey center. Do not simulate surveys or create a project or team for a repository URL. Title and detail supply default goals and scope. Include outputs, constraints and dependencies as needed. Each owner must be able to finish with the selected capabilities. Split work with different owners into dependent tasks. Use team_ref, assignee_ref and plugin_ref from todo_execution_options. Omitting the assignee assigns yourself. Omit sources for a read user request in this group, otherwise use inbox message_ref values.

# Tool.todo_update

Managers edit task details, priority and prerequisites, revise tool plans for pending or blocked work and resume with pending, or cancel obsolete tasks. Omitted fields stay unchanged. Arrays replace in full. Use plugin references from todo_execution_options. Only a human may retry uncertain writes or billing in needsReview. Respect human_retry_required. Owners manage their own execution with todo_progress_append, todo_block and todo_complete.

# Tool.todo_reorder

Managers set explicit priority order for unfinished tasks on a single team board. Earlier entries take priority. Dependencies still apply.

# Tool.todo_read_progress

Read execution milestones, actions, results and blockers using a temporary todo_ref from todo_list.

# Tool.team_asset_list

List shared team assets and temporary asset_ref values. Executors can only inspect their bound team. In direct chat obtain team_ref from agent_workspace_snapshot.

# Tool.team_asset_get

Read the Markdown revision identified by asset_ref from team_asset_list. List again after updates. Never guess an asset ID.

# Tool.team_asset_create

Only the designated manager may create a shared asset. Check team_asset_list for duplicates first and obtain team_ref from agent_workspace_snapshot. Supply only team_ref, category, title and markdown. Never provide asset_ref, new, create or revision. Works with an empty catalog and returns asset_ref and revision. Base content on real user messages, team goals, Todos and verified results. Avoid empty templates.

# Tool.team_asset_update

Only the designated manager may update an existing shared asset. List current references using team_asset_list and read the asset with team_asset_get. Submit the complete merged result using asset_ref, category, title and markdown. The reference binds the revision. Omit team_ref and expected_revision. If stale, list and read again. Use team_asset_create for new assets.

# Tool.team_asset_archive

Only the designated manager may archive a shared asset using a current asset_ref from team_asset_list. Revision checks protect concurrent changes.

# Tool.team_asset_review_list

Managers list pending suggestions from executors. Omit team_ref for all managed teams. Apply each suggestion or reject with a factual reason.

# Tool.team_asset_review_resolve

Managers resolve one suggestion. For applied, first create or update the asset and supply the returned asset_ref. For rejected, supply a specific reason. Resolution is final.

# Tool.project_dashboard_get

Read the project overview, milestones, issues and live Todo state. In team chat you may omit team_ref. In direct chat get it from agent_workspace_snapshot. Managers must inspect these facts before updating the dashboard.

# Tool.project_dashboard_update

Only the designated manager may update the dashboard. First read project_dashboard_get, then supply the current revision as expected_revision except on initial creation. Use only this run’s todo_ref values. Write 2–4 plain-language sentences covering progress, impact, risks and decisions. Keep IDs, hashes, paths, commands, logs and test evidence in tasks or shared assets. Include up to five single-action next_steps. Base progress and health on actual tasks, runs, surveys and verified results. Managers coordinate routine blockers. Only create human issues when a person must act. Explain attempts, impact, deadline, options, recommendation and the specific request.

# Tool.agent_skill_activate

Activate a listed product Skill for this run and inspect its instructions and references. Use the supplied skill_ref. Activation does not grant permissions.

# Tool.agent_skill_read_resource

Read an activated Skill reference with character pagination when needed for the current decision.

# Tool.todo_get_context

Todo executor only. Read the bound task, capabilities and source. If survey read is authorized, includes the bound survey status, revision, questions and official entry point. Takes no IDs.

# Tool.todo_progress_append

Todo executor only. The owner records milestones, actions, observations and next steps for the communication layer. No manager role is required.

# Tool.todo_complete

Complete this Todo with actual results. Explain any handoff. Suggest durable team knowledge in asset_update_suggestions.

# Tool.todo_block

Save a concrete blocker and attempts when unable to continue. For tool errors, try authorized alternatives first.

# Field.TodoCapabilities

Tasks include terminal access. Choose project_write for project changes and requirement_survey_write for a formal survey.

# Field.DashboardSummary

Write 2–4 plain-language sentences without internal state values, IDs, hashes, paths or technical logs.

# Field.DashboardAction

One actionable step in plain language.

# Tool.progressiveInbox

Page through this run’s inbox. wake_context includes the trigger, recent scoped messages and quoted excerpts with original senders and times. Stop paging when has_more is false. Only read again on a new inbox signal.

# Tool.progressiveActivate

Open a Skill from the directory. Supply tool_names to expose the needed tools or omit it to read instructions only.

# Tool.groupMembers

List names and agent_ref values for mentioning members of this group.

# Tool.memberThinking

Omit to inherit the current Agent’s thinking level. Creation checks support against the actual model.

# Tool.memberProposal

Create each requested Agent once under existing staffing authorization. The client supplies the model configuration and retains the approval record. Omit thinking_level to inherit the current Agent’s level. After approval, check agent_workspace_snapshot before creating another member.

# Feedback.MemberCreated

Creation is complete. Do not create this Agent again. Check the roster with agent_workspace_snapshot before replying.

# Feedback.MemberAlreadyCreated

This request already created this Agent. The original profile is unchanged. Do not retry. Check the roster with agent_workspace_snapshot.

# Feedback.MemberCreationConflict

This creation conflicts with an earlier decision. Do not retry. Check agent_workspace_snapshot for the current members.

# Field.HistoryCursor

Use only next_cursor from the preceding page. Omit on the first page.

# Tool.groupInbox

Read this group message and recent history in the scope of the selected projects.

# Tool.messageComplete

End this turn without sending a message or stopping background tasks. Optional request_report records your assessment of the whole request.

# Tool.groupSend

Provide nonblank content or nonempty document_refs. Skip this tool when there is nothing to say.
Send in this group. By default reply to the trigger. Use chat_media_create and attach media via document_refs. Use reply_to_message_ref to quote a group message or mention_agent_refs to wake only the named members. Without mentions each other member is automatically woken at most once per discussion. Finish with agent_cycle_complete.

# Tool.groupHistory

source defaults to dialogue. Use user for original user messages, receipts for task updates or all for both. Keep source unchanged when paging.
Read this group’s history within the selected projects. Pass {} for the first page. Use query to search. Keep the same query and pass next_cursor as cursor to continue.

# Tool.historyRead

source defaults to dialogue. Use user for original user messages, receipts for task updates or all for both. Keep source unchanged when paging.
Read original messages, including unread ones. Pass {} for the current group’s first page or only conversation_ref from the workspace for another group. scope=accessible includes permitted direct chats. Omit query to read unfiltered history. Keep the query unchanged when paging and pass next_cursor as cursor. Never invent placeholders.

# Tool.projectFileRef

Attach the complete Markdown file returned by read_file_range during this run. Available only in this direct chat.

# Tool.projectDocument

Create a Markdown attachment. Use project_file_ref for an existing project file or markdown for a new draft. Supply exactly one. Attach it through chat_send_message.document_refs in this run.
