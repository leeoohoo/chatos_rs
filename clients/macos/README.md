# ChatOS Swift

ChatOS 的正式原生 macOS 客户端。主工作区使用 SwiftUI 实现，不嵌入 Web 前端。

## 运行

```bash
swift run ChatOSSwift
```

通过 `swift run` 启动时默认使用 `local`，打包后的 App 默认使用 `production`。API 与 Local Connector 地址统一定义在 `Info.plist` 的 `ChatOSDeploymentProfiles` 中，只能通过单一 `CHATOS_DEPLOYMENT_PROFILE` 选择整套环境，避免两个地址被分别覆盖后形成混合配置。非 production 环境的本机状态与密钥按 profile 隔离。客户端只使用网关协议，不加载或嵌入 Web 前端。

要求 macOS 14+ 与 Swift 6.2+。

需要生成可双击运行、具有稳定 Bundle ID 的 Debug App 时：

```bash
./scripts/package-debug-app.sh
open .build/debug/ChatOS.app
```

Debug 与 Release 产物分别位于 `.build/debug/` 和 `.build/release/`，调试构建不会覆盖待发布客户端。

## 当前能力

- 原生资源侧栏与项目四个工作区。
- per-session 聊天状态、稳定 Turn 合并与正常消息输入框。
- 主会话通过 Local Agent Host 读取本机历史，按事件刷新发生变化的对话轮次。
- 原生登录页、启动 Token 校验与 macOS Keychain 安全存储。
- Requirement 执行规划与实时任务 DAG。
- 跟随会话上下文的 Computer Use / Browser MCP 画中画容器。
- 原生 Local Connector 管理、工作区授权、MCP/Skill/Plugin 目录与权限状态。
- 支持带本地 HTTP Runtime 的原生插件应用，并按用户和项目隔离运行数据。
- 原生项目目录、全文搜索、带行号与语法高亮的查看/编辑器。
- 本机代码导航：符号引用、定义跳转与 `⌘[` 返回历史。
- 原生项目运行配置、可展开实时日志与独立设置窗口。
- 全局快速搜索、剪贴板历史、区域/窗口/长截图、图片标注与屏幕录制。
- 可选的全局桌面宠物与悬浮交互。
- 设置中可统一调整应用字体大小。

代码导航目前采用按需本机索引和语言声明规则，不常驻扫描项目。它覆盖常见语言并提供快速降级导航；需要 IDE 级类型推断时，可在现有分层上继续接入对应语言的 LSP。

## 账号与后台任务

`AppModel` 负责界面状态和账号切换。后台任务由各自的协调器启动和停止。

- `AgentHostLifecycleCoordinator` 管理 Host 启停、健康检查、崩溃重试和配置同步。同一账号复用正在进行的启动。切换账号时，下一次启动等待上一次关闭完成。
- `AccountLoadCoordinator` 分别管理工作区、插件和远程连接的加载。每次刷新都会使上一次请求失效。`ConversationCoordinator` 管理会话缓存和项目会话准备任务。
- `ConnectorLifecycleCoordinator` 管理休眠和唤醒后的重连。`VisualSessionMonitor` 管理画面轮询和变更订阅。
- `AgentRuntimeCoordinator` 管理心跳、消息处理和执行恢复。`AgentArtifactStorageCoordinator` 管理产物保存。
- `TemporaryFileMaintenanceCoordinator` 在退出登录后保留本机临时文件维护，应用退出时停止。`LanguagePreferencesCoordinator` 取消过期的读取和保存，防止迟到的加载结果覆盖用户刚修改的语言选择。

## 验证

```bash
swift build
swift test
```

项目终端的 Docker 集成测试需要启动本机 Docker Desktop，预先准备 `nginx:1.30-alpine` 和 `redis:7-alpine`，并确保 `10.248.189.0/26` 不与本机已有 Docker 网络重叠。在 `clients/macos` 下执行

```bash
python3 scripts/test-project-docker.py
```

脚本创建随机命名的临时项目，验证实时输入、文件传输、只读预演、同端口服务替换、镜像标签和数据卷清理。退出时按测试项目名回收资源。如果清理失败，脚本会列出需要核查的项目名。

设计、页面逻辑矩阵、聊天历史专项方案和实现路线位于 [`docs`](./docs)。
后端 `2.0.14` 协议变更见 [`docs/11-backend-protocol-2.0.14.md`](./docs/11-backend-protocol-2.0.14.md)。
