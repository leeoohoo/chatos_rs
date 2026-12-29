# 本地 Agent 提示词维护指南

修改内置提示词时，从 [AgentPrompts](../Sources/ChatOSCore/AgentPrompts/) 进入。按下表找到对应主题，编辑中文和英文的同名章节，再运行文末的测试。修改已有正文通常只需要改 Markdown。它们随客户端打包，更新需要重新构建。

## 按用途查找

| 要修改的内容 | 中文 | 英文 |
|---|---|---|
| 私聊、群聊、语气、收件箱、富媒体选择、历史重试 | [Chat](../Sources/ChatOSCore/AgentPrompts/zh-CN/Chat.md) | [Chat](../Sources/ChatOSCore/AgentPrompts/en-US/Chat.md) |
| 如何发送消息、查看会话、管理成员、安排 Todo 和管理资产 | [ChatTools](../Sources/ChatOSCore/AgentPrompts/zh-CN/ChatTools.md) | [ChatTools](../Sources/ChatOSCore/AgentPrompts/en-US/ChatTools.md) |
| 图片、SVG、HTML、Mermaid 和视频的参数说明与发送错误 | [Media](../Sources/ChatOSCore/AgentPrompts/zh-CN/Media.md) | [Media](../Sources/ChatOSCore/AgentPrompts/en-US/Media.md) |
| 消息、附件、文档、结束轮次和工具激活的纠错指引 | [Feedback](../Sources/ChatOSCore/AgentPrompts/zh-CN/Feedback.md) | [Feedback](../Sources/ChatOSCore/AgentPrompts/en-US/Feedback.md) |
| 团队通讯、执行、巡检、任务状态和精简沟通 | [Team](../Sources/ChatOSCore/AgentPrompts/zh-CN/Team.md) | [Team](../Sources/ChatOSCore/AgentPrompts/en-US/Team.md) |
| 私聊后台工作、团队任务启动、工作目录和 Hook 上下文 | [Tasks](../Sources/ChatOSCore/AgentPrompts/zh-CN/Tasks.md) | [Tasks](../Sources/ChatOSCore/AgentPrompts/en-US/Tasks.md) |
| 项目管理、文件读取和后台任务工具说明 | [ProjectTools](../Sources/ChatOSCore/AgentPrompts/zh-CN/ProjectTools.md) | [ProjectTools](../Sources/ChatOSCore/AgentPrompts/en-US/ProjectTools.md) |
| 工具目录和能力发现 | [Capabilities](../Sources/ChatOSCore/AgentPrompts/zh-CN/Capabilities.md) | [Capabilities](../Sources/ChatOSCore/AgentPrompts/en-US/Capabilities.md) 与 [Discovery 原文](../Sources/ChatOSCore/AgentSkills/Skills/chatos-capability-discovery/SKILL.md) |
| 项目和人员管理权限的说明 | [Permissions](../Sources/ChatOSCore/AgentPrompts/zh-CN/Permissions.md) | [Permissions](../Sources/ChatOSCore/AgentPrompts/en-US/Permissions.md) |
| 实时通话、短期记忆、口播和通话摘要 | [Voice](../Sources/ChatOSCore/AgentPrompts/zh-CN/Voice.md) | [Voice](../Sources/ChatOSCore/AgentPrompts/en-US/Voice.md) |
| 创建 Agent 和操作审批 | [Assistants](../Sources/ChatOSCore/AgentPrompts/zh-CN/Assistants.md) | [Assistants](../Sources/ChatOSCore/AgentPrompts/en-US/Assistants.md) |
| 默认角色、自主工作、任务委派、恢复和项目 Docker 操作 | [Shared](../Sources/ChatOSCore/AgentPrompts/zh-CN/Shared/) | [Shared](../Sources/ChatOSCore/AgentPrompts/en-US/Shared/) |

例如，要让 Agent 在讲解流程时更主动地画图，修改 Chat.md 中的 `VisualReply`。要调整媒体工具接收哪些参数的说明，修改 Media.md。格式识别、文件访问权限、大小限制和发送目标由程序校验。模板中的 `{{limit}}` 由调用方从实际限制传入。

## 私聊语气和后台回传

