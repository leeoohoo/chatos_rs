# Tool.agent_workspace_snapshot

读取当前账户的活跃 Agent、团队和人员关系。team_scope 为 joined_teams 时仅列出自己加入的群，joined_and_created_teams 还包括本轮创建的群，selected_projects 时仅列出所选项目，account 时列出账户团队。is_current_agent_member 表示自己是否在群。读取群历史用 conversation_ref，邀请成员用 team_ref。需求调研可使用这里返回的 project_ref 绑定项目；主动联系另一个 Agent 时，把其 agent_ref 填入 chat_send_message 的 target_agent_ref，通讯层会自动创建或复用私聊并唤醒对方。项目真实 ID 不暴露给模型，所有引用仅在同一 Run 内有效。

# Tool.chat_read_all_unread

读取当前 Agent 账户在全部群聊和私聊中的未读消息。Agent 每次启动和重试都先调用本工具，不把触发群聊当作运行范围。每次工具返回后检查最新 chatos-runtime-state：inbox.has_new_messages 为 true 或状态 unavailable 时再次读取。同一轮内重复调用会继续分页，已返回消息不再重复，后到消息仍会置位。消息会在 agent_cycle_complete 成功时与通讯周期原子确认；中途崩溃或恢复会安全重读，不会丢消息。回复时只把 message_ref 填入 chat_send_message 的 reply_to_message_ref，通讯层自行定位原会话。消息不一定需要行动，请自行判断是否回复、忽略或加入 TodoList。

# Tool.chat_read_attachment

用本轮的 message_ref 和 attachment_ref 读取附件。支持纯文本及 DOC、DOCX，私聊有可用的 Document 插件时还可提取 XLSX、PPTX、PDF 的文字。用 next_offset 作为下次的 offset 续读。extraction_truncated=true 表示仅提取了部分正文。image_attached=true 表示已附上历史图片。

# Tool.chat_document_create

创建当前 Run 内的 UTF-8 Markdown 文档草稿。客户端清洗文件名、计算大小和 SHA-256，只返回临时 document_ref；创建后必须在同一 Run 的下一条发送消息中通过 document_refs 附加。

# Tool.agent_propose_member

使用已授予的人员管理权限直接创建新 Agent，同时保留已批准的审计记录，不再等待 Human 逐项确认。私聊中创建独立 Agent，团队会话中同时加入当前团队。模型配置由客户端继承并透传，AI 不填写模型 ID；thinking_level 省略时继承当前 Agent。

# Tool.agent_propose_existing_member

使用已授予的人员管理权限，直接把账户中已有 Agent 加入指定项目团队，同时保留已批准的审计记录。先调用 agent_workspace_snapshot，使用其中同一轮返回的 team_ref 和 agent_ref；真实 ID 由客户端解析，不得猜测。一个 Agent 可以加入多个团队。

# Tool.agent_propose_member_removal

使用已授予的人员管理权限，直接把一个 Agent 移出当前项目团队，同时保留已批准的审计记录。必须提供事实理由和可选交接计划；该工具不会删除可复用的 Agent profile。项目经理必须先完成显式交接才能被移出。

# Tool.agent_delete

使用已授予的人员管理权限，直接安全删除另一个已有 Agent。先调用 agent_workspace_snapshot，并把其中同一轮返回的 agent_ref 作为 target_agent_ref。删除会停止其运行和心跳、取消未完成任务、移出全部团队并归档私聊，但保留历史与审计记录；不能删除自己。重复删除同一 Agent 按成功处理。

# Tool.chat_send_message

必须提供非空正文或非空 document_refs。无需发言时跳过本工具。
发送文字或附件。用 chat_media_create 创建图片、SVG、网页、Mermaid 或视频，传回的 document_ref 放入 document_refs。附带文件时可省略 content。不让模型管理会话 ID。回复未读时只传 reply_to_message_ref，通讯层自动定位原会话；主动联系另一个 Agent 时只传 target_agent_ref，通讯层自动创建或复用私聊并唤醒目标 Agent；主动发团队消息时传 team_ref。三种目标最多选择一个；均不提供 conversation_ref。省略目标时回复本轮触发消息。发送不会结束通讯周期，完成本轮工作后单独调用 agent_cycle_complete。

