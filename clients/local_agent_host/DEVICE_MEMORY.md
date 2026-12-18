# 桌面端本机记忆

本机模式在 macOS 和 Windows 共用 Rust Local Agent Host。会话写入、历史查询、召回和线程总结使用本机 SQLite。模型请求由客户端直接发往所填的供应商。在线模型会收到生成所需的对话内容，仍可能计费。

## 启用与配置

1. 在桌面客户端的 **AI 模型配置** 中添加供应商，填写 **Base URL** 和 **API Key**。例如支持 OpenAI 接口的 New API 可以填写 `https://api.example.com` 或 `https://api.example.com/v1`。反向代理带有自定义路径时，填写完整的 API 前缀。仅允许 HTTPS 或本机回环 HTTP。
2. 保存后确认 **默认模型** 中的总结模型。首次连接可能自动选中第一个可用的对话模型，供应商返回顺序不代表价格。未指定总结模型时 Host 不启动后台总结任务。

供应商需要提供兼容的模型目录。客户端自动识别协议和提示词，默认允许图片和推理。支持 Responses 的连接优先使用 Responses，兼容网关明确不支持时才改用 Chat Completions。列表读取失败时保留原配置，不会把 Key 交给 ChatOS 服务端重试。更换地址需要重新输入 Key。

### 直连请求和上下文

模型目录里的上下文窗口和输出预留用于安排记忆召回、总结和历史压缩。目录只返回模型 ID 时，客户端沿用 32,768 和 4,096 token 作为估算依据。估算会计算工具定义、JSON 和消息结构的开销，可能与供应商计费的 token 数相差很大。即使估算超过窗口，客户端也会保留当前输入与最新工具调用及结果，交由供应商判断能否执行。没有可压缩的旧记录时直接发送。供应商明确返回超限时保留错误，避免重复执行工具。

