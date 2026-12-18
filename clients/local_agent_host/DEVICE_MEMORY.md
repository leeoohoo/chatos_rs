# 桌面端本机记忆

本机模式在 macOS 和 Windows 共用 Rust Local Agent Host。会话写入、历史查询、召回和线程总结使用本机 SQLite。模型请求由客户端直接发往所填的供应商。在线模型会收到生成所需的对话内容，仍可能计费。

## 启用与配置

1. 新安装的客户端默认使用本机记忆。有旧会话库的客户端保留原模式。升级用户可在 **AI 模型配置** 打开 **下次启动使用本机记忆和本机密钥（独立会话库）**。macOS 的开关在 **管理供应商** 里。切换模式后完整退出客户端，再重新启动。开发时也可在启动应用前设置 `CHATOS_MEMORY_LOCAL=1`。
2. 确认页面显示已启用本机记忆，再添加供应商。只填写 **Base URL** 和 **API Key**。例如使用支持 OpenAI 接口的 New API 时，根地址 `https://api.example.com` 和 `https://api.example.com/v1` 均可。反向代理带有自定义路径时，填写完整的 API 前缀。仅允许 HTTPS 或本机回环 HTTP。
3. 保存后客户端自动读取模型列表，首次连接将第一个可用的对话模型设为总结模型。可在 **默认模型** 更换或清空总结模型。供应商的返回顺序和可用额度可能变化，自动选择不保证最低价格。

供应商需要提供兼容的模型目录。自动模式识别常用官方域名，其他地址默认按 Chat Completions 处理。支持其他协议的代理可在高级设置选择协议。列表读取失败时保留原配置，不会把 Key 交给 ChatOS 服务端重试。更换地址或协议需要重新输入 Key。

上下文窗口、输出预留以及压缩阈值都由客户端计算。优先使用目录声明的限制。只返回模型 ID 时，默认按 32,768 token 的窗口、4,096 token 的输出预留计算。这是请求预算，实际限制由供应商决定。

## 运行与存储

- macOS 使用钥匙串，Windows 使用凭据管理器。每个账号、连接、协议和地址有独立的凭据引用。同一连接下的多个模型共用 Key。不要把凭据放入 URL、启动参数或日志。
- 本机模式使用独立的会话数据库，旧记录与旧服务端密钥保留原状。切换模式后不能跨模式恢复已绑定的 Agent 任务。需要查看旧库时可关闭开关并重启。**旧模式下新增供应商仍会把配置提交给旧服务。**
- 新记录进入持久队列，通常在约 60 秒后到期。Host 每 15 秒检查一次，只有包含用户和助手消息的本机完整轮次才参与总结。总结串行执行，失败后延迟重试。退出期间暂停，重新启动后继续处理。其他客户端或服务端无需保管此 Key。
- 记忆中保存对话正文和来源标识。工具执行状态、附件授权和模型内部续传数据留在运行记录中。审批、群聊和剧情等原生入口通过 Host 访问记忆。Windows 剧情从本机检查点重建当前运行的工具历史。
- 本机模式仍使用原有账号登录与应用控制配置。本机模型目录当前只导入对话模型。依赖图像或视频模型的创作功能在此模式受限。不会为了这些功能回读云端个人 Key。

## 记忆范围与管理

总结模型在一次请求中生成会话摘要与可选的长期事实。旧模型返回纯文本时仍可保存会话摘要。Dream 在本机按来源、范围和事实名称归并重复的观察，保留更新的值，跳过过期项，同一时刻有冲突时等待更正。整理过程不另行请求模型。只有原文完整且摘要仍有效时才会使用派生事实。

- 会话事实属于当前线程。项目事实供同一项目的 Agent 使用。Agent 事实只在同一 Agent、同一项目分区内使用。未绑定项目的记录有独立分区。
- 在 Agent 的记忆管理界面可更正、撤销更正、固定、取消固定、降权、恢复优先级和遗忘。并发修改后请重新加载。更正优先于模型输出。由于证据按摘要批次绑定，更正或遗忘时，关联的旧摘要和其他共用证据的事实也可能退出召回。原始聊天记录仍可在历史中查看。
- 本机 SQLite 中的对话与归档是明文。建议启用 FileVault 或 BitLocker。不要把密钥粘贴到聊天正文中，正文可能包含用户主动输入的敏感信息。

## 旧历史迁移

升级旧版 Memory 服务，并在切换到纯同步服务之前，在本机模式的 **AI 模型配置 → 本机历史归档** 中点击 **导入旧历史** 并确认。该操作需要在线登录。服务从当前用户的 `chatos` 来源导出符合条件的普通用户和助手消息。跳过已撤回、隐藏、归档线程、受遗忘保护、工具和结构化载荷等内容，单条正文最大 512 KiB。附件、运行授权、旧摘要、供应商及其密钥不迁移。