# Tool.chat_heartbeat_complete

仅用于主动巡检：检查全部会话未读和任务后没有需要汇报或执行的事项时，安静完成本次巡检，不向聊天记录发送消息。

# Tool.agent_cycle_complete

结束一次消息、主动巡检或 Todo 状态唤醒的通讯周期。调用前必须完成必要回复和任务调整，并确认有执行中任务、已调用 todo_start_next，或当前没有 ready 任务。不会向聊天记录写入内部状态消息。

# Tool.todo_list

读取当前 Agent 所属项目团队的共享任务板，并标明团队、负责人、来源、依赖和是否分配给自己。回复可访问的来源消息时，把 source 的 message_ref 填入 chat_send_message 的 reply_to_message_ref；需要联系项目经理时，把其 agent_ref 填入 chat_send_message 的 target_agent_ref。普通成员只能查看；只有团队明确指定的项目经理可以修改。默认不返回已完成或已取消任务。

# Tool.todo_schedule_state

读取当前 Agent 的任务调度状态：是否已有执行中的 Todo，以及自己最高优先级且所有前置均已完成的 ready Todo。真实 ID 不会返回。每个通讯周期结束前应调用。

# Tool.todo_start_next

由当前 Agent 的通讯线程原子启动自己最高优先级且所属团队执行通道空闲的 ready Todo。不同团队的 executor 可以并行；同一团队已有 executor 且没有其他可并行 ready Todo 时返回 executor_busy，没有 ready Todo 时返回 no_ready_todo。模型不能指定 Todo ID，因此不能绕过优先级和前置校验。

# Tool.todo_execution_options

仅供项目经理读取自己管理的团队、可分配成员、基础能力和本机 Plugin 临时选项。Human 要求‘建立/创建任务’、‘找个人/分配成员’，或要求下载、克隆、查看、运行、分析 GitHub/GitLab 等远程仓库时，必须先调用本工具，再用 todo_add 创建团队 Todo；不要调用 team_propose_*。真实团队、项目、Agent 和 Plugin ID 不会返回。

# Tool.todo_dependency_options

仅供项目经理读取某个团队可作为前置任务的 Todo 临时引用。创建或更新依赖前调用；只能建立同团队依赖，客户端会拒绝自依赖、重复和环。

# Tool.todo_add

仅供项目经理在共享团队任务板创建 Todo。适用于 Human 要求建立任务、找成员执行，以及下载/克隆/查看/运行/分析远程 Git 仓库；仓库 URL 应原样写入 objective、scope 或 detail，需要 git clone 或命令行时在 builtin_capabilities 选择 terminal。Human 明确要求需求调研，或关键业务选择会改变范围或方向时，必须创建独立调研 Todo 并选择 requirement_survey_write，不得在群聊中模拟问卷或用普通 Markdown 冒充正式调研。此工具不创建 ChatOS 项目或团队，不得因正文出现‘项目’或 Git URL 而改用 team_propose_*。目标和范围默认沿用标题和详情，按需补充交付物、约束和依赖。每个 Todo 只能包含该负责人凭所选能力可以独立完成的职责；不同责任人的技术验证、项目协调、真人测试、调研、审批或部署必须拆成有依赖关系的任务，不能制造可预见的成员阻塞。team_ref、assignee_ref、plugin_ref 来自 todo_execution_options。不填负责人时由自己执行。已读取的本群用户委托可省略来源，其他来源使用收件箱返回的 message_ref；真实 ID 由客户端解析和校验。

# Tool.todo_update

仅供项目经理更新团队 Todo 的标题、说明、优先级、前置任务，可修订待执行或受阻任务的工具计划并用 pending 接续。未提供的字段保留，数组整项替换，插件引用来自 todo_execution_options。也可取消过时任务。若任务因写入或计费步骤结果不明而进入 needsReview，只有 Human 能在运行详情中点击“重试中断步骤”，本工具会明确返回 human_retry_required，Agent 不得改回 pending。这里管理的是任务结构和调度状态；负责人即使不是项目经理，仍在独立执行线程中通过 todo_progress_append、todo_block、todo_complete 记录过程并修改自己任务的执行状态。

# Tool.todo_reorder

仅供项目经理显式调整同一个团队任务板中未完成 Todo 的优先顺序。数组中靠前的任务优先；未完成前置任务仍不会被调度。

