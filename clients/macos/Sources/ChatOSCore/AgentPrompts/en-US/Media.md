# Media.Source

Self-contained HTML, SVG or Mermaid source without Markdown fences. Use inline styles, scripts and data: resources only.

# Media.ImageRef

Prefer the original screenshot from chat_image_refs in this run. Check text clarity and fully opened panels before sending. Recapture if text overlaps or a loading overlay obscures it.

# Media.Path

Relative path in a selected project or, if none is selected, the current direct chat workspace. Supports PNG, JPEG, WebP, GIF, MP4, MOV, HTML, SVG and MMD.

# Media.ProjectSlot

For multiple selected projects use the 1-based position of the project containing this file.

# Media.Create

Proactively show a visual when it clarifies the answer. Use screenshots for UI, SVG for layout, Mermaid for flows, offline HTML for interaction or video for motion. Supply exactly one of {{inputs}}. Do not send binary data or external URLs. Pass the returned document_ref in chat_send_message.document_refs. All attachments together may total up to {{limit}} MiB per message.

# Media.SingleInput

Supply exactly one media source. Only path accepts project_slot.

# Media.ImageFile

For an image or video, use a permitted relative file path if available. For screenshots you can use a plugin image_ref.

# Media.FileError

Cannot read this file. Check the project, relative path and permissions. Use a regular file within scope up to {{limit}} MiB.

# Media.ImageExpired

The screenshot reference expired or the format is invalid. Capture a new screenshot.

# Media.InvalidFormat

Content, format or file extension do not match. Supply complete self-contained HTML or Mermaid source without code fences.

# Media.TooLarge

The limit for this attachment format is {{limit}} bytes.

# Media.Filename

Provide a valid attachment name.

# Media.Attach

Include this reference in chat_send_message.document_refs in this run. Only send it to the current conversation.

# Media.CountLimit

The attachment count limit for this run has been reached.

# Media.RunLimit

The total media size limit for this run has been reached.

# Media.DraftError

Could not save the media draft.
