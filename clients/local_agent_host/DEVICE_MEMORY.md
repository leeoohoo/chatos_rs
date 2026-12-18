# 桌面端本机记忆

本机模式在 macOS 和 Windows 共用 Rust Local Agent Host。会话写入、历史查询、召回和线程总结使用本机 SQLite。模型请求由客户端直接发往所填的供应商。在线模型会收到生成所需的对话内容，仍可能计费。

## 启用与配置

1. 在 **AI 模型配置** 打开 **下次启动使用本机记忆和本机密钥（独立会话库）**。macOS 的开关在 **管理供应商** 里。完整退出客户端，再重新启动。开发时也可在启动应用前设置 `CHATOS_MEMORY_LOCAL=1`。
2. 确认页面显示已启用本机记忆，再添加供应商。只填写 **Base URL** 和 **API Key**。例如使用支持 OpenAI 接口的 New API 时，根地址 `https://api.example.com` 和 `https://api.example.com/v1` 均可。反向代理带有自定义路径时，填写完整的 API 前缀。仅允许 HTTPS 或本机回环 HTTP。
3. 保存后客户端自动读取模型列表，首次连接将第一个可用的对话模型设为总结模型。可在 **默认模型** 更换或清空总结模型。供应商的返回顺序和可用额度可能变化，自动选择不保证最低价格。

供应商需要提供兼容的模型目录。自动模式识别常用官方域名，其他地址默认按 Chat Completions 处理。支持其他协议的代理可在高级设置选择协议。列表读取失败时保留原配置，不会把 Key 交给 ChatOS 服务端重试。更换地址或协议需要重新输入 Key。

上下文窗口、输出预留以及压缩阈值都由客户端计算。优先使用目录声明的限制。只返回模型 ID 时，默认按 32,768 token 的窗口、4,096 token 的输出预留计算。这是请求预算，实际限制由供应商决定。

## 运行与存储

- macOS 使用钥匙串，Windows 使用凭据管理器。每个账号、连接、协议和地址有独立的凭据引用。同一连接下的多个模型共用 Key。不要把凭据放入 URL、启动参数或日志。
- 本机模式使用独立的会话数据库，旧记录与旧服务端密钥保留原状。切换模式后不能跨模式恢复已绑定的 Agent 任务。需要查看旧库时可关闭开关并重启。**旧模式下新增供应商仍会把配置提交给旧服务。**
- 新记录进入持久队列，通常在约 60 秒后到期。Host 每 15 秒检查一次，只有包含用户和助手消息的本机完整轮次才参与总结。总结串行执行，失败后延迟重试。退出期间暂停，重新启动后继续处理。其他客户端或服务端无需保管此 Key。
- 记忆中保存对话正文和来源标识。工具执行状态、附件授权和模型内部续传数据留在运行记录中。审批、群聊和剧情等原生入口通过 Host 访问记忆。Windows 剧情从本机检查点重建当前运行的工具历史。
- 本机模式仍使用原有账号登录与应用控制配置。本机模型目录当前只导入对话模型。依赖图像或视频模型的创作功能及云端事实管理在此模式受限。不会为了这些功能回读云端个人 Key。

## 验证与后续工作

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

本阶段保留旧模式。客户端已具备加密事件封装、幂等导入和冲突处理的基础代码，尚未接通多设备同步服务。旧历史迁移、设备授权与密钥恢复、项目和 Agent 分层汇总、Dream 及本机事实管理仍待完成。
