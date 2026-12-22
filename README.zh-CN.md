<img align="right" src="./official_website_service/frontend/public/brand/jiguli-logo.png" width="86" alt="叽咕狸">

# ChatOS

[English](./README.md) · 简体中文　|　[叽咕狸官网](https://jgoool.com/) · [macOS 界面截图](./clients/macos/docs/screenshots/README.md) · [从源码运行](#从源码运行)

ChatOS 是一款让你和 AI 团队在同一个项目目录里工作的桌面应用。你可以让一个 Agent 读代码、改文档、跑测试，也可以组建团队，把开发、文档和验收分给不同成员。在项目里就能看任务进度、检查 Git 差异、核对交付文件。

项目文件和任务记录保存在电脑上。桌面端直接请求你配置的模型供应商，发送的上下文可能包含文件片段和命令输出。详见[数据与权限](#数据与权限)。

## 第一个项目

官网以**叽咕狸（Chatterfox）**的名称提供邀请测试。使用邀请码和邮箱验证码[注册账号](https://jgoool.com/#register)，在[下载区](https://jgoool.com/#download)查看可用的 macOS 版本。如果还没有公开安装包，请向邀请人获取测试包。Windows 客户端可从源码构建，暂未开放官方下载。

以下步骤以当前 macOS 源码为例，测试包中的功能可能有所不同。

1. **连接模型。** 登录后打开「设置 → AI 模型配置 → 管理供应商」，填写 Base URL 和 API Key。保存后确认模型列表可用。首次使用建议选一个支持工具调用的对话模型。
2. **选定项目目录。** 点击「新建项目」，在已授权的工作区中进入目标文件夹。当前目录会直接成为项目根目录。需要单独的文件夹时，先新建并进入它。
3. **发送任务。** 打开项目的「用户消息」，选择模型。可以从一个已有 README 的代码仓库开始，试试下面这条请求。

> 对照构建脚本和 CI 配置，检查 README 中的启动命令。先列出失效的命令和判断依据，等我确认后再修改。只改 README，最后给出 Git 差异，说明哪些命令实际跑过。

先核对它引用的脚本，再决定是否允许修改。执行期间可以补充要求、回应审批或停止任务。完成后，在「项目目录」查看 Git 差异。对于已创建的任务，打开「交付中心」可以对照验收标准检查文件、执行结果和核验证据，确认交付或变更要求。

## 适合哪些工作

| 场景 | 在 ChatOS 中怎么做 |
| --- | --- |
| 维护代码 | 搜索文件和符号，查看定义与引用，在终端运行命令，按项目保存运行配置并查看日志。 |
| 收集桌面资料 | 在 macOS 上使用全局搜索、剪贴板历史、长截图、图片标注和录屏整理素材。 |
| 组织团队 | 在 Agent 中为项目创建团队。「项目交付团队」模板会创建项目经理、开发、文档和验收四位成员，也可以手动组建。 |
| 跟进长任务 | 从消息打开任务依赖图，定位卡住的步骤，检查工具调用和运行记录，给失败的任务补充说明后重试。 |
| 制作内容 | 在 AI 创作中生成图片和视频，按剧情组织角色、场景、首尾帧与视频片段。需要供应商提供对应模型。 |
| 语音沟通 | 在 Apple 芯片 Mac 上与 Agent [语音通话](./clients/voice_worker/README.md)。本机处理语音识别和播报，通话中提交的任务可在挂断后继续执行。 |
| 离开电脑后跟进 | 在「设置 → 微信小程序」绑定 [WeChat Companion](./clients/wechat-miniprogram/README.md)。电脑保持在线时，可以用手机查看会话、回复提问、追加要求或停止运行。 |

### 用插件扩展工作区

在「设置 → 插件与 Skills」查看已安装的能力和权限。仓库中的[第一方插件](./plugins/README.md)可以提供 MCP 工具、操作指引和本地应用界面。

- [Browser](./plugins/browser/README.md) 操作受管理的浏览器或你主动共享的 Chrome 标签页。[Computer Use](./plugins/computer-use/README.md) 根据截图操作桌面应用。
- [Document](./plugins/document/README.md) 处理 Word、Excel、PowerPoint 和 PDF。[Diagram Studio](./plugins/diagram-studio/README.md) 编辑结构化图表，支持 PlantUML。
- [Solution Studio](./plugins/solution-studio/README.md) 把需求整理成方案和有依赖关系的任务。[Plan Loop](./plugins/plan-loop/README.md) 帮助 Agent 按已确认的计划执行和复查。
- [Web Design Scout](./plugins/web-design-scout/README.md) 管理设计参考和候选稿。[Web Design Studio](./plugins/web-design-studio/README.md) 提供可编辑的响应式网页画板。

## 数据与权限

```mermaid
flowchart LR
    subgraph device["你的电脑"]
        app["桌面客户端"] <--> host["Local Agent Host"]
        host <--> db[("本机 PostgreSQL")]
        app <--> connector["Local Connector"]
        connector --> tools["项目文件、Git、终端与插件"]
    end
    host --> model["你选择的模型供应商"]
    app -.-> sync["可选的加密记忆同步"]
    app <--> relay["Companion Relay"] <--> phone["微信小程序"]
```

- **本机执行。** [Local Agent Host](./clients/local_agent_host/ARCHITECTURE.md) 用 Rust 实现，负责任务调度、对话历史和工具调用记录。桌面端通过 Local Connector 访问本机资源。设备离线时，云端不会接管本机命令。
- **操作授权。** 在「设置 → 权限控制」检查文件权限和审批策略。初次体验可以将文件权限设为「只读」，审批策略设为「按需审批」，审批人选「用户」。项目可以覆盖默认策略，请在允许写入前核对目录。
- **模型请求。** API Key 保存在 macOS 钥匙串或 Windows 凭据管理器。对话和记忆总结都可能产生模型费用。使用在线模型前，请确认哪些项目内容可以发给供应商。
- **记忆与同步。** 会话正文、摘要和项目事实保存在[客户端自带的 PostgreSQL](./crates/chatos_desktop_postgres/README.md) 中，本机正文为明文。可选的端到端加密同步只同步记忆及其来源记录。附件、任务进度、权限和模型密钥保留在原设备。启用前请离线保存恢复码，详见[本机记忆与恢复](./clients/local_agent_host/DEVICE_MEMORY.md)。

## 从源码运行

以下命令均从仓库根目录执行。仓库用 [rust-toolchain.toml](./rust-toolchain.toml) 固定 Rust 1.94.0。使用官方测试包和账号时，无需自行部署服务。

### 1. 启动本地服务

**首次本地开发**建议用 `make local-dev`。Docker 运行 PostgreSQL、网关等基础服务，Rust 后端和前端开发服务器在宿主机上运行。准备好 Docker Engine、Docker Compose v2 或更高版本、Rust、Node.js 与 npm、Python 3、Bash、Make、curl 和 OpenSSL。请在隔离的开发环境运行，部分服务会监听所有网络接口。

```bash
test -f docker/bootstrap.conf || cp docker/bootstrap.conf.example docker/bootstrap.conf
make docker-config
make local-dev
make local-dev-status
curl -fsS http://127.0.0.1:9080/api/user/health
```

最后一条命令返回 `"status":"ok"` 表示网关已能访问账号服务。空库首次启动时，[本地开发脚本](./scripts/local-dev-stack/environment.sh)默认允许创建初始管理员。用该环境的管理员账号登录[本地管理台](http://localhost:39200)，创建供桌面端使用的普通账号。用 `make local-dev-logs SERVICE=user-service-backend` 排查登录问题，`make local-dev-stop` 停止宿主机进程。

**已有用户数据的 Docker 环境**可以用 `make dev` 从源码构建整套服务，或用 `make docker-up` 拉取预构建镜像。这两种方式默认不在空库创建管理员。用 `make docker-ps` 查看状态，`make docker-logs` 查看日志，`make docker-down` 停止服务并保留数据卷。**`make docker-reset` 会删除数据卷，包括数据库。**

示例凭据仅供本机开发。请勿提交 `docker/bootstrap.conf`。生产部署需更换凭据并单独提供服务间 mTLS 证书，详见[安装指南](./INSTALL_GUIDE.zh-CN.md)和[部署命令](./DEPLOY_COMMANDS.zh-CN.md)。

### 2. 运行桌面客户端

**macOS** 需要 macOS 14+、Swift 6.2+ 和 Xcode 工具链。当前打包脚本要求 Apple 芯片和原生 arm64 终端。首次打包会下载并校验语音运行库，同时构建 Rust Host 和辅助进程。

```bash
./clients/macos/scripts/package-debug-app.sh
CHATOS_DEPLOYMENT_PROFILE=local ./clients/macos/.build/debug/ChatOS.app/Contents/MacOS/ChatOSSwift
```

直接双击打包后的应用默认连接 `production`。上面的命令使用 `local`，按[环境配置](./clients/macos/Support/ChatOSSwift-Info.plist)同时切换 API 和 Connector 地址。两个环境的本机状态与密钥相互隔离。

**Windows** 使用 Tauri 2、React 和 TypeScript。请在 Windows 上准备 Node.js 24、npm、Rust MSVC 工具链、Visual Studio C++ 构建工具和 WebView2。用 PowerShell 启动开发版。

```powershell
npm --prefix clients/windows-react ci
$env:CHATOS_CONNECTOR_BASE_URL = "http://127.0.0.1:9080/api/connector"
npm --prefix clients/windows-react run tauri -- dev
```

[Tauri 启动脚本](./clients/windows-react/src-tauri/tauri.conf.json)会先打包 Local Agent Host 和 [PostgreSQL 18](./crates/chatos_desktop_postgres/README.md)。单独执行 `npm --prefix clients/windows-react run dev` 只启动 Vite 页面。生成 Windows 安装包可使用 `npm --prefix clients/windows-react run tauri -- build --bundles nsis`。

### 3. 验证改动

按改动范围选用命令。检查官网和管理台前，请先用 `npm ci` 在 `official_website_service/frontend` 和 `admin_console` 中分别安装依赖。

| 命令 | 检查范围 |
| --- | --- |
| `make smoke` | 仓库规则、脚本语法和 Compose 配置，需要 Python 3 和 Docker Compose |
| `cargo test --locked -p chatos_local_agent_host` | 本机任务与会话运行时 |
| `make test-macos-client` | Swift 客户端 |
| `npm --prefix clients/windows-react test` | Windows 前端 |
| `cargo test --locked --manifest-path clients/windows-react/src-tauri/Cargo.toml` | Tauri 桌面层 |
| `make test` | 基础检查、账号服务、Connector 服务和记忆服务 |
| `make verify` | 代码质量、Rust 格式与 Clippy、Rust 测试、官网和管理台前端 |

更多构建和插件测试命令见 [Makefile](./Makefile) 和 [CI 工作流](./.github/workflows/ci.yml)。

## 源码导航

| 模块 | 入口 |
| --- | --- |
| 桌面与移动端 | [macOS](./clients/macos/README.md) · [Windows](./clients/windows-react/) · [微信小程序](./clients/wechat-miniprogram/README.md) |
| 任务与模型 | [Local Agent Host](./clients/local_agent_host/) · [跨端协议](./clients/contracts/local-agent/) · [模型运行时](./crates/chatos_ai_runtime/) · [记忆核心](./crates/chatos_memory_core/) |
| 账号与设备 | [用户认证](./user_service/backend/) · [设备连接与 Companion 中继](./local_connector_service/backend/) · [加密记忆同步](./memory_engine/backend/) |
| 配置与分发 | [配置中心](./config_center_service/backend/) · [插件市场](./plugin_management_service/backend/) · [官网与客户端发布](./official_website_service/README.md) |
| 运维 | [管理台](./admin_console/) · [Docker Compose](./docker/compose.yml) · [APISIX 路由](./docker/apisix/apisix.yaml) |

[根 Cargo 工作区](./Cargo.toml)包含 Local Agent Host、共享库和部分后端服务。用户服务、记忆服务和 Windows Tauri 工程各自维护 Cargo 工作区。

## 许可

主仓库采用 [PolyForm Noncommercial 1.0.0](./LICENSE)，仅授权非商业用途。部分插件和第三方组件有独立许可，详见各自目录和[第三方声明](./THIRD_PARTY_NOTICES.md)。
