import ChatOSAgentRuntime
import ChatOSCore
import Foundation

extension LocalAgentChatToolProvider {
    static let toolDefinitions: [AgentToolDefinition] = [
        .init(
            name: workspaceSnapshotToolName,
            description: "读取当前账户的活跃 Agent、团队和人员关系。team_scope 为 joined_teams 时仅列出自己加入的群，joined_and_created_teams 还包括本轮创建的群，selected_projects 时仅列出所选项目，account 时列出账户团队。is_current_agent_member 表示自己是否在群。读取群历史用 conversation_ref，邀请成员用 team_ref。需求调研可使用这里返回的 project_ref 绑定项目；主动联系另一个 Agent 时，把其 agent_ref 直接传给 chat_send_message，通讯层会自动创建或复用私聊并唤醒对方。项目真实 ID 不暴露给模型，所有引用仅在同一 Run 内有效。",
            schema: Data(#"{"type":"object","properties":{},"additionalProperties":false}"#.utf8)
        ),
        .init(
            name: readAllUnreadToolName,
            description: "读取当前 Agent 账户在全部群聊和私聊中的未读消息。Agent 每次启动和重试都先调用本工具，不把触发群聊当作运行范围。每次工具返回后检查最新 chatos-runtime-state：inbox.has_new_messages 为 true 或状态 unavailable 时再次读取。同一轮内重复调用会继续分页，已返回消息不再重复，后到消息仍会置位。消息会在 agent_cycle_complete 成功时与通讯周期原子确认；中途崩溃或恢复会安全重读，不会丢消息。回复时只把 message_ref 传给 chat_send_message，通讯层自行定位原会话。消息不一定需要行动，请自行判断是否回复、忽略或加入 TodoList。",
            schema: Data(#"{"type":"object","properties":{"limit":{"type":"integer","minimum":1,"maximum":500}},"additionalProperties":false}"#.utf8)
        ),
        .init(
            name: readAttachmentToolName,
            description: "按消息和附件在同一 Run 内有效的临时引用读取当前会话附件。文本可用 offset/limit 分段读取；当前触发消息中的图片或 PDF 已由客户端直接作为多模态输入交给模型。",
            schema: Data(#"{"type":"object","properties":{"message_ref":{"type":"string","minLength":1,"maxLength":600},"attachment_ref":{"type":"string","minLength":1,"maxLength":600},"offset":{"type":"integer","minimum":0},"limit":{"type":"integer","minimum":1,"maximum":12000}},"required":["message_ref","attachment_ref"],"additionalProperties":false}"#.utf8)
        ),
        .init(
            name: createDocumentToolName,
            description: "创建当前 Run 内的 UTF-8 Markdown 文档草稿。客户端清洗文件名、计算大小和 SHA-256，只返回临时 document_ref；创建后必须在同一 Run 的下一条发送消息中通过 document_refs 附加。",
            schema: Data("""
            {"type":"object","properties":{"name":{"type":"string","minLength":1,"maxLength":512},"title":{"type":"string","minLength":1,"maxLength":512},"markdown":{"type":"string","minLength":1,"maxLength":\(AgentCommunicationPolicy.standard.maximumDocumentBytes)}},"required":["name","title","markdown"],"additionalProperties":false}
            """.utf8),
            effect: .write
        ),
        .init(
            name: Self.proposeMemberToolName,
            description: "使用已授予的人员管理权限直接创建新 Agent，同时保留已批准的审计记录，不再等待 Human 逐项确认。私聊中创建独立 Agent，团队会话中同时加入当前团队。模型配置由客户端继承并透传，AI 不填写模型 ID；thinking_level 省略时继承当前 Agent。",
            schema: Data(#"{"type":"object","properties":{"name":{"type":"string","minLength":1,"maxLength":120},"role":{"type":"string","minLength":1,"maxLength":160},"responsibility":{"type":"string","maxLength":8000},"role_prompt":{"type":"string","minLength":1,"maxLength":32000},"thinking_level":{"type":"string","enum":["auto","none","minimal","low","medium","high","xhigh","max"]},"rationale":{"type":"string","maxLength":4000}},"required":["name","role","role_prompt"],"additionalProperties":false}"#.utf8),
            effect: .write
        ),
        .init(
            name: proposeExistingMemberToolName,
            description: "使用已授予的人员管理权限，直接把账户中已有 Agent 加入指定项目团队，同时保留已批准的审计记录。先调用 agent_workspace_snapshot，使用其中同一轮返回的 team_ref 和 agent_ref；真实 ID 由客户端解析，不得猜测。一个 Agent 可以加入多个团队。",
            schema: Data(#"{"type":"object","properties":{"team_ref":{"type":"string","minLength":1,"maxLength":600},"target_agent_ref":{"type":"string","minLength":1,"maxLength":600},"role":{"type":"string","minLength":1,"maxLength":160},"responsibility":{"type":"string","maxLength":8000}},"required":["team_ref","target_agent_ref","role"],"additionalProperties":false}"#.utf8),
            effect: .write
        ),
        .init(
            name: proposeMemberRemovalToolName,
            description: "使用已授予的人员管理权限，直接把一个 Agent 移出当前项目团队，同时保留已批准的审计记录。必须提供事实理由和可选交接计划；该工具不会删除可复用的 Agent profile。项目经理必须先完成显式交接才能被移出。",
            schema: Data(#"{"type":"object","properties":{"target_agent_ref":{"type":"string","minLength":1,"maxLength":600},"reason":{"type":"string","minLength":1,"maxLength":4000},"handoff_plan":{"type":"string","maxLength":8000}},"required":["target_agent_ref","reason"],"additionalProperties":false}"#.utf8),
            effect: .write
        ),
        .init(
            name: deleteAgentToolName,
            description: "使用已授予的人员管理权限，直接安全删除另一个已有 Agent。先调用 agent_workspace_snapshot，并把其中同一轮返回的 agent_ref 作为 target_agent_ref。删除会停止其运行和心跳、取消未完成任务、移出全部团队并归档私聊，但保留历史与审计记录；不能删除自己。重复删除同一 Agent 按成功处理。",
            schema: Data(#"{"type":"object","properties":{"target_agent_ref":{"type":"string","minLength":1,"maxLength":600}},"required":["target_agent_ref"],"additionalProperties":false}"#.utf8),
            effect: .write
        ),
        .init(
            name: sendMessageToolName,
            description: "统一发送消息，不让模型管理会话 ID。回复未读时只传 reply_to_message_ref，通讯层自动定位原会话；主动联系另一个 Agent 时只传 target_agent_ref，通讯层自动创建或复用私聊并唤醒目标 Agent；主动发团队消息时传 team_ref。三种目标最多选择一个；均不提供 conversation_ref。省略目标时回复本轮触发消息。发送不会结束通讯周期，仍需检查全局未读和任务调度并调用 agent_cycle_complete。",
            schema: Data("""
            {"type":"object","properties":{"content":{"type":"string","minLength":1,"maxLength":\(AgentCommunicationPolicy.standard.maximumMessageCharacters)},"reply_to_message_ref":{"type":"string","minLength":1,"maxLength":600},"target_agent_ref":{"type":"string","minLength":1,"maxLength":600},"team_ref":{"type":"string","minLength":1,"maxLength":600},"document_refs":{"type":"array","items":{"type":"string","minLength":1,"maxLength":600},"maxItems":\(AgentCommunicationPolicy.standard.maximumDocumentsPerMessage),"uniqueItems":true},"mention_agent_refs":{"type":"array","items":{"type":"string","minLength":1,"maxLength":600},"maxItems":64,"uniqueItems":true}},"required":["content"],"additionalProperties":false}
            """.utf8),
            effect: .write
        ),
        .init(
            name: completeHeartbeatToolName,
            description: "仅用于主动巡检：检查全部会话未读和任务后没有需要汇报或执行的事项时，安静完成本次巡检，不向聊天记录发送消息。",
            schema: Data(#"{"type":"object","properties":{},"additionalProperties":false}"#.utf8),
            effect: .write
        ),
        .init(
            name: completeManagerCycleToolName,
            description: "结束一次消息、主动巡检或 Todo 状态唤醒的通讯周期。调用前必须完成必要回复和任务调整，并确认有执行中任务、已调用 todo_start_next，或当前没有 ready 任务。不会向聊天记录写入内部状态消息。",
            schema: Data(#"{"type":"object","properties":{},"additionalProperties":false}"#.utf8),
            effect: .write
        ),
        .init(
            name: todoListToolName,
            description: "读取当前 Agent 所属项目团队的共享任务板，并标明团队、负责人、来源、依赖和是否分配给自己。回复可访问的来源消息时，把 source 的 message_ref 直接传给 chat_send_message；需要联系项目经理时，把其 agent_ref 直接传给 chat_send_message。普通成员只能查看；只有团队明确指定的项目经理可以修改。默认不返回已完成或已取消任务。",
            schema: Data(#"{"type":"object","properties":{"include_terminal":{"type":"boolean","default":false}},"additionalProperties":false}"#.utf8)
        ),
        .init(
            name: todoScheduleStateToolName,
            description: "读取当前 Agent 的任务调度状态：是否已有执行中的 Todo，以及自己最高优先级且所有前置均已完成的 ready Todo。真实 ID 不会返回。每个通讯周期结束前应调用。",
            schema: Data(#"{"type":"object","properties":{},"additionalProperties":false}"#.utf8)
        ),
        .init(
            name: todoStartNextToolName,
            description: "由当前 Agent 的通讯线程原子启动自己最高优先级且所属团队执行通道空闲的 ready Todo。不同团队的 executor 可以并行；同一团队已有 executor 且没有其他可并行 ready Todo 时返回 executor_busy，没有 ready Todo 时返回 no_ready_todo。模型不能指定 Todo ID，因此不能绕过优先级和前置校验。",
            schema: Data(#"{"type":"object","properties":{},"additionalProperties":false}"#.utf8),
            effect: .write
        ),
        .init(
            name: todoExecutionOptionsToolName,
            description: "仅供项目经理读取自己管理的团队、可分配成员、基础能力和本机 Plugin 临时选项。Human 要求‘建立/创建任务’、‘找个人/分配成员’，或要求下载、克隆、查看、运行、分析 GitHub/GitLab 等远程仓库时，必须先调用本工具，再用 todo_add 创建团队 Todo；不要调用 team_propose_*。真实团队、项目、Agent 和 Plugin ID 不会返回。",
            schema: Data(#"{"type":"object","properties":{},"additionalProperties":false}"#.utf8)
        ),
        .init(
            name: todoDependencyOptionsToolName,
            description: "仅供项目经理读取某个团队可作为前置任务的 Todo 临时引用。创建或更新依赖前调用；只能建立同团队依赖，客户端会拒绝自依赖、重复和环。",
            schema: Data(#"{"type":"object","properties":{"team_ref":{"type":"string","minLength":1,"maxLength":600}},"required":["team_ref"],"additionalProperties":false}"#.utf8)
        ),
        .init(
            name: todoAddToolName,
            description: "仅供项目经理在共享团队任务板创建 Todo。适用于 Human 要求建立任务、找成员执行，以及下载/克隆/查看/运行/分析远程 Git 仓库；仓库 URL 应原样写入 objective、scope 或 detail，需要 git clone 或命令行时在 builtin_capabilities 选择 terminal。Human 明确要求需求调研，或关键业务选择会改变范围、方向或验收时，必须创建独立调研 Todo 并选择 requirement_survey_write，不得在群聊中模拟问卷或用普通 Markdown 冒充正式调研。此工具不创建 ChatOS 项目或团队，不得因正文出现‘项目’或 Git URL 而改用 team_propose_*。必须明确目标、范围、交付物、验收条件和约束，并选择负责人、前置任务及可信执行能力。每个 Todo 只能包含该负责人凭所选能力可以独立完成的职责；不同责任人的技术验证、项目协调、真人测试、调研、审批或部署必须拆成有依赖关系的任务，不能制造可预见的成员阻塞。team_ref/assignee_ref/plugin_ref 必须来自 todo_execution_options，source_message_refs 必须来自 chat_read_all_unread；真实 ID 由客户端解析和校验。",
            schema: Data(#"{"type":"object","properties":{"title":{"type":"string","minLength":1,"maxLength":500},"detail":{"type":"string","maxLength":16000},"objective":{"type":"string","minLength":1,"maxLength":8000},"scope":{"type":"string","minLength":1,"maxLength":16000},"expected_outputs":{"type":"array","items":{"type":"string","minLength":1,"maxLength":4000},"minItems":1,"maxItems":64},"acceptance_criteria":{"type":"array","items":{"type":"string","minLength":1,"maxLength":4000},"minItems":1,"maxItems":64},"constraints":{"type":"array","items":{"type":"string","minLength":1,"maxLength":4000},"maxItems":64},"priority":{"type":"integer","minimum":0,"maximum":100,"default":50},"team_ref":{"type":"string","minLength":1,"maxLength":600},"assignee_ref":{"type":"string","minLength":1,"maxLength":600},"depends_on_todo_refs":{"type":"array","items":{"type":"string","minLength":1,"maxLength":600},"maxItems":64,"uniqueItems":true},"source_message_refs":{"type":"array","items":{"type":"string","minLength":1,"maxLength":600},"minItems":1,"maxItems":64,"uniqueItems":true},"requires_execution":{"type":"boolean","default":true},"builtin_capabilities":{"type":"array","description":"任务级基础工具。正式需求调研使用 requirement_survey_write。","items":{"type":"string","enum":["project_read","project_write","terminal","requirement_survey_read","requirement_survey_write"]},"maxItems":5,"uniqueItems":true},"plugin_hints":{"type":"array","items":{"type":"object","properties":{"plugin_ref":{"type":"string","minLength":1,"maxLength":600},"reason":{"type":"string","maxLength":1000}},"required":["plugin_ref"],"additionalProperties":false},"maxItems":32}},"required":["title","objective","scope","expected_outputs","acceptance_criteria","team_ref","assignee_ref","source_message_refs","requires_execution","builtin_capabilities"],"additionalProperties":false}"#.utf8),
            effect: .write
        ),
        .init(
            name: todoUpdateToolName,
            description: "仅供项目经理更新团队 Todo 的标题、说明、优先级、前置任务，或将普通阻塞任务重开、取消过时任务。若任务因写入或计费步骤结果不明而进入 needsReview，只有 Human 能在运行详情中点击“重试中断步骤”，本工具会明确返回 human_retry_required，Agent 不得改回 pending。这里管理的是任务结构和调度状态；负责人即使不是项目经理，仍在独立执行线程中通过 todo_progress_append、todo_block、todo_complete 记录过程并修改自己任务的执行状态。",
            schema: Data(#"{"type":"object","properties":{"todo_ref":{"type":"string","minLength":1,"maxLength":600},"title":{"type":"string","minLength":1,"maxLength":500},"detail":{"type":"string","maxLength":16000},"objective":{"type":"string","minLength":1,"maxLength":8000},"scope":{"type":"string","minLength":1,"maxLength":16000},"expected_outputs":{"type":"array","items":{"type":"string","minLength":1,"maxLength":4000},"minItems":1,"maxItems":64},"acceptance_criteria":{"type":"array","items":{"type":"string","minLength":1,"maxLength":4000},"minItems":1,"maxItems":64},"constraints":{"type":"array","items":{"type":"string","minLength":1,"maxLength":4000},"maxItems":64},"priority":{"type":"integer","minimum":0,"maximum":100},"status":{"type":"string","enum":["pending","cancelled"]},"depends_on_todo_refs":{"type":"array","items":{"type":"string","minLength":1,"maxLength":600},"maxItems":64,"uniqueItems":true},"source_message_refs":{"type":"array","items":{"type":"string","minLength":1,"maxLength":600},"maxItems":64,"uniqueItems":true}},"required":["todo_ref"],"additionalProperties":false}"#.utf8),
            effect: .write
        ),
        .init(
            name: todoReorderToolName,
            description: "仅供项目经理显式调整同一个团队任务板中未完成 Todo 的优先顺序。数组中靠前的任务优先；未完成前置任务仍不会被调度。",
            schema: Data(#"{"type":"object","properties":{"todo_refs":{"type":"array","items":{"type":"string","minLength":1,"maxLength":600},"minItems":1,"maxItems":500,"uniqueItems":true}},"required":["todo_refs"],"additionalProperties":false}"#.utf8),
            effect: .write
        ),
        .init(
            name: todoReadProgressToolName,
            description: "通讯线程读取一个 Todo 执行线程持续写入的阶段、动作、结果或阻塞记录。使用 todo_list 返回的临时 todo_ref。",
            schema: Data(#"{"type":"object","properties":{"todo_ref":{"type":"string","minLength":1,"maxLength":600},"limit":{"type":"integer","minimum":1,"maximum":500,"default":100}},"required":["todo_ref"],"additionalProperties":false}"#.utf8)
        ),
        .init(
            name: teamAssetListToolName,
            description: "列出项目团队的共享资产目录，并返回本轮临时 asset_ref。Todo 执行线程固定读取当前任务所属团队；通讯线程在私聊中先用 agent_workspace_snapshot 获取 team_ref。",
            schema: Data(#"{"type":"object","properties":{"team_ref":{"type":"string","minLength":1,"maxLength":600}},"additionalProperties":false}"#.utf8)
        ),
        .init(
            name: teamAssetGetToolName,
            description: "读取 team_asset_list 返回的某一版团队共享资产 Markdown。引用包含 revision，资产更新后必须重新列出，禁止猜测真实资产 ID。",
            schema: Data(#"{"type":"object","properties":{"asset_ref":{"type":"string","minLength":1,"maxLength":600}},"required":["asset_ref"],"additionalProperties":false}"#.utf8)
        ),
        .init(
            name: teamAssetCreateToolName,
            description: "仅供目标团队明确指定的项目经理首次创建一项共享资产。调用前先用 team_asset_list 确认没有同类资产，并用 agent_workspace_snapshot 取得本轮 team_ref。创建时只提供 team_ref、category、title、markdown；绝对不要提供 asset_ref、new、create 或 revision。适用于空资产目录，也适用于新增另一项独立资产。成功后返回当前 Run 的 asset_ref 和 revision。项目概览与当前进度只能依据真实 Human 消息、团队目标、Todo 和已核验结果创建，不得写空模板或臆测。",
            schema: Data(#"{"type":"object","properties":{"team_ref":{"type":"string","minLength":1,"maxLength":600},"category":{"type":"string","enum":["overview","current_progress","tech_stack","architecture","conventions","decision","reference"]},"title":{"type":"string","minLength":1,"maxLength":240},"markdown":{"type":"string","minLength":1,"maxLength":128000}},"required":["team_ref","category","title","markdown"],"additionalProperties":false}"#.utf8),
            effect: .write
        ),
        .init(
            name: teamAssetUpdateToolName,
            description: "仅供目标团队明确指定的项目经理更新已有共享资产。必须先调用 team_asset_list 取得当前 Run 的 asset_ref，并用 team_asset_get 读取现有正文后再提交完整合并结果。只提供 asset_ref、category、title、markdown；不要提供 team_ref 或 expected_revision，工具会从 asset_ref 中读取并校验当前 revision。若引用过期，重新 list/get 后再更新。此工具不能用于空目录首次创建；没有可用 asset_ref 时改用 team_asset_create。",
            schema: Data(#"{"type":"object","properties":{"asset_ref":{"type":"string","minLength":1,"maxLength":600},"category":{"type":"string","enum":["overview","current_progress","tech_stack","architecture","conventions","decision","reference"]},"title":{"type":"string","minLength":1,"maxLength":240},"markdown":{"type":"string","minLength":1,"maxLength":128000}},"required":["asset_ref","category","title","markdown"],"additionalProperties":false}"#.utf8),
            effect: .write
        ),
        .init(
            name: teamAssetArchiveToolName,
            description: "仅供团队明确指定的项目经理归档共享资产。只能使用 team_asset_list 返回的当前 asset_ref，客户端按 revision 防止覆盖并发修改。",
            schema: Data(#"{"type":"object","properties":{"asset_ref":{"type":"string","minLength":1,"maxLength":600}},"required":["asset_ref"],"additionalProperties":false}"#.utf8),
            effect: .write
        ),
        .init(
            name: teamAssetReviewListToolName,
            description: "仅供项目经理列出执行者提交的待审核共享资产建议。可指定 team_ref；省略时列出当前项目经理负责的所有团队。每条建议必须应用到共享资产，或给出事实理由明确拒绝。",
            schema: Data(#"{"type":"object","properties":{"team_ref":{"type":"string","minLength":1,"maxLength":600}},"additionalProperties":false}"#.utf8)
        ),
        .init(
            name: teamAssetReviewResolveToolName,
            description: "仅供项目经理处理一条共享资产建议。applied 时必须先用 team_asset_create/update 写入，再传成功返回的当前 asset_ref；rejected 时必须传具体 reason。处理后不可撤回。",
            schema: Data(#"{"type":"object","properties":{"review_ref":{"type":"string","minLength":1,"maxLength":600},"outcome":{"type":"string","enum":["applied","rejected"]},"asset_ref":{"type":"string","minLength":1,"maxLength":600},"reason":{"type":"string","minLength":1,"maxLength":4000}},"required":["review_ref","outcome"],"additionalProperties":false}"#.utf8),
            effect: .write
        ),
        .init(
            name: projectDashboardGetToolName,
            description: "读取项目总览、里程碑、项目经理登记的问题，以及团队 Todo 的实时状态。通讯线程在团队群可省略 team_ref；私聊中先用 agent_workspace_snapshot 取得 team_ref。返回的事实由程序生成，项目经理更新看板前必须先调用本工具。",
            schema: Data(#"{"type":"object","properties":{"team_ref":{"type":"string","minLength":1,"maxLength":600}} ,"additionalProperties":false}"#.utf8)
        ),
        .init(
            name: projectDashboardUpdateToolName,
            description: "仅供目标团队明确指定的项目经理更新结构化项目总览。必须先调用 project_dashboard_get，并把当前 revision 作为 expected_revision；首次创建时省略 expected_revision。Todo 只能使用同一轮返回的 todo_ref。summary 是给普通用户看的 2—4 句项目结论，只写进展、影响、风险和需要关注的决定；禁止堆砌内部状态值、ID、提交哈希、文件路径、表字段、命令、测试清单或证据流水账，技术证据留在 Todo、Run 或共享资产。next_steps 最多 5 条，每条只写一个可执行动作。进度和健康判断必须基于真实任务、Run、调研或 Human 消息，不得用总结文字冒充已验收交付。普通 blocked Todo 由项目经理协调，不能自动登记为 Human issue；Human issue 必须说明为何只能由 Human 处理、已尝试动作、影响与期限、可选方案、推荐方案和一个明确请求。",
            schema: Data(#"{"type":"object","properties":{"team_ref":{"type":"string","minLength":1,"maxLength":600},"expected_revision":{"type":"integer","minimum":1},"phase":{"type":"string","minLength":1,"maxLength":240},"health":{"type":"string","enum":["on_track","at_risk","blocked","completed"]},"summary":{"type":"string","minLength":1,"maxLength":800,"description":"面向普通用户的2—4句项目结论，不含内部状态值、ID、哈希、路径或技术证据流水账"},"next_steps":{"type":"array","items":{"type":"string","minLength":1,"maxLength":240,"description":"一个使用自然语言描述的可执行动作"},"maxItems":5},"milestones":{"type":"array","maxItems":64,"items":{"type":"object","properties":{"id":{"type":"string","minLength":1,"maxLength":512},"title":{"type":"string","minLength":1,"maxLength":240},"detail":{"type":"string","maxLength":8000},"status":{"type":"string","enum":["pending","in_progress","blocked","completed"]},"progress_percent":{"type":"integer","minimum":0,"maximum":100},"acceptance_criteria":{"type":"array","items":{"type":"string","minLength":1,"maxLength":2000},"maxItems":32},"todo_refs":{"type":"array","items":{"type":"string","minLength":1,"maxLength":600},"maxItems":128,"uniqueItems":true},"target_at_unix_ms":{"type":"integer","minimum":0}},"required":["id","title","status","progress_percent"],"additionalProperties":false}},"issues":{"type":"array","maxItems":64,"items":{"type":"object","properties":{"id":{"type":"string","minLength":1,"maxLength":512},"title":{"type":"string","minLength":1,"maxLength":240},"detail":{"type":"string","maxLength":8000},"requested_action":{"type":"string","minLength":1,"maxLength":4000},"severity":{"type":"string","enum":["info","warning","critical"]},"owner":{"type":"string","enum":["human","agent","external"]},"todo_ref":{"type":"string","minLength":1,"maxLength":600}},"required":["id","title","requested_action","severity","owner"],"additionalProperties":false}}},"required":["team_ref","phase","health","summary"],"additionalProperties":false}"#.utf8),
            effect: .write
        ),
        .init(
            name: agentSkillActivateToolName,
            description: "激活本轮产品工具目录中列出的 Skill，返回主说明和参考目录。只能使用当次返回的 skill_ref，激活不会扩大权限。 Activate a listed product Skill for this run. Activation does not grant permissions.",
            schema: Data(#"{"type":"object","properties":{"skill_ref":{"type":"string","minLength":1,"maxLength":240}},"required":["skill_ref"],"additionalProperties":false}"#.utf8)
        ),
        .init(
            name: agentSkillReadResourceToolName,
            description: "分页读取已激活产品 Skill 的一项参考资料，只在当前决策需要时读取。 Read one activated Skill reference on demand with character pagination.",
            schema: Data(#"{"type":"object","properties":{"skill_ref":{"type":"string","minLength":1,"maxLength":240},"relative_path":{"type":"string","minLength":1,"maxLength":1000},"offset":{"type":"integer","minimum":0},"max_chars":{"type":"integer","minimum":1,"maximum":160000,"default":160000}},"required":["skill_ref","relative_path"],"additionalProperties":false}"#.utf8)
        ),
        .init(
            name: todoGetContextToolName,
            description: "仅用于 Todo 执行线程：读取当前任务、授权和来源。已授权需求调研读取时，返回绑定问卷的状态、版本、题目与正式入口。不接受 ID 参数。",
            schema: Data(#"{"type":"object","properties":{},"additionalProperties":false}"#.utf8)
        ),
        .init(
            name: todoProgressAppendToolName,
            description: "仅用于 Todo 执行线程：当前任务负责人记录阶段、已执行动作、观察结果和下一步，使通讯线程可以随时查看进度；不要求负责人是项目经理。",
            schema: Data(#"{"type":"object","properties":{"stage":{"type":"string","maxLength":240},"detail":{"type":"string","minLength":1,"maxLength":16000}},"required":["detail"],"additionalProperties":false}"#.utf8),
            effect: .write
        ),
        .init(
            name: todoAcceptanceUpdateToolName,
            description: "仅用于 Todo 执行线程：逐项记录验收结果。criterion_index 使用 todo_get_context 返回的 1 起始序号；passed 必须提供可核验证据，failed 说明当前验证失败及后续动作，blocked 必须说明原因并明确是否确实需要 Human。某一项需要 Human 不代表其余项目可以跳过，仍须继续处理所有独立项目。",
            schema: Data(#"{"type":"object","properties":{"criterion_index":{"type":"integer","minimum":1,"maximum":64},"status":{"type":"string","enum":["passed","failed","blocked"]},"evidence":{"type":"string","maxLength":16000},"blocked_reason":{"type":"string","maxLength":8000},"requires_human":{"type":"boolean","default":false}},"required":["criterion_index","status","evidence","requires_human"],"additionalProperties":false}"#.utf8),
            effect: .write
        ),
        .init(
            name: todoCompleteToolName,
            description: "仅用于 Todo 执行线程：只有 todo_get_context 中每个 acceptance_check 都已经通过 todo_acceptance_update 标记为 passed，才保存完成总结、置为 completed 并结束执行；自由文本总结不能代替逐项验收。不要求负责人是项目经理。负责人职责内的可核验交付已完成、后续需要不同角色继续时，应在总结中明确交接并正常完成，由项目经理另建后续 Todo。发现应长期保留的项目背景、进度、技术栈、架构、规范、决策或参考资料时，通过 asset_update_suggestions 提交完整 Markdown 和事实理由。",
            schema: Data(#"{"type":"object","properties":{"summary":{"type":"string","minLength":1,"maxLength":16000},"asset_update_suggestions":{"type":"array","maxItems":8,"items":{"type":"object","properties":{"category":{"type":"string","enum":["overview","current_progress","tech_stack","architecture","conventions","decision","reference"]},"title":{"type":"string","minLength":1,"maxLength":240},"markdown":{"type":"string","minLength":1,"maxLength":128000},"rationale":{"type":"string","minLength":1,"maxLength":4000}},"required":["category","title","markdown","rationale"],"additionalProperties":false}}},"required":["summary"],"additionalProperties":false}"#.utf8),
            effect: .write
        ),
        .init(
            name: todoBlockToolName,
            description: "仅用于 Todo 执行线程：只有至少一项 acceptance_check 已标记 blocked 且 requires_human=true，并且其他独立验收项均已 passed，才保存精确原因并置为 blocked。一个 Human 阻塞项不能跳过其他仍可执行的项目；普通失败或可由 Agent 继续处理的阻塞不会结束任务。",
            schema: Data(#"{"type":"object","properties":{"reason":{"type":"string","minLength":1,"maxLength":8000}},"required":["reason"],"additionalProperties":false}"#.utf8),
            effect: .write
        ),
    ]
}
