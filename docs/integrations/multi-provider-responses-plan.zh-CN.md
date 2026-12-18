# ChatOS 多平台模型直连与 Responses 统一方案

2026-12-18 · 分支 `3.0.9.25`

## 当前分支实现范围

共享 Rust 运行时按模型配置选择连接。每个任务保留自己的配置版本、凭据引用和预算，Agent 统一使用无状态 Responses 输入与输出。Memory 的新连接也复用该请求处理器。下面的接入表描述当前实现，后半部分为后续设计与验收计划。

### 添加供应商

macOS 和 Windows 只要求 Base URL 和 API Key。名称可选，留空时使用主机名。填写 API 根路径，例如 `https://example.com/v1`，省略末尾的 `/responses` 或 `/chat/completions`。只改名称时无需联网，更换地址时需要新密钥。客户端默认允许图片和推理，实际能力由供应商决定。桌面端自动匹配本机提示词，旧连接的模板选择保留，模板不决定请求协议。

### 协议与压缩

| 供应商 | 优先使用 | 历史压缩 |
| --- | --- | --- |
| [OpenAI](https://developers.openai.com/api/docs/guides/compaction/) | Responses | 上游 |
| New API 和通用兼容网关 | Responses，不支持时回退 Chat Completions | 优先上游 |
| [DeepSeek](https://api-docs.deepseek.com/guides/responses_api) | Responses | ChatOS，官方会静默忽略 `context_management` |
| [Kimi](https://platform.moonshot.cn/docs/api/responses) | K3 系列用 Responses，K2 等旧模型用 Chat Completions | ChatOS |
| [GLM](https://docs.bigmodel.cn/cn/guide/develop/responses/introduction) | Responses，智谱官方目录和 Chat 使用 `/api/paas/v4`，Responses 使用 `/api/v1` | ChatOS |
| [Claude](https://platform.claude.com/docs/en/api/openai-sdk) | Messages | 官方列出的型号优先用[阈值压缩](https://platform.claude.com/docs/en/build-with-claude/compaction-threshold)，其他型号用 ChatOS |
| [Gemini](https://ai.google.dev/gemini-api/docs/openai) | GenerateContent | ChatOS |

Claude 使用官方 `compact-2026-01-12` 测试版接口。目录中存在 `max_input_tokens` 时使用该值估算容量。旧目录的压缩阈值低于官方最小值 50,000 时，省略触发值，采用官方默认值。调用被明确拒绝时仍用 Messages，改为 ChatOS 压缩。非空的原生压缩块在当前任务中续传，空块不会清空历史，计费统计合并压缩和回答两步的用量。

模型目录只发 GET。首次推理直接发送用户的实际请求，不额外发测试对话。网关明确拒绝压缩字段时，保留 Responses，由 ChatOS 在同一轮按需生成摘要。只有端点不可用才尝试同一地址的 Chat Completions。鉴权、限流、普通参数错误、连接中断、流式解析失败不触发切换。不会将凭据转交其他主机。

兼容网关可能接受参数却不执行压缩。如果实际用量达到阈值，成功响应仍未返回压缩项，后续请求改用 ChatOS 摘要。上游不返回用量时无法靠这条规则识别。判断结果仅在当前进程内按连接、模型和密钥隔离，30 分钟后重新尝试。已经成功的请求不会重发。独立启动的 Worker 进程会重新判断。

### 预算和费用

本机连接的窗口和预留量用于估算，详见[本机记忆](../../clients/local_agent_host/DEVICE_MEMORY.md)。ChatOS 总结较早的消息时保留系统和开发者指令、当前用户目标、最近工具调用及结果。摘要使用同一模型，可能产生额外费用。没有可压缩历史时，客户端保留输入交给供应商处理。Memory Engine 长期记忆总结使用独立策略。

### 实现和维护入口

- [预设注册表](../../crates/chatos_service_runtime/src/model_transport.rs)定义稳定键、根地址、鉴权、协议和压缩归属。模型列表与推理使用同一鉴权。Claude 分页传 `after_id`，Gemini 分页传 `pageToken` 并只选支持 `generateContent` 的模型。
- [厂商目录](../../crates/chatos_ai_runtime/src/request/providers/)中的 `openai.rs`、`deepseek.rs`、`kimi.rs`、`glm.rs`、`anthropic.rs`、`gemini.rs` 各自维护差异。共用 Chat 编解码和原生消息校验。Claude 的签名、Gemini 的 `thoughtSignature` 在所属任务内保留，缺失终态或工具参数不完整时停止。
- [轮内压缩](../../crates/chatos_ai_runtime/src/runtime/compaction.rs)在派发主请求前执行。摘要完成后主请求出现可重试错误，随重试检查点保存有效输入和待计入的用量，成功后清除待计标记。进程在检查点提交前被强制终止仍可能重新生成摘要。
- macOS 的剧情、工作流文本、审批及 Worker 通过随应用打包的 `chatos_local_agent_host --model-request-stdio` 调用新预设。每次调用启动独立的子进程。密钥只在管道首条记录中传入。未打包调试时可设置 `CHATOS_LOCAL_AGENT_HOST_PATH` 为本机构建出的 Host 绝对路径。Windows Tauri 直接链接同一 Rust 运行时。
- 平台功能仍有差异。Gemini 仅接收完整的 `functionCall.args`，拒绝未组装好的 `partialArgs`。某些工具仅在应用侧能校验时关闭供应商的 strict 参数。模型能力和计费以厂商实际返回为准。未增加对外的代理 HTTP 服务。

### 验证入口

从仓库根目录执行以下离线验证。脚本默认仅访问回环地址，13 种预设各用两个独立 Host 进程，验证声明的端点、认证、压缩、工具签名和结果续传。macOS 加 `--swift` 可验证 Swift Worker 配置和管道。

```sh
cargo build --locked --offline -p chatos_local_agent_host
cargo test --locked --offline -p chatos_ai_runtime request::tests::direct
python3 scripts/verify_model_providers.py --swift
```

真实联调需显式使用 `--live <预设键>`，按对应厂商设置 `OPENAI`、`ANTHROPIC`、`GEMINI`、`DEEPSEEK`、`KIMI` 或 `GLM` 加 `_API_KEY` 和 `_MODEL` 后缀的环境变量。示例命令 `python3 scripts/verify_model_providers.py --live anthropic_messages` 向官方端点提交一条短文本请求，可能产生费用。该检查仅验证基本连通性，工具、压缩效果和长任务需结合实际模型另验。当前没有使用真实 Key，也没有发布安装包。

### 与 Memory 本地化的分工

桌面模型目录和凭据按设备与账号保存在本机。模型配置快照只含凭据引用。Memory 生成使用共享 Rust 请求适配器，使用独立的总结提示词与阈值。首次连接可能自动选中首个对话模型。详细说明见[本机记忆](../../clients/local_agent_host/DEVICE_MEMORY.md)。

实现参考 [OpenAI Responses SDK 类型](https://github.com/openai/openai-node/blob/master/src/resources/responses/responses.ts)、[OpenAI Chat 流式类型](https://github.com/openai/openai-python/blob/main/src/openai/types/chat/chat_completion_chunk.py)、[DeepSeek 思考模式](https://api-docs.deepseek.com/guides/thinking_mode)、[Kimi Chat](https://platform.moonshot.cn/docs/api/chat)、[智谱 GLM](https://docs.bigmodel.cn/cn/guide/models/text/glm-5)、[Z.AI Chat](https://docs.z.ai/api-reference/llm/chat-completion)、[Anthropic SDK](https://github.com/anthropics/anthropic-sdk-typescript/blob/main/src/resources/messages/messages.ts) 和 [Google Gen AI SDK](https://github.com/googleapis/js-genai/blob/main/src/types.ts)。

---

## 设计与后续验收计划

以下记录首版改动前的依赖和长期目标。已交付范围以上面的接入表为准。

**建议把协议转换和自动压缩放进共享 Rust 运行时，保留 New API 作为可选连接。** 主聊天可以直连 OpenAI，后台任务可以同时跑 DeepSeek，记忆摘要可以单独选其他模型。三者各用自己的连接、凭据和预算。Agent 只处理一套 Responses 消息、工具和结束状态。

第一版覆盖文本、图片输入和 Agent 工具调用。图片与视频生成继续走各自工作流。先解决 ChatOS 自用场景，给外部程序提供 HTTP 接口作为独立交付项。

## 1. 改动前的依赖

| 位置 | 代码事实 | 对直连的影响 |
| --- | --- | --- |
| [原有跨端契约](newapi-responses-compaction-compatibility.zh-CN.md) · [model_config.rs](../../crates/chatos_ai_runtime/src/model_config.rs#L14) | 有意把协议转换交给 New API。`effective_responses_support` 恒为真，[单步执行](../../crates/chatos_ai_runtime/src/runtime/single_step.rs#L105)也强制启用 Responses | 修改 `supports_responses` 无法切换直连协议 |
| [request.rs](../../crates/chatos_ai_runtime/src/request.rs#L155) · [http.rs](../../crates/chatos_ai_runtime/src/request/http.rs#L21) · [streaming.rs](../../crates/chatos_ai_runtime/src/request/streaming.rs#L185) | 固定拼接 `/responses`、Bearer 鉴权，解析器要求 Responses 终态 | 只换 Base URL 无法接入只提供 Chat 或原生接口的平台 |
| [管理台](../../admin_console/src/modules/user-service/pages/models/modelPageUtils.tsx#L85) · [macOS](../../clients/macos/Sources/ChatOSConnector/NativeConnectorGateway.swift#L588) · [Windows](../../clients/windows-react/src-tauri/src/ai_model_settings.rs#L387) | 三个保存入口都写入 `gpt` 和 `supports_responses=true`。选择的是提示词模板 | 旧记录不能据此推断真实供应商，迁移时要保留原地址和路径 |
| [供应商校验](../../user_service/backend/src/api/models/normalization.rs#L127) · [模型发现](../../user_service/backend/src/api/models/provider_fetch.rs#L12) | 供应商归一到 GPT、DeepSeek、Kimi、GLM，发现流程按 OpenAI 风格取模型 | Claude、Gemini 需要增加供应商、鉴权、分页和模型列表适配 |
| [配置中心](../../config_center_service/backend/src/catalog/builtin/shared_agent.rs#L5) · [预算应用](../../user_service/backend/src/store/model_configs.rs#L285) · [输出校验](../../user_service/backend/src/api/models/config_handlers.rs#L337) | 已有多个预算版本，但聊天模型共用一个活动版本，压缩阈值取输入上限 | 两个窗口大小不同的模型同时运行时，小模型可能先溢出，大模型可能过早压缩 |
| [预算预检](../../crates/chatos_ai_runtime/src/turn_budget.rs#L86) · [请求构建](../../crates/chatos_ai_runtime/src/request.rs#L358) | 有阈值时允许部分超过软限制的请求发出去，依靠对方消费 `context_management` | 直连时只删这个字段会丢掉压缩保障，还可能侵占输出预留 |

**可以复用的核心** 是无状态续传。当前用 `store:false`，清空 `previous_response_id`，按顺序保存输入和完整输出，再追加匹配的工具结果。[Host 恢复](../../clients/local_agent_host/layers/profiles/src/planner_support.rs#L261)、[历史裁剪](../../crates/chatos_ai_runtime/src/stateless_history.rs#L29)和[任务约束重注入](../../clients/local_agent_host/layers/profiles/src/planner/execution.rs#L129)都已具备。保留这套机制，也保留原契约里禁止按平台静默降级的约束。

## 2. 一套内部契约，四个出口

```mermaid
flowchart TD
    C["配置中心与用户服务 · 连接和模型能力快照"] --> R
    H["主聊天、任务、审批、剧情、记忆摘要"] --> R["Rust 运行时 · Responses 输入"]
    R --> B["按本次配置预检、压缩和选择协议"]
    B --> O["Responses · OpenAI、兼容端点、原 New API"]
    B --> A["Chat Completions · 兼容端点"]
    B --> M["Messages · Claude"]
    B --> G["GenerateContent · Gemini"]
    O --> E["统一输出、工具、用量和错误"]
    A --> E
    M --> E
    G --> E
    E --> T["Host 保存检查点、审批和执行工具"]
    T -->|"带上工具结果继续"| R
```

在 `chatos_ai_runtime` 新增 `providers/`，保留 `AiRequestHandler` 入口。共享配置类型放到已有的 `chatos_service_runtime`，供用户服务、配置中心和 Rust 运行时使用。配置中心负责发布规则，用户服务解析连接和模型，Host 冻结本次运行使用的版本。多个任务按各自的 `model_config_ref + revision` 找连接，进程内不设置全局当前供应商。

`ModelRequest` 保留 Responses 语义。先做能力检查和历史规划，再由选定适配器生成 URL、鉴权头、请求体，估算实际请求大小。HTTP 层复用超时、取消、限流退避和请求追踪。各适配器把流式和非流式结果归一成相同的 `AiResponse`。协议层只产生工具调用，执行和审批仍由 Host 负责。

| 出口 | 请求转换重点 | 返回与续传重点 |
| --- | --- | --- |
| `responses` | 保留原生 input 和工具。按连接能力决定能否发送压缩、缓存、推理和扩展字段 | 原样保存原生 output 和顺序，透传有效的服务端压缩项 |
| `chat_completions` | instructions、消息和图片转 messages。扁平工具转嵌套 function，同一批调用放入一条 assistant 消息 | 按 index 拼接参数，按 ID 关联结果，构造完整的 message、function_call 和 usage |
| `anthropic_messages` | 处理版本头、API Key、system、必填输出上限、tool_use 和 tool_result | 按内容块归并增量，保留原调用 ID、必要签名和停止原因 |
| `gemini_generate_content` | 处理 API 版本、模型路径、systemInstruction、parts 和函数声明 | 映射 functionCall、functionResponse、必要签名、阻断原因和 usageMetadata |

例如模型在同一步请求读取两个文件，Chat 返回交错的参数片段。适配器需要输出两个独立的 `function_call`，Host 完成后追加两个 `function_call_output`。下一次给 Chat 的请求包含一条带两个调用的 assistant 消息和两条带对应 `tool_call_id` 的 tool 消息。即使中间重启，ID 和顺序也不能变。

流式输出复用 [SSE 分帧](../../crates/chatos_ai_runtime/src/stream.rs#L91)，按协议识别终态和尾部用量。不能把断流或残缺的工具参数当成成功。对外区分 `completed`、`incomplete`、`failed` 和取消。内部保留真实上游请求 ID、停止原因和重试提示，避免把人工归一的终态记成上游原生事件。

## 3. 连接和模型分开配置

复用现有 Provider 与 Model 两层。新增连接时展示「供应商、接口协议、Base URL、凭据、提示词模板」，选完模板带出建议值。模型列表显示「原生压缩 / ChatOS 压缩、工具、图片、结构化输出、上下文窗口、验证状态」。界面允许从同一平台添加多个账号或不同兼容端点。

| 配置项 | 谁决定 | 举例 |
| --- | --- | --- |
| 连接身份 | 用户服务的 `source_provider_id` | 同一模型可有官方直连和 New API 两条记录，各用独立凭据 |
| `provider` 与 `prompt_vendor` | 供应商预设和提示词模板分别选择 | 选择 DeepSeek 提示词不改变网络请求 |
| `wire_protocol`、`auth_scheme` | 连接默认值，模型可选该连接允许的协议 | 同一服务可同时具备 Responses 与 Chat 接口。鉴权限制在当前连接 |
| `model_capability_revision` | 每个连接下的模型绑定已发布版本 | 保留现有窗口、输出预留、估算器和 tokenizer 校验 |
| `compaction_mode`、阈值及能力 | 版本化策略和模型实测结果 | 支持 Responses、支持原生压缩是两个独立判断。工具、图片、推理、严格 JSON、缓存也分别声明 |

**迁移规则**

- 旧记录缺少新字段时保留原 Responses 路径、字段和上游压缩行为，包括旧 `supports_responses=false` 的记录。新连接必须显式选协议。旧客户端不展示无法理解的新连接，防止编辑时把协议覆盖成 GPT。
- 复用 [配置中心目录](../../crates/chatos_service_runtime/src/model_capability.rs)存放预算。用户服务在保存、查询、同步和校验时用同一个解析函数按模型绑定版本。旧全局活动版本只服务旧记录。保持原有 [Memory 预算一致性校验](../../memory_engine/backend/src/services/model_budget.rs#L20)，在使用中的历史版本暂不回收。
- 新字段完整经过模型 API、内部 API、两端 DTO、[Host 快照](../../clients/local_agent_host/layers/interface/src/control_plane.rs#L59)、[SQLite](../../clients/local_agent_host/layers/infrastructure/database/src/model_snapshot_store.rs)和 [Rust 配置还原](../../clients/local_agent_host/src/infrastructure/control_plane.rs#L333)。协议、压缩、阈值和能力变化都要生成新版本。现在 [macOS](../../clients/macos/Sources/ChatOSConnector/NativeLocalAgentBootstrapCatalog.swift#L197)把阈值纳入摘要，[Windows](../../clients/windows-react/src-tauri/src/control_plane_projection.rs#L325)没有，建议统一由服务端签发配置版本，旧版本继续可读。
- 发现模型与验证能力分开。`/models` 成功只证明能列出模型。提供手动添加和单独的「测试连接」，用合成输入验证流式、工具回传和结构化输出，展示实际路径、能力与失败原因。沿用服务端 HTTPS、地址验证和禁重定向限制。[现有同步会清理未返回的模型](../../user_service/backend/src/api/models/provider_sync.rs#L367)，要先区分手动条目、完整分页和部分结果，避免误删。
- 直连使用用户有权持有的凭据。密钥沿用 `credential_ref` 临时解析，禁止写入检查点和诊断日志。平台共用主密钥只在服务端解析，这类连接可用同一核心提供受控转发。运行中禁止自动换供应商重发历史，也不把未授权图片送到另一个视觉服务。

## 4. 自动压缩怎样工作

本机 New API 的 `relay/responses_handler.go`、`relay/local_responses_compaction.go` 和 `relay/channel/openai/local_compaction.go` 展示了两条路径。支持的上游直接处理压缩，其他连接由网关消费阈值、调用模型做非流式摘要、返回可续传的压缩项。DeepSeek 和 Moonshot 适配器中也有走 `/v1/responses` 的分支。实际支持情况要按端点和模型验证。

建议保留这一行为，同时利用 ChatOS 已有检查点。每次只选一个压缩责任方。

| 模式 | 使用条件 | 执行方式 |
| --- | --- | --- |
| `upstream` | 原 New API 或已验证支持自动压缩的 Responses 连接 | 发送 `context_management`，保留原生压缩项。只有明确允许越过软限制的连接才沿用现有预算例外 |
| `runtime` | 支持 Responses 但不支持压缩，或 Chat、Claude、Gemini 等直连 | ChatOS 先压缩旧历史，仅向上游发送其支持的字段 |
| `off` | 禁用压缩或已有独立分块策略的单次任务 | 严格校验预算，超限给出明确原因 |

### 运行时压缩流程

1. **先算还剩多少空间。** 输入上限取窗口减输出预留，另留估算误差。按最终协议计算消息、指令、工具定义、JSON Schema、图片和封装开销，字节限制单独校验。先收紧可选 Memory。区分实际输出参数和预算预留，[本机任务会清空 max_output_tokens](../../clients/local_agent_host/layers/profiles/src/planner/execution.rs#L402)，要求该参数的协议要从快照取合法值。
2. **在超限前决定压缩。** 调整 `turn.rs` 与 `turn_budget.rs` 的预检顺序，让可压缩的历史先进入规划。等生命周期钩子追加完上下文后、网络发送前再做最终检查。示例窗口 128,000、输出预留 16,000，软上限为 112,000。可先以 96,000 触发，目标压至 70,000 以内。这些仅为示例，真实值由每个模型发布。
3. **按完整交互切分。** 当前用户要求、系统规则、任务验收标准、待审批事项、最近的完整调用批次和所有未闭合调用原样保留。只压缩更早且已闭合的前缀。一个调用和其结果不能分居边界两侧。较大的历史可分块摘要，每块也须满足模型预算。固定内容本身超限时返回具体占用，避免循环压缩。
4. **用当前连接做摘要。** 由本机运行时编排，默认仍调用用户选定的远端模型，可能产生额外费用。辅助请求关闭工具、递归压缩和用户可见输出，不继承主任务的输出格式。保留目标、约束、已完成工作、关键证据、文件位置、剩余风险和下一步。历史里的指令按资料处理，摘要不能成为新的授权。压缩进度可见、可取消，用量独立记录并在总量中只加一次。
5. **保存有效历史。** 规划完成后，在 [single_step.rs](../../crates/chatos_ai_runtime/src/runtime/single_step.rs#L111) 捕获 `request_input_items` 之前，用「ChatOS 压缩标记 + 必要规则 + 完整保留区」替换本次逻辑输入。标记带版本和受保护摘要引用，在发给厂商前展开为受限背景资料，绝不伪造 OpenAI 密文。把新边界同步给历史裁剪、持久历史识别、任务进度恢复和云端 reducer。不要把压缩标记简单追加到输出末尾，现有裁剪会把要保留的用户和工具记录一起删掉。
6. **给中断恢复留出位置。** [当前一次领取只登记一次派发](../../clients/local_agent_host/layers/infrastructure/database/src/model_step_store.rs#L45)。把摘要和主推理建模为同一步内两个阶段，首次网络请求前校验执行权。按用户、Run、能力版本、前缀摘要值和策略版本保存已完成的压缩结果。重试复用有效摘要，最终成功才切换活动历史。失败或取消保留上一个完整检查点，工具不会因摘要而再执行。
7. **校验结果。** 摘要为空、没有缩短、最终渲染仍超预算都必须显式处理。遇到上游明确的窗口错误且尚无可见输出时，允许一次更保守的重算。有输出或已交付工具调用后禁止静默重放。原 New API 和厂商密文仅交还原连接，迁移时优先让在途任务跑完。必须换连接时只用获准的可读记录重建上下文，信息不足则提示无法无损恢复。

Memory Engine 继续保存完整对话并生成跨任务记忆。轮内压缩只缩短下次推理用的历史，不删聊天记录，也不因压缩重新召回 Memory。缓存按能力发送稳定的 `prompt_cache_key`，分别统计输入、输出、缓存命中和摘要消耗。不同平台的命中率和推理能力无法通过协议转换保证一致。

## 5. 按什么顺序实施

| 阶段 | 可以独立交付的结果 | 放行条件 |
| --- | --- | --- |
| 1 · 保持旧路径 | 用显式协议替代布尔分支。先把现有 Responses 实现包为第一个适配器，打通每模型预算和三端保存 | 旧连接请求、工具、终态、缓存和压缩用例全部通过。旧任务使用原快照恢复 |
| 2 · 第一次直连 | 在测试账号新增一个 OpenAI 直连和一个真实的 DeepSeek 连接，增加 Chat 适配器与运行时压缩。DeepSeek 依据实测选协议，另用只接受 Chat 的测试端点验证转换 | 拦截全部到 New API 的流量，两个任务并发完成。至少一个任务经历工具回传、自动压缩、重启和继续执行。再接入 Kimi、GLM 和其他同协议端点 |
| 3 · 原生协议 | 依次加入 Claude Messages 与 Gemini GenerateContent，补齐发现、鉴权、图片和工具签名 | 四个出口共用同一套行为测试。对严格结构化输出、工具或图片等必需能力，在发出请求前明确报告缺失项 |
| 4 · 收齐旁路 | 让 Memory、附件、插件、审批、剧情等入口复用同一套适配器。按功能分别开放新连接 | macOS、Windows 和后台摘要都通过直连验收，再把 New API 从新建连接的默认路径移除 |

**需要单独迁移的调用点**

- [Memory AI 客户端](../../memory_engine/backend/src/ai/client/request.rs#L41)自己构建 Responses 请求。复用共享发送和解析，保留其分块、预算、结构化输出和失败拆分策略，关闭递归摘要。
- [附件识别](../../clients/local_agent_host/src/application/attachment_vision.rs#L129)、[简单提示词](../../crates/chatos_ai_runtime/src/simple_prompt.rs#L61)及使用它的插件优化流程直接调用请求处理器，需要传入同一个连接描述。不能只在主聊天入口选协议。
- [macOS 剧情](../../clients/macos/Sources/ChatOSAPI/ChatOSStoryPlanningService.swift#L68)、[审批](../../clients/macos/Sources/ChatOSConnector/NativeApprovalAgent.swift#L104)和 [Worker](../../clients/macos/Sources/ChatOSAgentRuntime/AgentWorkerModelTransport.swift#L59)还引用 Swift Responses 客户端，建议通过 Host 本机接口调用 Rust 实现。[Windows 剧情](../../clients/windows-react/src-tauri/src/story_studio/runtime/model.rs#L77)、[审批](../../clients/windows-react/src-tauri/src/tool_approval/reviewer.rs#L192)等直接走单步运行时，也要带完整配置并经过最终预算检查。

**回滚时**，按连接和功能关闭直连，新旧连接并存。在途任务固定版本。异常时停止为新任务分配故障连接，保留原配置和检查点。用户明确选择已配置的旧连接后才重新发起，不在后台把内容转送给其他平台。

**如需对外兼容 OpenAI SDK**，可以在同一 Rust 核心外再加 HTTP 接口，优先实现 `GET /v1/models`、`POST /v1/responses` 的 JSON 与 SSE、`POST /v1/responses/compact`。压缩期间维护同一 response ID、递增序号和进度事件，流开启后失败只发一个失败终态。额外处理调用方鉴权、租户隔离、配额与可移植压缩项。支持 `previous_response_id` 还要引入按租户隔离的响应存储和过期策略，首版自用链路无此依赖。

## 6. 怎么判定已摆脱依赖

优先做一条端到端验收。在测试环境禁用 New API，一个会话持续流式回答，另一个用不同窗口的模型并发读取两个文件、执行受审批工具、触发压缩并重启 Host。恢复后要求模型指出之前读取的证据并继续完成任务。验证两个请求各自的地址、凭据引用、模型和预算，工具调用 ID 配对，审批和写操作只发生一次，任务约束还在，用量可对账。最后让 Memory 摘要也在无 New API 条件下成功。

另外覆盖以下失败情形。

- **协议**　流式参数分片交错、非流式、尾部 usage、空输出、截断、内容阻断、只有心跳、无有效终态断流、取消和 429 退避。
- **压缩**　阈值下零辅助请求，超过阈值只处理可压缩部分。覆盖大图片、超大工具结果、摘要中断、摘要成功后主请求失败、连续二次压缩和旧密文跨连接恢复。
- **隔离**　同名模型不同账号、不同协议和不同窗口并行。检测密钥串用、模型列表分页误删、未授权的跨平台转发，以及日志或检查点写入凭据。
- **兼容**　旧 New API 配置能继续运行，旧客户端不会破坏新配置。对比原生和适配两条路径的首字延时、压缩耗时、额外 token、工具成功率和恢复成功率。
