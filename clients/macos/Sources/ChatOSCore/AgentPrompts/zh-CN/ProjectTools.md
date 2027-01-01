# Project.Read

读取当前本机项目中的 UTF-8 文本文件。

# Project.Range

按 1-based 行号读取当前本机项目中的文本片段。

# Project.List

列出当前本机项目中的目录内容。path 省略、为空或为 . 时，严格表示当前会话绑定的项目根目录；返回条目就是该根目录内容，不要根据子目录名称重新推断项目根目录。

# Project.Search

使用客户端内置 ripgrep 在当前本机项目中递归搜索固定文本。

# Project.ReadAlias

read_file_raw/read_file_range 的兼容别名。

# Project.SearchAlias

search_text 的兼容别名，query 会映射到 pattern。

# Project.Open

仅当用户明确要求打开、查看或编辑某个项目文件时使用。在桌面宠物头顶的文件台中打开文件；支持文本、代码和图片。

# Project.RemoteTarget

远程操作时填用户指定的已保存连接名或主机地址。明确接续同一操作时，可沿用本会话、同一项目范围内用户最近点名的唯一目标。用户改选时以新目标为准。本地任务省略。

# Project.Objective

用户要的成果、明确限制、已有证据和未完成部分。仅当用户或项目明确要求时指定实现方式。

# Project.Suggestion

可选的实现建议和尝试记录。执行者可根据实际可用工具更换方法。

# Project.Capabilities

终端和已选项目的读取能力自动可用。需要修改项目时明确选择 project_write。

# Project.TaskStart

仅对同一会话同一项目此前消息中 pending、ready、running 的任务使用 replaces 或 keep_task_refs，排除 blocked、已结束和本条消息刚创建的任务。
创建后台任务，可同时替换旧任务。按消息要求的成果委托，确认交付方式和范围。后台独立执行并自动回报，剩余工作依赖结果时用 agent_cycle_complete 结束本轮。已有任务的进度和结果用 {{get_task}} 查看。

本条消息已续办的任务和系统确认互不影响的项目只读工作默认保留，无需逐项声明。其余可能冲突的旧任务中，要保留的填入 keep_task_refs，按最新要求替换的在 replaces 中传入 task_ref 和 version。替换会同时取消旧任务并创建新任务。同一委托内重复调用会返回原 task_ref。只改标题、补上默认权限或收到成功回执都不会创建新任务，只有独立的后续目标才需另行派发。

# Project.LocalTask

执行命令和文件操作时使用 terminal，说明目标、操作范围和完整路径。无需关联项目。

# Project.ReadTask

本轮项目权限为只读，按编号选择一个已授权项目，使用 project_read。

# Project.BoundTask

多选项目时必须用本轮 project_slot 选择唯一目标。其他项目默认不挂载。读取项目文件用 project_read，执行命令用 terminal。用户委托修改文件、部署或启停容器时同时选 project_write。

# Project.TaskGet

查询你在当前会话创建的任务。control_only 为真时只可核对状态和取消，读取结果或重试须重新选中原项目。用回执中的 task_ref 查看实时状态、版本和阻塞原因。省略时按委托顺序从新到旧列出任务，包括尚未发进度的任务。继续翻页只传上页 next_before_task_ref 作为 before_task_ref。

# Project.TaskCancel

按当前消息的明确要求取消本会话内可取消的旧任务，包括排队、执行中和阻塞任务。先查询 task_ref 和最新 version。只停止任务调度，已发出的命令不会自动撤销。

# Project.TaskRetry

先核对授权和副作用。用查询返回的 task_ref 和最新 version 续办 retryable 的原任务，说明新方法或补充信息。每条新的继续要求对同一任务只续办一次。自动回执仅当 requires_replan 也为 true 且有未试过的具体修复和复测方案时可续办，不能另建副本。

# Project.Markdown

读取 Markdown 会附带整份原文件的 project_file_ref，可交给 chat_document_create 做成附件。

# Project.Slot

project_slot 使用本轮项目编号。省略时，搜索和列表遍历所选项目；读取文件需要唯一项目。

# Project.Option

单选项目。选项由客户端生成，本轮映射为：{{labels}}

# Project.Path

Human 明确给出的已有本机目录绝对路径，必须以 / 开头。禁止填写 http://、https://、git@ 等 Git 仓库 URL。不会创建、移动、复制或链接目录。

# Project.All

当前账户的全部活跃项目

# Project.Selected

本轮所选的活跃项目（不代表账户总数）

# Project.Catalog

读取{{scope}}概况，返回准确总数、项目显示名称、可用于 team_propose_existing 的本轮临时选项，以及提交任何团队提案前必须激活的 Skill 目录。拥有‘查看项目并创建群聊’权限即可调用，不会返回真实项目 ID 或路径。回答项目总数、项目清单或哪些项目尚未建团队前必须调用。

# Project.Existing

根据 project_catalog 中的已有项目直接创建独立群聊。群聊不绑定项目，发送消息时由用户选择项目。只传该工具 schema 中的 project_option、team_name、team_goal；不得传新项目字段、absolute_path 或 URL。拥有‘查看项目并创建群聊’权限即可调用。操作立即生效，并保留已批准的审计记录，不再等待 Human 逐项确认。

# Project.New

在 Human 明确要求新建 ChatOS 项目并同时创建独立群聊时直接执行，目录由 ChatOS 在默认工作区创建。只传该工具 schema 中的新项目与团队字段；不得传 project_option、absolute_path 或 URL。拥有‘查看项目并创建群聊’权限即可调用。操作立即生效，并保留已批准的审计记录，不再等待 Human 逐项确认。

# Project.Import

把 Human 在本次委托中明确给出的、已经存在的本机绝对目录直接注册为 ChatOS 项目并创建独立群聊。absolute_path 必须原样使用 Human 给出的以 / 开头的目录。同一会话同一范围内明确续办时可沿用之前给出的唯一路径；不得猜测、补全或编造 /。GitHub/GitLab URL、git@ 和其他远程仓库地址都不是本机路径。目录必须位于已授权工作区且不能是软链接；导入不会创建、移动、复制或链接目录。拥有‘查看项目并创建群聊’权限即可调用。操作立即生效，并保留已批准的审计记录，不再等待 Human 逐项确认。
