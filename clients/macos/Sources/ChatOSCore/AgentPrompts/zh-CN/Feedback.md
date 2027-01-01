# Feedback.Content

消息未发送。提供非空 content 或仅传非空 document_refs。无需发言时继续执行，工作已安排完则单独调用 agent_cycle_complete。

# Feedback.Target

reply_to_message_ref、target_agent_ref 和 team_ref 最多只能提供一个。回复未读、主动私聊和主动发团队消息是同一发送工具的三种目标，不是三套运行入口。

# Feedback.Closed

这次 Agent 通讯周期已经结束或被替换，不能继续发送。请等待下一次唤醒或由客户端重试该周期。

# Feedback.MessageRef

回复消息引用无效或已经过期，请重新读取本轮消息。

# Feedback.AgentRef

目标 Agent 引用无效、已停用或指向当前 Agent，请重新读取账户 Agent 列表。

# Feedback.AgentGone

目标 Agent 已不存在或停用，请重新读取账户 Agent 列表。

# Feedback.TeamRef

团队引用无效或已经过期，请重新读取账户团队列表。

# Feedback.Trigger

唤醒消息已经不可用，请重新读取全部未读后再回复。

# Feedback.NoAccess

当前 Agent 无权向这条消息所属会话发送。请继续处理其他未读和任务，不要把路由失败升级为整轮阻塞。

# Feedback.MentionRef

被 @ 的 Agent 引用无效或已经过期，请重新读取成员列表。

# Feedback.MemberChanged

发送期间目标会话的成员关系发生变化。本轮 Agent 仍可继续处理其他未读和任务；不要把这次发送失败升级成整轮阻塞。

# Feedback.GroupMention

被 @ 的 Agent 不属于本群，请去掉该 @。

# Feedback.Mention

被 @ 的 Agent 不属于目标会话，请去掉该 @。主动私聊可用 target_agent_ref，发往所属团队可用 team_ref。媒体附件仅限来源会话。

# Feedback.MessageLength

消息正文超过 {{limit}} 字符。请保留结论、风险和下一步，把详细内容写入 Markdown 文档后附加发送。

# Feedback.PendingAssets

仍有执行者提交的共享资产建议待审核。请先应用到团队资产，或给出事实理由明确拒绝。

# Feedback.ReadyTasks

当前 Agent 仍有可独立启动的 ready 任务。请先调用 todo_start_next，再结束本轮通讯处理。

# Feedback.ReadInbox

本轮尚未读取待处理消息。请先调用 {{inbox_tool}}。

# Feedback.AttachmentCount

每条消息最多可附加 {{limit}} 个附件，请减少数量再发送。

# Feedback.DuplicateRef

document_refs 不能包含重复引用。

# Feedback.AttachmentSize

单条消息附件合计不能超过 {{limit}} MiB，请分条发送。

# Feedback.AttachmentRef

请核对附件引用、当前会话和使用状态。媒体和项目原稿只能发送到来源会话，过期或已用的引用需要重新创建。

# Feedback.AttachmentChanged

本地附件草稿的大小或哈希已经变化，请重新创建附件。

# Feedback.CallID

同一工具调用 ID 不能用于不同的发送参数。

# Feedback.DocumentSource

请仅使用本轮可用的项目文件引用或 Markdown 正文其中一项。

# Feedback.DocumentVersion

原文件版本、权限或引用已变化。请用 read_file_range 重新核实交付物。

# Feedback.DocumentRead

无法读取原文件，请用 read_file_range 在当前选定项目中核实文件。

# Feedback.DocumentName

文档名称不能为空；客户端会自动清洗路径字符并补充 .md 后缀。

# Feedback.DocumentTitle

文档标题必须是 1～512 个字符，且不能包含控制字符或首尾空白。

# Feedback.DocumentEmpty

Markdown 文档不能为空。

# Feedback.DocumentAttach

请在下一次发送消息时通过 document_refs 附加该文档。

# Feedback.DocumentSize

单个文档超过 {{limit}} 字节，请拆分为少量有意义的 Markdown 文档。

# Feedback.DocumentCount

当前 Run 已达到最多 {{limit}} 个文档。

# Feedback.DocumentTotal

当前 Run 创建的文档总量超过 {{limit}} 字节。

# Feedback.DocumentDraft

客户端无法安全保存本地文档草稿。

# Feedback.ReadRef

已读消息引用无效或已经过期，请重新读取当前会话未读。

# Feedback.PrivateNotes

私人记事本内容仅限本次私聊。请在当前会话直接回复，不选择其他目标。

# Feedback.RequiredTool

当前先完成待办调度，请调用 {{tool}}。

# Feedback.SkillScope

只能打开目录中属于该能力的工具。