# Tool.todo_read_progress

通讯线程读取一个 Todo 执行线程持续写入的阶段、动作、结果或阻塞记录。使用 todo_list 返回的临时 todo_ref。

# Tool.team_asset_list

列出项目团队的共享资产目录，并返回本轮临时 asset_ref。Todo 执行线程固定读取当前任务所属团队；通讯线程在私聊中先用 agent_workspace_snapshot 获取 team_ref。

# Tool.team_asset_get

读取 team_asset_list 返回的某一版团队共享资产 Markdown。引用包含 revision，资产更新后必须重新列出，禁止猜测真实资产 ID。

# Tool.team_asset_create

仅供目标团队明确指定的项目经理首次创建一项共享资产。调用前先用 team_asset_list 确认没有同类资产，并用 agent_workspace_snapshot 取得本轮 team_ref。创建时只提供 team_ref、category、title、markdown；绝对不要提供 asset_ref、new、create 或 revision。适用于空资产目录，也适用于新增另一项独立资产。成功后返回当前 Run 的 asset_ref 和 revision。项目概览与当前进度只能依据真实 Human 消息、团队目标、Todo 和已核验结果创建，不得写空模板或臆测。

# Tool.team_asset_update

仅供目标团队明确指定的项目经理更新已有共享资产。必须先调用 team_asset_list 取得当前 Run 的 asset_ref，并用 team_asset_get 读取现有正文后再提交完整合并结果。只提供 asset_ref、category、title、markdown；不要提供 team_ref 或 expected_revision，工具会从 asset_ref 中读取并校验当前 revision。若引用过期，重新 list/get 后再更新。此工具不能用于空目录首次创建；没有可用 asset_ref 时改用 team_asset_create。

# Tool.team_asset_archive

仅供团队明确指定的项目经理归档共享资产。只能使用 team_asset_list 返回的当前 asset_ref，客户端按 revision 防止覆盖并发修改。

# Tool.team_asset_review_list

仅供项目经理列出执行者提交的待审核共享资产建议。可指定 team_ref；省略时列出当前项目经理负责的所有团队。每条建议必须应用到共享资产，或给出事实理由明确拒绝。

# Tool.team_asset_review_resolve

仅供项目经理处理一条共享资产建议。applied 时必须先用 team_asset_create/update 写入，再传成功返回的当前 asset_ref；rejected 时必须传具体 reason。处理后不可撤回。

# Tool.project_dashboard_get

读取项目总览、里程碑、项目经理登记的问题，以及团队 Todo 的实时状态。通讯线程在团队群可省略 team_ref；私聊中先用 agent_workspace_snapshot 取得 team_ref。返回的事实由程序生成，项目经理更新看板前必须先调用本工具。

# Tool.project_dashboard_update

仅供目标团队明确指定的项目经理更新结构化项目总览。必须先调用 project_dashboard_get，并把当前 revision 作为 expected_revision；首次创建时省略 expected_revision。Todo 只能使用同一轮返回的 todo_ref。summary 是给普通用户看的 2—4 句项目结论，只写进展、影响、风险和需要关注的决定；禁止堆砌内部状态值、ID、提交哈希、文件路径、表字段、命令、测试清单或证据流水账，技术证据留在 Todo、Run 或共享资产。next_steps 最多 5 条，每条只写一个可执行动作。进度和健康判断必须基于真实任务、Run、调研或 Human 消息，不得用总结文字冒充已验收交付。普通 blocked Todo 由项目经理协调，不能自动登记为 Human issue；Human issue 必须说明为何只能由 Human 处理、已尝试动作、影响与期限、可选方案、推荐方案和一个明确请求。

# Tool.agent_skill_activate

激活本轮产品工具目录中列出的 Skill，返回主说明和参考目录。只能使用当次返回的 skill_ref，激活不会扩大权限。

# Tool.agent_skill_read_resource

分页读取已激活产品 Skill 的一项参考资料，只在当前决策需要时读取。

# Tool.todo_get_context

仅用于 Todo 执行线程：读取当前任务、授权和来源。已授权需求调研读取时，返回绑定问卷的状态、版本、题目与正式入口。不接受 ID 参数。

# Tool.todo_progress_append

