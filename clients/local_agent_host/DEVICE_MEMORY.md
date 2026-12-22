# 桌面端本机记忆

本机模式在 macOS 和 Windows 共用 Rust Local Agent Host。会话写入、历史查询、召回和线程总结使用本机 PostgreSQL。模型请求由客户端直接发往所填的供应商。在线模型会收到生成所需的对话内容，仍可能计费。

## 启用与配置

1. 在桌面客户端的 **AI 模型配置** 中添加供应商，填写 **Base URL** 和 **API Key**。例如支持 OpenAI 接口的 New API 可以填写 `https://api.example.com` 或 `https://api.example.com/v1`。反向代理带有自定义路径时，填写完整的 API 前缀。仅允许 HTTPS 或本机回环 HTTP。
2. 保存后确认 **默认模型** 中的总结模型。首次连接可能自动选中第一个可用的对话模型，供应商返回顺序不代表价格。未指定总结模型时 Host 不启动后台总结任务。

供应商需要提供兼容的模型目录。客户端自动识别协议和提示词，默认允许图片和推理。支持 Responses 的连接优先使用 Responses，兼容网关明确不支持时才改用 Chat Completions。列表读取失败时保留原配置，不会把 Key 交给 ChatOS 服务端重试。更换地址需要重新输入 Key。

### 直连请求和上下文

只需填写模型地址和 Key。[OpenAI 的模型列表接口](https://developers.openai.com/api/reference/resources/models/methods/list/)不保证提供窗口。目录只给出 ID 时，窗口保持未知。客户端不按名称推断窗口、不做固定输出预留，也不再使用旧目录自动生成的预算。原有连接、凭据、模型选择和已保存的推理档位保留。旧版目录没有记录数值来源，若需要使用供应商公布的容量，请刷新模型。

- 没设置就省略输出上限、温度和推理强度。不自动添加压缩阈值、缓存键或工具选择策略。流式传输、工具定义、结构化输出和 Responses 的 `store=false` 按功能需要保留。
- Anthropic 原生 Messages 要求 `max_tokens`，仅用明确设置的值或供应商声明的最大输出。旧目录缺少该信息时先刷新。若原生供应商仍未提供，调用会提示缺少必填值。通过兼容网关使用普通 Responses 或 Chat Completions 时不套用这个要求。
- 目录有明确输入容量时，只在本机估算超过该值时尝试压缩。窗口未知时原样发送。若接口用 HTTP 400、413 或 422 明确拒绝超长上下文，且此前未压缩，客户端可把较早的历史压缩后再发一次。始终保留当前目标和最新一批工具调用及结果。没有可压缩的历史、摘要没有缩短或再次超限时，返回错误。不会重新执行工具。
- 附件、工具结果、记忆传输和本机通信的容量保护单独生效。模型请求不会携带这些本机数值。

## 什么条件会触发总结

macOS 与 Windows 共用 [device-policy.json](../../crates/chatos_device_policy/device-policy.json)。Rust 在编译时嵌入这份文件，改动后需重新构建客户端。模型选择、凭据和服务端密钥都不写入这份文件。

- **常规触发**。目录提供输入容量时，累计待总结量达到该容量才执行。目录只给 ID 时，按已有同步批次装满 64 个完整轮次才常规总结。没有把 64 轮用作前台压缩条件。
- **累计范围**。同一账号、来源、线程和项目分区下，仅统计本机产生、未被摘要覆盖、未被屏蔽且包含用户和助手消息的完整轮次。按角色与文本 JSON 的 UTF-8 字节数除以 3 向上取整。
- **提前触发**。显式请求总结或组装记忆时原文放不下并标记 `needs_compaction`，可提前请求总结。仍检查本地来源和完整轮次。
- **单批限制**。每批最多 64 轮，已知容量时扣除系统提示词的估算开销，不固定预留输出或额外扣减 512 token。上游明确拒绝超长输入时，将本批缩至较早的一半完整轮次再试。最多缩到一轮，未送出的轮次保留原文。每份摘要最多取 16 条事实。
- **调度**。新消息通常在 60 秒后进入检查，Host 每 15 秒轮询，生成请求超时 90 秒，任务租约 300 秒，失败后通常延迟 60 秒重试。未达阈值时保留原文，等待新增消息或主动请求。一次只处理一个任务。

## 运行与存储

- macOS 使用钥匙串，Windows 使用凭据管理器。每个账号、连接、协议和地址有独立的凭据引用。同一连接下的多个模型共用 Key。不要把凭据放入 URL、启动参数或日志。
- 记忆中保存对话正文和来源标识。工具执行状态、附件授权和模型内部续传数据留在运行记录中。审批、群聊和剧情等原生入口通过 Host 访问记忆。Windows 剧情从本机检查点重建当前运行的工具历史。
- 客户端首次启动即创建全新的本机 PostgreSQL 库。旧库不会被读取、导入或删除。运行时目录、权限和备份步骤见[桌面 PostgreSQL](../../crates/chatos_desktop_postgres/README.md)。
- 在 **AI 模型配置 → 管理供应商** 点击 **刷新模型** 可更新本机目录。对话、审批和总结只用对话模型。工作流与剧情按任务列出文本、图片和视频模型。macOS 当前的视频生成支持 MiniMax-H3。旧工作流和剧情保存的模型编号失效时，在节点或剧情设置中重选并保存。

## 记忆范围与管理

总结模型在一次请求中生成会话摘要与可选的长期事实。旧模型返回纯文本时仍可保存会话摘要。Dream 在本机按来源、范围和事实名称归并重复的观察，保留更新的值，跳过过期项，同一时刻有冲突时等待更正。整理过程不另行请求模型。只有原文完整且摘要仍有效时才会使用派生事实。

- 会话事实属于当前线程。项目事实供同一项目的 Agent 使用。Agent 事实只在同一 Agent、同一项目分区内使用。未绑定项目的记录有独立分区。
- 在 Agent 的记忆管理界面可更正、撤销更正、固定、取消固定、降权、恢复优先级和遗忘。并发修改后请重新加载。更正优先于模型输出。由于证据按摘要批次绑定，更正或遗忘时，关联的旧摘要和其他共用证据的事实也可能退出召回。原始聊天记录仍可在历史中查看。
- 本机 PostgreSQL 中的对话与归档是明文。建议启用 FileVault 或 BitLocker。不要把密钥粘贴到聊天正文中，正文可能包含用户主动输入的敏感信息。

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