普通直连请求默认省略可选的输出上限。手动指定的正数按供应商协议发送，不按本地预留截短。Anthropic Messages 必须传 `max_tokens`，未指定时使用预留量。OpenAI 和兼容网关优先使用上游压缩。已知不支持或明确拒绝 `context_management` 时由 ChatOS 压缩，仍可继续用 Responses。支持[阈值压缩](https://platform.claude.com/docs/en/build-with-claude/compaction-threshold)的 Claude 模型通过 Messages 使用官方压缩，拒绝该功能时保留 Messages 并交给 ChatOS 总结。详见[协议与压缩](../../docs/integrations/multi-provider-responses-plan.zh-CN.md#协议与压缩)。附件、请求体和本机通信仍有独立的大小保护。

## 什么条件会触发总结

macOS 与 Windows 共用 [device-policy.json](../../crates/chatos_device_policy/device-policy.json)。Rust 在编译时嵌入这份文件，改动后需重新构建客户端。模型选择、凭据和服务端密钥都不写入这份文件。

- **常规触发**。默认 `summary.automatic_threshold_tokens` 为 `"model_input_capacity"`。阈值等于本机总结模型快照的上下文窗口减去输出预留。仅返回 ID 且使用上述缺省预算的模型按 32,768 − 4,096 = 28,672 token 触发。可把该字段改为正整数以提前触发，超过模型输入容量时按容量取值。
- **累计范围**。在同一账号、来源、线程和项目分区内，仅统计本机产生、未被摘要覆盖、未被屏蔽且同时含用户和助手消息的完整轮次。按将要发送的角色与文本 JSON 的 UTF-8 字节数除以 3 向上取整，属于本机估算。达到阈值才执行常规总结。不会按固定对话轮数触发或固定保留最后几轮。
- **提前触发**。调用方显式请求总结，或对话组装时原文装不下、标记 `needs_compaction`，可以提前请求总结。仍检查本地来源、完整轮次和实际输入预算。该机制与上游 Responses 协议的自动压缩独立。
- **单批限制**。先统计全部符合条件的轮次，再按时间从早到晚选取最多 64 轮。实际输入还要扣掉系统提示词和 512 token 余量，不能截断一个轮次。摘要和至多 16 条有证据的事实在一次请求中生成。
- **调度**。新消息通常在 60 秒后进入检查，Host 每 15 秒轮询，生成请求超时 90 秒，任务租约 300 秒，失败后通常延迟 60 秒重试。未达阈值时保留原文，等待新增消息或主动请求。一次只处理一个任务。

旧云端 [调度判断](../../memory_engine/backend/src/summary_queue.rs) 和 [预算计算](../../memory_engine/backend/src/services/control_plane.rs) 依赖配置中心发布的共用模型容量。本机沿用输入容量公式，改用本机选定的总结模型快照。提示词和调度参数可追溯到提交 `08dc8a881`，模型目录预算来自 `a3c878b9a`，常规触发门槛在这次迁移中补回。线上配置中心的模型预算只影响依赖它的服务端兼容接口。

## 运行与存储

- macOS 使用钥匙串，Windows 使用凭据管理器。每个账号、连接、协议和地址有独立的凭据引用。同一连接下的多个模型共用 Key。不要把凭据放入 URL、启动参数或日志。
- 记忆中保存对话正文和来源标识。工具执行状态、附件授权和模型内部续传数据留在运行记录中。审批、群聊和剧情等原生入口通过 Host 访问记忆。Windows 剧情从本机检查点重建当前运行的工具历史。
- 升级时优先使用已有的设备会话库。只有原会话库时在原目录继续使用，保留附件和项目。旧模型只在同一账号、同一地址、同一模型有唯一匹配时重新绑定。其他情况在输入框上方重新选择，已有任务仍保留原版本。
- 在 **AI 模型配置 → 管理供应商** 点击 **刷新模型** 可更新本机目录。对话、审批和总结只用对话模型。工作流与剧情按任务列出文本、图片和视频模型。macOS 当前的视频生成支持 MiniMax-H3。旧工作流和剧情保存的模型编号失效时，在节点或剧情设置中重选并保存。

## 记忆范围与管理

总结模型在一次请求中生成会话摘要与可选的长期事实。旧模型返回纯文本时仍可保存会话摘要。Dream 在本机按来源、范围和事实名称归并重复的观察，保留更新的值，跳过过期项，同一时刻有冲突时等待更正。整理过程不另行请求模型。只有原文完整且摘要仍有效时才会使用派生事实。

- 会话事实属于当前线程。项目事实供同一项目的 Agent 使用。Agent 事实只在同一 Agent、同一项目分区内使用。未绑定项目的记录有独立分区。
- 在 Agent 的记忆管理界面可更正、撤销更正、固定、取消固定、降权、恢复优先级和遗忘。并发修改后请重新加载。更正优先于模型输出。由于证据按摘要批次绑定，更正或遗忘时，关联的旧摘要和其他共用证据的事实也可能退出召回。原始聊天记录仍可在历史中查看。
- 本机 SQLite 中的对话与归档是明文。建议启用 FileVault 或 BitLocker。不要把密钥粘贴到聊天正文中，正文可能包含用户主动输入的敏感信息。

## 旧历史

当前服务不再提供旧历史导出。已经保存在本机的只读归档不自动进入总结或同步队列。下线管理页面不会删除原来的聊天数据库和模型凭据。

## 可选的端到端加密同步

在 **AI 模型配置 → 加密记忆同步** 生成并离线保存恢复码，再确认启用。在另一设备登录同一账号并输入已有恢复码。恢复码只显示一次，丢失后服务端无法补发。每台设备都要单独配置模型密钥。启用后客户端约每分钟同步，也可以点击 **立即同步**。只有客户端运行时才会处理。

- 同步本机记忆中的对话正文、摘要、事实修改及遗忘标记。业务会话列表、运行检查点、附件、只读归档、工具权限、模型设置和供应商密钥不参与同步。同步恢复的是记忆和来源证据，另一台设备不会自动接管原任务。
- 恢复码含 256 位随机种子，分开派生注册授权密钥和 AES-256-GCM 密钥。各设备使用独立 Ed25519 私钥签名，设备凭据保存在系统密钥库。服务器仅持有账号、公开设备标识、验证公钥、游标、操作 ID、时间等元数据与密文。登录令牌由桌面端转发请求时使用。
- **断开本机** 清除本机同步凭据，保留本机记录。需要禁止其他设备继续访问时使用 **撤销**。撤销阻止后续访问，无法收回已下载内容或轮换已泄露的恢复码。当前同步日志是追加式存储，遗忘阻止后续自动召回，不物理清除已上传的历史密文。

## 服务端切换

1. 先备份数据库。使用 `memory_engine/backend` 下的 `cargo run --locked --bin migrate` 执行迁移，数据库连接从 `MEMORY_ENGINE_MIGRATION_DATABASE_URL` 或 `MEMORY_ENGINE_DATABASE_URL` 读取。0057 新增三张同步表。
2. 为同步实例配置 `MEMORY_ENGINE_DATABASE_URL`、`MEMORY_ENGINE_USER_SERVICE_BASE_URL`、`MEMORY_ENGINE_HOST`、`MEMORY_ENGINE_PORT`。运行 `memory_engine`。该进程只提供健康检查和登录鉴权的设备同步，不启动旧模型、任务队列、管理或历史导出接口。其他业务服务的登录和控制配置仍独立运行。
3. 网关通过 HTTPS 将 `/api/memory/device-sync` 转发到 `/api/memory-engine/v1/device-sync`。确保网关允许 14 MiB 请求，设备时钟与服务端相差不超过五分钟。生产环境不要记录鉴权头、恢复码和导入响应正文。启用纯同步不会移除旧服务器中的历史和已保存的密钥，旧凭据需要由用户另行撤销。

## 验证

使用临时目录和模拟供应商可验证最小路径，无需真实 Key。以下命令在仓库根目录运行。

```sh
cargo test --locked -p chatos_ai_runtime device_models
cargo test --locked -p chatos_device_policy -p chatos_memory_core
cargo test --locked -p chatos_local_agent_host --test device_summary_process
cargo build --locked -p chatos_local_agent_host
(cd clients/macos && CHATOS_REQUIRE_NATIVE_HOST_TESTS=1 swift test --filter 'DeviceModelTests|NativeLocalAgentHostLifecycleTests')
(cd clients/windows-react && npm run typecheck && npm test -- src/features/ai-model-settings)
(cd clients/windows-react/src-tauri && cargo test --locked --lib)
```

验证定时路径时，短对话等候 65 秒不会自动触发。可运行 `automatic_summary_uses_the_full_pending_window_before_batch_limits` 和 `below_threshold_never_runs_on_time_alone_and_forced_retry_keeps_its_intent` 两个测试，分别验证跨批累计和主动请求重试。真实 Host 的模拟供应商测试使用主动请求。

双设备与服务端验收使用本机 Docker 的临时 PostgreSQL、模拟登录验证器和两个独立 Host，不需要现有数据库或真实账号。运行前准备好 `postgres:17-alpine` 镜像和 Cargo 依赖。设置下方环境变量会一起串行运行依赖全局队列的 PostgreSQL 契约测试。

```sh
cargo build --locked -p chatos_local_agent_host
(cd memory_engine/backend && cargo build --locked --bin migrate --bin memory_engine)
CHATOS_REQUIRE_MEMORY_POSTGRES_TESTS=1 python3 clients/local_agent_host/tests/device_sync.py
```