导入过程校验账号、来源、排序、总数和 SHA-256 清单。中断或校验失败时，原本机归档仍可使用。重新导入会在全部校验通过后替换该账号的归档。旧服务上的记录保持不变。可在本机搜索正文或会话 ID。归档只用于查阅，不恢复任务、自动加入上下文、触发模型计费或进入同步队列。

## 可选的端到端加密同步

在 **AI 模型配置 → 加密记忆同步** 生成并离线保存恢复码，再确认启用。在另一设备登录同一账号并输入已有恢复码。恢复码只显示一次，丢失后服务端无法补发。每台设备都要单独配置模型密钥。启用后客户端约每分钟同步，也可以点击 **立即同步**。只有客户端运行时才会处理。

- 同步本机记忆中的对话正文、摘要、事实修改及遗忘标记。业务会话列表、运行检查点、附件、只读归档、工具权限、模型设置和供应商密钥不参与同步。同步恢复的是记忆和来源证据，另一台设备不会自动接管原任务。
- 恢复码含 256 位随机种子，分开派生注册授权密钥和 AES-256-GCM 密钥。各设备使用独立 Ed25519 私钥签名，设备凭据保存在系统密钥库。服务器仅持有账号、公开设备标识、验证公钥、游标、操作 ID、时间等元数据与密文。登录令牌由桌面端转发请求时使用。
- **断开本机** 清除本机同步凭据，保留本机记录。需要禁止其他设备继续访问时使用 **撤销**。撤销阻止后续访问，无法收回已下载内容或轮换已泄露的恢复码。当前同步日志是追加式存储，遗忘阻止后续自动召回，不物理清除已上传的历史密文。

## 服务端切换

1. 先备份数据库。使用 `memory_engine/backend` 下的 `cargo run --locked --bin migrate` 执行迁移，数据库连接从 `MEMORY_ENGINE_MIGRATION_DATABASE_URL` 或 `MEMORY_ENGINE_DATABASE_URL` 读取。0057 新增三张同步表。保留旧模式直到需要迁移的用户完成导入。
2. 对纯同步实例设置 `MEMORY_ENGINE_SYNC_ONLY=1`，并配置 `MEMORY_ENGINE_DATABASE_URL`、`MEMORY_ENGINE_USER_SERVICE_BASE_URL`、`MEMORY_ENGINE_HOST`、`MEMORY_ENGINE_PORT`。运行 `memory_engine`。该进程只提供健康检查和登录鉴权的设备同步，不启动旧模型、任务队列、管理或历史导出接口。其他业务服务的登录和控制配置仍独立运行。
3. 网关通过 HTTPS 将 `/api/memory/device-sync` 转发到 `/api/memory-engine/v1/device-sync`。旧模式还提供 `/api/memory/device-history`。确保网关允许 14 MiB 请求，设备时钟与服务端相差不超过五分钟。生产环境不要记录鉴权头、恢复码和导入响应正文。启用纯同步不会移除旧服务器中的历史和已保存的密钥，旧凭据需要由用户另行撤销。

## 验证

使用临时目录和模拟供应商可验证最小路径，无需真实 Key。以下命令在仓库根目录运行。

```sh
cargo test --locked -p chatos_ai_runtime device_models
cargo test --locked -p chatos_memory_core
cargo test --locked -p chatos_local_agent_host --test device_summary_process
cargo build --locked -p chatos_local_agent_host
(cd clients/macos && CHATOS_REQUIRE_NATIVE_HOST_TESTS=1 swift test --filter 'DeviceModelTests|NativeLocalAgentHostLifecycleTests')
(cd clients/windows-react && npm run typecheck && npm test -- src/features/ai-model-settings)
(cd clients/windows-react/src-tauri && cargo test --locked --lib)
```

真实 New API 的单机验收使用了临时 SQLite 和虚构对话。直接填写根地址和 Key 后发现 17 个对话模型，约 65 秒后写入总结，重启后通过摘要召回测试标记。没有修改用户的供应商配置。

双设备与服务端验收使用本机 Docker 的临时 PostgreSQL、模拟登录验证器和两个独立 Host，不需要现有数据库或真实账号。运行前准备好 `postgres:17-alpine` 镜像和 Cargo 依赖。设置下方环境变量会一起串行运行依赖全局队列的 PostgreSQL 契约测试。

```sh
cargo build --locked -p chatos_local_agent_host
(cd memory_engine/backend && cargo build --locked --bin migrate --bin memory_engine)
CHATOS_REQUIRE_MEMORY_POSTGRES_TESTS=1 python3 clients/local_agent_host/tests/device_sync.py
```