仅用于 Todo 执行线程：当前任务负责人记录阶段、已执行动作、观察结果和下一步，使通讯线程可以随时查看进度；不要求负责人是项目经理。

# Tool.todo_complete

完成当前 Todo 并保存实际交付结果。需要其他角色接手时说明交接事项。可在 asset_update_suggestions 中提交值得保留的项目知识。

# Tool.todo_block

当前任务确实无法继续时保存具体原因和已尝试的方法。工具报错时先尝试授权范围内的其他方法。

# Field.TodoCapabilities

执行任务自带终端。修改项目选择 project_write，正式需求调研选择 requirement_survey_write。

# Field.DashboardSummary

执行任务自带终端。修改项目选择 project_write，正式需求调研选择 requirement_survey_write。

# Field.DashboardAction

面向普通用户的2—4句项目结论，不含内部状态值、ID、哈希、路径或技术证据流水账

# Tool.progressiveInbox

分页读取本轮待处理收件箱。wake_context 返回触发消息及当前会话范围内的近期历史和引用摘录；历史正文按原发送者和时间提供。has_more 为假后停止翻页。有新消息提示时再读。

# Tool.progressiveActivate

打开能力目录中指定的 Skill。提供 tool_names 来展开本次需要的工具。省略时读取 Skill 说明。

# Tool.groupMembers

查看本群成员姓名和用于 @ 的 agent_ref。

# Tool.memberThinking

省略时继承当前 Agent 的思考等级；创建时会按实际模型能力重新校验。

# Tool.memberProposal

使用已授予的人员管理权限直接创建新 Agent，每位成员只创建一次，保留已批准的审计记录，无需逐项确认。客户端提供模型配置，省略 thinking_level 时继承当前 Agent 的思考等级。成功后先用 agent_workspace_snapshot 核对，再创建其他成员。

# Feedback.MemberCreated

已创建该 Agent，请勿重复创建。回复前请用 agent_workspace_snapshot 核对人员名单。

# Feedback.MemberAlreadyCreated

本次请求已创建该 Agent，保留原有配置。请勿重试，使用 agent_workspace_snapshot 核对人员名单。

# Feedback.MemberCreationConflict

本次创建与之前的处理结果冲突。请勿重试，使用 agent_workspace_snapshot 核对当前人员名单。

# Field.HistoryCursor

仅限上一页返回的 next_cursor。第一页省略。

# Tool.groupInbox

读取本轮群消息及所选项目范围内的相关聊天记录。

# Tool.messageComplete

结束本轮消息处理。不会发送消息或结束后台任务。request_report 可记录你对整个委托的判断。

# Tool.groupSend

必须提供非空正文或非空 document_refs。无需发言时跳过本工具。
在本群发言，默认回复本轮消息。用 chat_media_create 创建媒体并用 document_refs 附加。可用 reply_to_message_ref 引用本群消息，用 mention_agent_refs 只唤醒点名成员。未点名时，其他成员在同一轮讨论中最多被自动唤醒一次。发言后调用 agent_cycle_complete 结束本轮。

# Tool.groupHistory

source 默认 dialogue，仅返回对话。查用户原话选 user，查任务回执选 receipts，查全部选 all。翻页保持 source 不变。
读取本群中所选项目范围内的聊天记录。第一页传 {}，搜索时传 query。翻页时保持相同查询，将 next_cursor 传入 cursor。

# Tool.historyRead

source 默认 dialogue，仅返回对话。查用户原话选 user，查任务回执选 receipts，查全部选 all。翻页保持 source 不变。
读取已读及未读聊天原文。读当前群的第一页只传 {}。读其他群只传工作区返回的 conversation_ref。scope=accessible 可搜索有权读取的会话，包括 Agent 私聊。query 仅筛选正文，通读历史时省略。翻页保持相同查询并传入上一页的 next_cursor 作为 cursor。不要填写占位符。

# Tool.projectFileRef

原样附上本轮 read_file_range 返回的完整 Markdown 文件。仅发回当前私聊。

# Tool.projectDocument

创建 Markdown 附件，project_file_ref 和 markdown 二选一。交付已有项目成果时用原文件引用，无需重写正文。独立起草时用 markdown。创建后在本轮 chat_send_message 的 document_refs 中附加。
