# Feedback.Content

Nothing sent. Provide nonblank content or omit it and supply nonempty document_refs. If there is nothing to say, continue working or call agent_cycle_complete alone when done.

# Feedback.Target

Choose at most one of reply_to_message_ref, target_agent_ref or team_ref to reply, contact an Agent or post to a team.

# Feedback.Closed

This communication cycle ended or was replaced. Wait for the next wakeup or a client retry.

# Feedback.MessageRef

The reply reference is invalid or expired. Read the current inbox again.

# Feedback.AgentRef

The target Agent reference is invalid, inactive or points to yourself. Refresh the Agent list.

# Feedback.AgentGone

The Agent no longer exists or is inactive. Refresh the Agent list.

# Feedback.TeamRef

The team reference is invalid or expired. Refresh the team list.

# Feedback.Trigger

The wake message is no longer available. Refresh the inbox before replying.

# Feedback.NoAccess

You cannot send to this conversation. Continue other messages and tasks. This routing failure does not block the entire cycle.

# Feedback.MentionRef

The mention reference is invalid or expired. Refresh the member list.

# Feedback.MemberChanged

Membership changed during the send. Continue with other messages and tasks in this cycle.

# Feedback.GroupMention

Remove the mention. This Agent is not a member of this group.

# Feedback.Mention

Remove the mention. This Agent is not in the target conversation. For a direct message use target_agent_ref, or use team_ref for a team. Media is restricted to the original conversation.

# Feedback.MessageLength

Message exceeds {{limit}} characters. Keep the conclusion, risks and next step. Attach details in a Markdown document.

# Feedback.PendingAssets

Review outstanding asset suggestions. Apply each to team assets or reject it with a factual reason.

# Feedback.ReadyTasks

Independently ready work remains. Call todo_start_next before completing the communication cycle.

# Feedback.ReadInbox

The inbox has not been read this cycle. Call {{inbox_tool}} first.

# Feedback.AttachmentCount

Attach at most {{limit}} items per message. Reduce the number and retry.

# Feedback.DuplicateRef

Remove duplicate references from document_refs.

# Feedback.AttachmentSize

Attachments exceed {{limit}} MiB for this message. Send them in separate messages.

# Feedback.AttachmentRef

Check the reference, current conversation and usage. Media and original project files must stay in their source conversation. Recreate expired or used references.

# Feedback.AttachmentChanged

The draft size or hash changed. Recreate the attachment.

# Feedback.CallID

Do not reuse a call ID with different send parameters.

# Feedback.DocumentSource

Choose either an available project file reference or Markdown content.

# Feedback.DocumentVersion

The original file, permission or reference changed. Verify the deliverable with read_file_range.

# Feedback.DocumentRead

Cannot read the original file. Check it in the selected project with read_file_range.

# Feedback.DocumentName

Enter a document name. The client sanitizes path characters and adds the .md suffix.

# Feedback.DocumentTitle

Use a 1–512 character title with no control characters or surrounding whitespace.

# Feedback.DocumentEmpty

Markdown content cannot be empty.

# Feedback.DocumentAttach

Attach the document via document_refs on the next send.

# Feedback.DocumentSize

Document exceeds {{limit}} bytes. Split it into a few meaningful Markdown documents.

# Feedback.DocumentCount

This run has reached the limit of {{limit}} documents.

# Feedback.DocumentTotal

Documents exceed the total of {{limit}} bytes for this run.

# Feedback.DocumentDraft

The client could not safely save the document draft.

# Feedback.ReadRef

The read reference expired or is invalid. Refresh this conversation’s unread messages.

# Feedback.PrivateNotes

Private Notepad data is limited to this chat. Reply without selecting another target.

# Feedback.RequiredTool

Call {{tool}} to finish scheduling tasks first.

# Feedback.SkillScope

Only open tools listed for this capability in the directory.