- Chat.md 的 `Direct.ConversationStyle` 管理日常对话和面对质疑时的判断方式。`DirectResult` 只在后台任务回传时加载，指导 Agent 结合已发回复，决定继续工作、静默结束、提出必要问题或交付结果。Tasks.md 的 `DirectTask` 管理执行者写入运行状态的报告。
- [收件箱](../Sources/ChatOSConnector/LocalAgentChatInboxTools.swift) 在结果唤醒时，把同一 Agent 对原消息的回复标记为 `recent_history[].prior_reply_to_request`。最近 8 条范围内的消息未包含原请求或相关答复时，额外查找最近一条相关回复。自动回执不计入已发回复。长回复与任务报告的预览保留首尾。
- 隐私检查在截取预览之前执行。被隐藏的相关回复仅计入 `omitted_prior_replies`。这些字段说明曾发过消息，无法据此判定是否已交付。由 Agent 对照实际内容和新结果判断，发送工具不按词句拦截消息。

用模型试聊时，可以先提出一条需要核实的质疑，再让同一委托分几次回传。检查 Agent 能否一次说清纠正依据、合并常规进展、及时说明新风险和必要决定，并在完成后交付成果。模拟模型测试覆盖上下文与收发流程，语气仍需用实际模型评估。

## 加载与语言

- [LocalAgentPromptCatalog](../Sources/ChatOSCore/LocalAgentPromptCatalog.swift) 定义模板键和必需占位符，统一读取、校验和缓存。每轮只组装所需的章节。加载时会校验两种语言。
- 在“设置 → 常规与账号 → 语言 → AI 提示词语言”中按账号选择。默认英文。新轮次记录语言，恢复中的轮次沿用检查点。界面语言、用户消息和自定义角色文本各自保留。
- [聊天调度器](../Sources/ChatOSConnector/LocalAgentGroupChatSchedulerPrompt.swift) 按会话场景、任务和权限选择模板。收件箱名称由当轮工具提供。工具返回的 `message_ref` 对应发送参数 `reply_to_message_ref`，`agent_ref` 对应 `target_agent_ref`。
- [Rust 任务引擎](../../local_agent_host/layers/profiles/src/planner/work_guidance.rs) 直接嵌入 Shared 中的 Autonomy、Delegation、Recovery 和 Project.Docker。项目 Docker 指引只在私聊绑定项目的后台执行时注入。[Windows](../../windows-react/src-tauri/src/agent_management.rs) 直接嵌入中文 Agent.DefaultRole。保留这五个文件的纯文本形式。英文 Discovery 由目录复用经过校验的能力发现 Skill，避免维护两份英文正文。
- 其他 Skill 正文、第三方插件、服务端托管提示词、通用 MCP 工具及其他客户端有各自的维护入口。本目录管理 macOS 本地 Agent 的内置提示词及相关工具文案。

## 新增或移除

1. 给新章节选一个稳定的一级标题，如 `# Task.Goal`。标题只用于定位，正文中的标题从二级开始。每个语言目录内同一键只能出现一次。
2. 在 `LocalAgentPromptTemplate` 注册键，在 `requiredPlaceholders` 声明动态值。两种语言使用同一组 `{{lower_snake_case}}` 占位符。工具名、字段名和协议值保持原样。只替换模板原有的占位符，嵌入的内容不会再次解释。
3. 通过 `LocalAgentPromptCatalog.render` 传入本轮语言和动态值。按需读取模板，避免将同一说明重复追加到结果唤醒等分支。修改精简沟通策略时，同步更新 [LocalAgentCompactCommunicationSkill.version](../Sources/ChatOSCore/AgentSkills/Runtime/AgentCommunicationPolicy.swift)。
4. 移除章节时一并检查生产调用、两种语言、枚举、占位符、打包与测试。也要检查其他客户端的 `include_str!` 引用。

## 验证

在仓库根目录运行以下命令。目录测试检查缺失、重复、未知键、空正文和占位符错误。集成测试覆盖双语组装、新旧收件箱、语言恢复、工具描述与参数结构。

```sh
(cd clients/macos && swift test --filter 'LocalAgentPrompt|LocalAgentCompactCommunicationSkill|PackageResourceBundleLocator|DirectTaskResultTests|DirectTaskInboxTests')
cargo test -p chatos_agent_profiles language_and_recovery_are_run_scoped --locked
```
