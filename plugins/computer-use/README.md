# Visual Computer Use MCP

macOS 主实现使用 Swift；独立的 Windows 原生核心位于 [`windows/`](./windows/README.md)，使用 C# / .NET 8 / WPF。两端保持同一套 11 个通用 MCP 工具和“真实截图 → 虚拟定位 → 视觉确认 → 真实输入”的工作流，但作为两个独立 ChatOS Plugin 构建和发布：macOS 沿用 `open-computer-use`，Windows 使用 `open-computer-use-windows`。

## macOS（Swift）

这是一个不读取 DOM、不读取 Accessibility UI tree、不调用目标软件内部 API 的 macOS Computer Use MCP。它把屏幕截图作为 UI 事实来源，通过 CoreGraphics 操作鼠标和键盘。

推荐的快速工作流：

1. `observe_screen`：获取真实截图与坐标映射。默认使用 JPEG；首次观察可保留完整屏幕。
2. `move_mouse`：只移动服务端自己渲染的虚拟鼠标，不移动 macOS 真实光标；返回截图确认位置。
3. `click`：确认虚拟鼠标位置正确后，在该全局坐标发送真实 CoreGraphics 点击，并观察结果。
4. 后续优先传 `region`，只观察目标窗口或控件附近，减少编码、传输和视觉推理开销。
5. `type_text` / `key_press`：发送真实键盘事件；确定性的中间组合键可用 `capture_after: false` 省去无价值截图，最终可见状态仍需截图验证。
6. `activate_application`：用公开的 macOS 工作区 API 激活应用，随后仍以真实截图为准。
7. 已知目标文字、导航路径或滚动方向时，优先使用下文的 `run_visual_steps`。一次调用可完成多步本地视觉核验。
8. 系统「打开」面板已完整显示时，优先使用 `select_file`。插件在本地完成选中和回读，停在「打开」之前。

动作工具只有一套，不再区分“普通版”和“and_observe 版”。虚拟鼠标采用明显区别于 macOS 系统箭头的 AI 环形准星：深色玻璃核心、青紫双轨、四向定位刻度和中心青色精确热点；移动轨迹是短尾、无圆点的蓝紫渐变光带，避免遮挡界面文字。它不仅出现在返回给 AI 的截图里，也通过透明、置顶、鼠标穿透的 macOS Overlay 实时显示在用户桌面上。第一次 `observe_screen` 就会初始化并显示 Overlay，不必等到第一次移动。`move_mouse` 只更新虚拟坐标；`click` 才在中心热点位置发送真实点击。`click` 刻意不接受 `x/y`，避免没有经过位置观察便直接点击。

## 成功任务复用（macOS）

默认开启自动学习。插件只跟踪当前进程通过自身工具发出的动作。它看不到主会话的自然语言请求，需要主模型传入本次目标。观察工具不会触发重放。具体工具参数见[工作流调用说明](skills/visual-computer-use/references/workflows.md)。

**已知目标时**，先在目标窗口调用一次 `workflow_run`，省略 `id`。例如在可见的工作区查一条记录。

```json
{"observation_id":"<最新截图编号>","context":"观测工作区","expect_text":"观测报告 ZW-178","variables":{"survey":"ZW-178"}}
```

- 首次返回 `autoWorkflow=demonstrate` 时还没有发送输入。照常用普通工具演示。插件核实新的唯一回执后自动保存。下次替换变量和预期回执即可。命中时返回 `matched`，在最新画面重新定位、逐步验证，在检查点暂停。用 `workflowReport.actions` 查看本次实际动作数。
- **事先不知道回执时**，可直接用普通工具，操作时带最新 `observation_id` 并保持截图。被动学习只处理画面能覆盖前台窗口、顶部有唯一稳定标题的同窗口路径。用最后一次动作或后续 `observe_screen` 的 `wait_for_text` 核验新回执。仅像素稳定、回显或已有文字都不足以保存。一个通过验证的文字目标可结束一段流程。需要多段中间回执时，优先提前声明最终目标。
- `tracking` 表示仍在内存跟踪。只有 `saved` 或 `already_saved` 且 `persistent=true` 表明该模板可跨进程使用。`interrupted`、`insufficient_evidence`、`conflict` 或 `save_failed` 都不能当作已保存，先检查原操作的回执，禁止为了学习重复输入。用 `workflow_find` 查模板、变量、持久化状态和已核验复用次数。
- 支持的侧栏或顶部导航标签会重新核验位置。其他单次可逆点击经主模型目视确认后，可用 `remember_navigation=true` 标记。未知操作、发送、发布、上传等留在检查点。核对权限并完成指定操作后，用返回的 `id`、`resume` 和原参数继续。
- 非敏感流程才适合学习。开始私密任务前用 `observe_screen(auto_learn=false)` 清空自动轨迹并关闭本进程的自动学习，传 `true` 可重新开启并开始新任务。环境变量 `COMPUTER_USE_AUTO_LEARN=0` 可禁用自动学习。自动轨迹仅在内存暂存识别文字和本次变量，闲置 90 秒或总计 10 分钟后丢弃。中断后先重新观察。已停用或删除的自动模板不会被同一路径自动恢复。

| 模板 | 保存的内容 | 下次提供的变量 |
|---|---|---|
| `task`（默认） | 从普通工具演示中提炼点击目标、同行关系、字段、滚动、检查点和结果规则 | 当次输入、业务编号、目标名称等，由 `workflow_find` 列出 |
| `visual` | 同一窗口内连续成功的 1–4 段 `run_visual_steps` 导航或滚动操作 | 起点标题，各段的目标文字和失败文字 |
| `obsidian` | 测试通过的侧栏文件夹、笔记和小节定位步骤，绑定库名摘要 | 当前库、文件夹、笔记名和可见小节 |
| `release` | Chrome 中文管理页中更新已有插件的已验证步骤，绑定市场、发布者、插件、账号和权限的摘要 | 当次构建信息、授权文件、通道、停止目标 |

### 手动审核、命名和修订流程

1. 在目标窗口调用 `workflow_learn`，传入 `action=start`、公开的 `id`、最新 `observation_id` 和能唯一标识工作区的可见文字 `context`。不需要预先编写步骤。
2. 照常调用移动、点击、输入、滚动等工具。插件合并准星移动、等待和只读复查，只追踪插件自己发出的动作。需要登录或接管时停止学习。
3. 核实新出现的业务回执后，用 `action=review` 预览，再用 `finish` 保存。两次都要传最新观察编号和 `expect_text`，已有最终文字核验时可沿用。主模型在 `reversible` 中填经审核的可逆点击动作序号。输入、关联的业务编号和结果文字可以共用变量，也可在 `variables` 中命名。
4. 复用时用 `workflow_find` 查变量，调用 `workflow_run` 绑定本次数据。插件在新画面上定位，逐个核验动作结果。可用 `through` 限定最远步骤。键盘快捷键、跨应用、外发、无法唯一定位等步骤交由主模型核对，允许的操作完成后凭新画面和 `resume` 续跑。

每次学习最多 64 个动作、32 个变量，草稿保留 10 分钟。连续执行每段最多 8 次输入。仅支持有清晰视觉证据的路径，不能从单次演示推断所有分支。文字识别以中文和英文为主。没有清晰回执时不自动保存。单行字段复用需要主模型根据当前画面确认焦点和空白区域，快捷键和长文本不会自动重放。操作类别的风险判断仍需主模型审核。

### 专用流程示例

`obsidian` 和 `release` 使用专门的界面规则。自动模式直接调用 `workflow_run`，提供 `notes` 或 `build` 和 `goal`，省略 `id`。首次执行只保存实际核验的步骤。独立进程可用 `goal=select`，选包成功只学到选包。下面是手动命名的例子，`observation_id` 必须替换为最新截图编号。

```json
{"action":"start","kind":"obsidian","id":"open-note"}
```

在目标库可见时调用 `workflow_run`。

```json
{"id":"open-note","observation_id":"LATEST","notes":{"vault":"项目库","folder":"研发","note":"本周记录","section":"进度"}}
```

确认笔记和小节正确后调用 `workflow_learn`，传入 `{"action":"finish","id":"open-note"}`。下次可通过 `workflow_find` 查询并直接绑定新的笔记参数。加 `inspect_only=true` 只检查入口，既不执行也不学习。用 `workflow_manage` 可停用、启用、回滚和删除，最多保留 8 个修订版本。

发布模板按 `select`、`preview`、`publish` 设置最远目标。只学过选包时不能调用模板上传。打包命令在最终产物生成后输出构建信息。使用 ChatOS 当前会话的文件授权，独立本地测试可使用已获授权的绝对路径。只接受已核实的 macOS arm64 包和能核实完整路径的候选项。Chrome 全屏时，插件识别同一进程上下相接的标签栏、工具栏和正文，保留地址栏用于核验站点。导航点击仍须命中正文窗口。缺少文件读取权限且无有效授权描述时停止。上传分析会在服务端保存文件，须单独调用 `workflow_upload`。正式发布还需要事先核对版本列表，并单独调用 `workflow_commit`。两者均声明高风险逐次审批，仅在托管的 ChatOS 环境开放。历史操作、模板或临时凭据都不能代替当次授权。结果未知时只用 `workflow_verify` 核实，禁止重试。

ChatOS 托管模板库位于 `CHATOS_PLUGIN_DATA_DIR/workflows/v1`，缺少托管目录时只保留进程内记忆。独立 MCP 默认使用 `~/Library/Application Support/Visual Computer Use/workflows/v1`。可设置绝对路径 `COMPUTER_USE_WORKFLOW_DIR` 隔离不同宿主，设为空字符串仅保留进程内记忆。只使用公开、非敏感的模板 ID。库中不保存截图、原始输入、完整路径、笔记内容或识别全文。操作记录仅存防重所需的摘要和状态，删除模板不会清除待核实的外部动作。宿主对会话和截图的保留策略独立。

隔离测试可用 `COMPUTER_USE_TEST_VISION=1 swift test --no-parallel --filter workflow`。测试包含内存合成图、模拟事件和临时目录，不会操作生产页面。衡量提速时应另测真实任务的总耗时和调用间隔。

## 系统要求

- macOS 13+
- Swift 6.1+ / Xcode 16+
- Screen Recording 权限（截图）
- Accessibility 权限（真实鼠标和键盘事件）

## 构建

macOS 推荐构建稳定的 `.app` 权限主体：

```bash
./scripts/build-macos-app.sh
```

产物：

```text
dist/Visual Computer Use.app
dist/Visual Computer Use.app/Contents/MacOS/visual-computer-use-mcp
```

脚本固定使用 ad-hoc 签名，并写入稳定的 designated requirement
`identifier "com.visualcomputeruse.mcp"`。构建流程不会查找或使用 Developer ID、
Apple Development 或其他本机证书。

仅开发调试时也可以直接构建裸二进制：

```bash
swift build -c release
```

可执行文件位于：

```text
.build/release/visual-computer-use-mcp
```

裸二进制适合开发，但 macOS 可能把重新构建的副本识别为新的权限主体。正式接入优先使用 `dist/Visual Computer Use.app` 内的可执行文件，并始终从同一路径运行。

## 权限

MCP 提供两个权限工具：

- `check_permissions`：只检查，不弹窗；返回每项权限的状态、用途、系统设置深链接、准确授权目标以及是否正在使用稳定 `.app` 身份。
- `request_permissions`：显示原生 macOS 权限引导窗口。窗口会解释权限用途、打开准确的系统设置页面、在访达中定位授权目标并持续检查状态。

屏幕录制和辅助功能属于独立运行的 managed `Visual Computer Use.app`，不属于
ChatOS Local Connector 宿主进程。请通过包内 `open-computer-use check-permissions`
或 MCP 的 `check_permissions` 获取真实授权状态；缺少权限时运行 `doctor` 或调用
`request_permissions` 显示原生拖拽引导。授权屏幕录制后仍可能需要重连 MCP。

也可以手动启动权限引导或输出诊断：

```bash
open "dist/Visual Computer Use.app" --args --onboarding
"dist/Visual Computer Use.app/Contents/MacOS/visual-computer-use-mcp" --doctor
```

也可以手动前往：

- System Settings > Privacy & Security > Screen & System Audio Recording
- System Settings > Privacy & Security > Accessibility

在系统设置列表中添加或启用 `check_permissions.authorizationTarget` 返回的目标。屏幕录制授权后，macOS 通常需要重启或重新连接 MCP 才会应用到当前进程。

### macOS 操作状态

从第一次观察屏幕或操作电脑开始，每块屏幕的菜单栏下方都会显示 ChatOS 状态条。深色胶囊内的蓝点表示 AI 正在观察，绿点表示 AI 正在操作。一次调用结束后若 1.2 秒内没有下一步，圆点变为黄色，文字显示“AI 等待中”。此时 AI 仍可能继续操作，请等状态条消失后再接手。仅查看权限或查询前台应用不会显示状态条。

状态条会在同一电脑操作会话内持续显示。ChatOS 在任务完成、失败或取消时关闭对应的插件进程，状态条和准星随之消失。独立接入 MCP 时，客户端用完电脑后应关闭该会话的标准输入或结束对应进程。保持连接会让等待提示持续显示。

状态条使用独立的悬浮窗，始终在屏幕上方居中。准星靠近时，状态条会下移让开，准星移开后回到原位。状态条和准星均不抢焦点，鼠标点击可以穿透，插件采样时会排除这两个窗口。等待期间不会为了保持状态条而继续抓屏。系统屏幕采集提示由 macOS 管理，可能与状态条同时出现。

macOS 采集时，插件会按应用标识、窗口标题和窗口层级排除 ChatOS 桌宠及紧凑的进度气泡。主窗口、快捷聊天、文件工作台和展开的任务面板仍在画面中。桌宠在用户屏幕上照常显示。如果它挡住实际点击或滚动位置，插件会停止输入并要求重新观察。

macOS 切换桌面的动画可能短暂遮住浮层。请等切换完成后再判断是否可以接手。会话仍在进行时，插件会在新桌面重新置顶状态条。

### macOS 显示器诊断

`check_permissions` 和 `--doctor` 的 `allGranted` 仅表示权限状态。另看 `displayStatus` 判断当前桌面是否可用。

| displayStatus | 含义与处理 |
| --- | --- |
| `active` | 系统报告有活动显示器。用 `observe_screen` 确认当前画面。 |
| `asleep` | 系统报告屏幕正在休眠。亮屏并按需解锁后重新观察。 |
| `offline` | macOS 未列出在线显示器。检查显示器连接和桌面会话。 |
| `inactive` | 检测到已连接的显示器，当前没有可绘制的桌面。等显示器切换完成后重新观察。 |
| `enumeration_failed` | CoreGraphics 枚举失败。检查当前进程是否在图形桌面会话中运行。 |

休眠期间插件不会模拟按键唤醒屏幕。若显示器或对应的抓屏服务尚未就绪，只有 `observe_screen` 会依次等待 100、300、600 ms 重新探测。检测到显示器不可用时会清除旧目标，保留待确认的回执。恢复后先用 `observe_screen` 核对新画面，再用 `move_mouse` 重新定位。不要重发结果未确认的操作。

## 接入 Codex

官方 OpenAI 文档说明，本地 Codex 客户端支持 STDIO MCP，并共享 `config.toml` 配置。构建后运行：

```bash
codex mcp add visual-computer-use -- "/absolute/path/to/dist/Visual Computer Use.app/Contents/MacOS/visual-computer-use-mcp"
```

或在 `~/.codex/config.toml` / 项目级 `.codex/config.toml` 中配置：

```toml
[mcp_servers.visual-computer-use]
command = "/absolute/path/to/dist/Visual Computer Use.app/Contents/MacOS/visual-computer-use-mcp"
default_tools_approval_mode = "writes"
startup_timeout_sec = 15
tool_timeout_sec = 60
```

`writes` 会让客户端对鼠标、键盘等非只读工具请求确认；只读截图与权限检查可直接执行。MCP 配置参考：[OpenAI Model Context Protocol 文档](https://developers.openai.com/codex/mcp/)。

## 接入 ChatOS Plugin Marketplace

这个仓库同时提供 ChatOS schema v3 Plugin 包装。macOS 沿用市场中的
`open-computer-use` identity，以便从旧实现直接升级；Windows 使用独立的
`open-computer-use-windows` identity。

客户端不按名称猜测平台，而是读取签名 Release 的 `supported_platforms`：macOS
包声明 `macos-arm64`，Windows 包声明 `windows-x64` 和 `windows-arm64`。不匹配
当前系统的平台包不会进入安装流程；包名只用于标识与升级兼容。

macOS 和 Windows 使用独立包与发布流水线，共享源码版本和 Skills，但不会互相依赖构建工具。macOS 打包只需要 Xcode/Swift：

```bash
npm run pack:macos
```

macOS 产物：

```text
dist/chatos-artifacts/open-computer-use-0.9.6.tgz
```

Windows 打包必须在 Windows + .NET 8 SDK 上运行：

```powershell
npm run pack:windows
```

Windows 产物：

```text
dist/chatos-artifacts/open-computer-use-windows-0.9.6.tgz
```

包内入口分别为：

```text
open-computer-use:         bin/open-computer-use + dist/Visual Computer Use.app
open-computer-use-windows: bin/open-computer-use + bin/windows-{x64,arm64}/open-computer-use.exe
```

Windows React/Tauri 安装器会优先选择与当前 CPU 架构精确匹配的 `.exe`；Node/npm 入口也会做相同选择。macOS 的 `bin/open-computer-use` 会把 `Visual Computer Use.app` 原子复制到稳定目录：

```text
~/Library/Application Support/Visual Computer Use/runtime/Visual Computer Use.app
```

ChatOS MCP component key 保持为 `computer-use`。Local Connector 调用
`open-computer-use doctor` 时会检查真实 App 权限；缺少权限时自动打开当前
managed App 的原生权限引导窗口。

`.github/workflows/computer-use-macos-package.yml` 和 `computer-use-windows-package.yml` 分别在 `computer-use-macos-v*`、`computer-use-windows-v*` tag 上构建、校验并上传各自 `.tgz` 与 SHA-256 清单。两条流水线互不安装对方平台的工具链，也不会绕过 Marketplace 的 Release 签名与可信发布流程。

## 坐标与 Retina

鼠标和截图区域使用的是 macOS 全局“点坐标”，不是图片像素：

- 原点：主显示器左上角。
- `x` 向右增长，`y` 向下增长。
- 左侧或上方的副显示器可能出现负坐标。
- `observe_screen` 同时返回显示器 `frame`、原生像素尺寸和截图实际像素尺寸。
- `captureRegionGlobal` 是当前截图在全局点坐标中的范围；完整显示器截图时它等于 `selectedDisplay.frame`。
- `virtualCursorGlobal` 是虚拟鼠标青色热点的全局坐标，每次截图都会返回。
- `activeApplication` 是截图时刻的前台应用公开进程信息，因此通常不需要再单独调用 `active_application`。
- macOS 截图的首段文字也包含进程号、窗口编号、窗口范围、共享状态和坐标映射。动作后的画面判定会显示为 `visualResponse.state`。模型可以直接结合当前截图核对这些信息。若焦点不清、界面仍在变化或需要复查，先重新观察。
- `cursorScreenshotPixel` 是热点在当前图片中的像素坐标，原点同样位于图片左上角；鼠标在截图区域外时为 `null`。
- `globalDesktopBounds` 是所有显示器合并后的全局桌面范围。
- 从截图像素换算全局坐标：

```text
globalX = captureRegionGlobal.x + imageX * globalPointsPerScreenshotPixelX
globalY = captureRegionGlobal.y + imageY * globalPointsPerScreenshotPixelY
```

截图参数：

- `image_format`：默认 `jpeg`，也可使用无损 `png`。
- `jpeg_quality`：默认 `0.82`。
- `max_image_width`：`observe_screen` 默认 1600，动作工具默认 1400；传 `0` 获取原生宽度。
- `region`：可选 `{x, y, width, height}`，必须完整位于同一块显示器内。
- 每一张截图都强制显示鼠标信息，不提供隐藏开关。鼠标位于截图区域内时绘制非系统箭头形态的 AI 环形准星、青色中心点击热点和短尾光带；位于区域外时在最近边缘绘制屏外方向指示器，并通过 `cursorVisualization` 明确区分。
- 纯 `observe_screen` 局部观察允许鼠标在区域外，不会偷偷改变已经确认的位置。
- 对 `move_mouse`、`click`、`scroll`、`type_text`、`key_press` 或带局部截图的应用激活操作，目标/当前虚拟鼠标必须位于 `region` 内；否则工具会要求 AI 先移动鼠标，确保操作截图一定含有真实热点。

例如，只观察全局坐标 `(300, 120)` 开始的 900 × 700 点区域：

```json
{
  "region": { "x": 300, "y": 120, "width": 900, "height": 700 },
  "image_format": "jpeg",
  "max_image_width": 1000
}
```

动作工具还支持 `settle_ms`，用于控制事件发出后到截图之间的等待时间。macOS 默认按动作设置 60–250 ms。这个值控制最早回传画面的时间，本机可以提前采样。若动作返回的截图已清晰显示最新状态，可以直接用它定位下一目标。若界面仍在加载、焦点变化或截图范围不足，应重新观察。

### macOS 截图与操作的对应关系

每次成功截图会返回一个新的 `observationID`。调用 `move_mouse`、`click`、`scroll`、`type_text`、`key_press` 或 `activate_application` 时，将本次决策依据的截图编号传给 `observation_id`。例如先用观察结果的编号移动准星，再用移动结果的新编号点击。旧编号、其他会话的编号或已消费的编号会被拒绝。为兼容旧调用方，编号可省略。使用 `capture_after: false` 后，之前的编号已失效。下一步可重新观察，或在已确认焦点的确定性键盘序列中省略编号。

派发输入前还会核对前台进程、前台标准窗口编号和位置、显示器布局、桌面切换及键鼠活动。只记录事件计数，不监听键鼠内容。用户介入或休眠唤醒后先重新观察。窗口内的标签页、聊天对象和焦点仍需通过画面核实。只读观察会清除旧的点击定位。

若 `activeApplication.windowSharingDisabled` 为 `true`，系统将该前台窗口标记为不共享。即使已授予录屏权限，截图中也可能只出现它后面的桌面或其他应用。插件会拒绝向该窗口输入文字或按键，以及在其范围内点击或滚动。窗口外可见的菜单仍能操作。缺少此标记不能证明窗口内容可见。

全屏应用可能把可共享的窄标题栏和不共享的正文分成两个窗口。macOS 插件会检查标题栏紧邻的同宽正文，并在派发点击和滚动前复核热点处最上层的标准窗口。遇到不能共享的窗口应停止输入。手动截图时请检查最终图片，框选期间仍能看见窗口也可能只保存了窗口后方的内容。

### 点击前复核

普通 `click` 前先调用 `move_mouse`，让模型核对截图中的青色热点。建议两次调用沿用相同的 `region` 和 `max_image_width`。插件保留热点周围最多 40 × 40 个全局坐标单位的缩略采样，发送点击前用操作前画面复核显示器、虚拟坐标、前台进程和附近像素。无关区域的变化不会单独阻止点击。

缺少定位记录、前台进程无法确认、目标附近有明显变化或裁剪切掉了原来的采样范围时，插件会拒绝点击。此时先用 `observe_screen` 重新定位，再移动并核对。一次定位只供一次点击调用使用，滚动、键盘输入和切换应用也会使定位失效。局部像素相同仍可能对应不同控件，模型需要核对界面上下文。

### macOS 连续导航和滚动查找

最新截图包含 `visualStepsReady=true` 时，可用一次 `run_visual_steps` 完成同一前台窗口内的一段可逆导航或滚动查找。沿用该截图编号、显示器和区域。确保目标始终位于截图范围内。只提供已知且不敏感的文字。不要猜测未见过的菜单层级。

已确认点击「插件」会展开「插件目录」，且目标页有唯一一行「可用插件」时，可以这样调用。

```json
{"observation_id":"<最新截图编号>","navigation_labels":["插件","插件目录"],"expect_text":"可用插件","stop_on_text":"登录已过期"}
```

先用 `move_mouse` 把准星放在目标列表内，核对后可向下查找一行已知文字。

```json
{"observation_id":"<最新截图编号>","scroll_y":-350,"max_scrolls":4,"expect_text":"Visual Computer Use"}
```

- `navigation_labels` 限 1–4 个不同的同语言标签，范围见工具参数。每点一次须看见新出现的下一项，且下一热点必须改变、可见并通过窗口命中检查。只用于可逆侧栏或顶部导航。
- `scroll_y` 为有符号像素，绝对值 80–500，负数向下。默认最多 3 次，上限 5 次。继续滚动前须确认画面明显移动、稳定且识别出新内容。到达边界、空白或常见加载文字持续可见时会停下。
- 两种模式互斥，不接受坐标序列、按键或输入文本。禁止用于表单、对话框、上传、发布、发送、删除、付款或授权。文字匹配无法判断操作是否可逆。
- 若 `expect_text` 开始时已唯一可见，两次确认后可返回 0 次动作。操作后须有新画面，目标整行唯一匹配两次，两次取样至少相隔 100 毫秒，且第二次距动作至少 250 毫秒。第二帧兼作第一帧的识别后复核，第二次识别完再独立抓一帧。三次抓取的窗口像素必须一致。可选的 `stop_on_text` 命中时优先中止。
- macOS 的事件计数可能晚于画面更新。等待期间可提前计算下一标签的位置。只有事件计数符合预期、第二次识别及最新画面复核均通过后，才会移动准星。实际点击前仍会重新采集画面并检查窗口命中位置。任何变化都会让之前的定位失效。
- 未命中时，采样间隔根据变化在 60、100、160、240 毫秒之间调整。同一步中，未命中且像素完全相同的画面最多 500 毫秒内可跳过重复文字识别，画面变化时立即重查。跳过识别的帧不能用于确认成功或继续滚动。单步等待预算约 3.5 秒，整段约 12 秒。截图、最后一次识别和编码可能使总耗时超出预算。普通动作只在画面仍与操作前相同时放缓采样，变化后恢复 50 毫秒的检查间隔。
- 中间图片仅在内存中使用。正常返回最后一张图和 `visualSteps`，其中 `reason` 表示结果，`actionsPosted` 是已派发的动作数，`elapsedMS` 是本地执行耗时。即使是 `verified` 仍须从图中核对上下文。切换窗口、外部输入或抓屏失败可能只返回错误。任何未确认结果都会拦截后续实际输入，先用 `observe_screen` 复查，禁止重放。
- 例如三级导航在原有双层导航加单层导航的基础上，可从两次工具调用合并为一次。不改变宿主调度和单次模型推理耗时。实际节省取决于目标、画面和客户端是否采用此工具。

在插件目录运行 `COMPUTER_USE_TEST_VISION_STEPS=1 swift test --no-parallel --filter syntheticLocalNavigationAndFieldWithSystemOCR`。该测试用内存里的合成画面和 macOS 文字识别测量本地执行耗时，模拟输入和桌面状态，不包含真实桌面抓屏、模型决策和网络耗时。

### macOS 按可见文字导航

当最新截图标有 `navigationLabelReady=true`，且模型确认目标是侧栏或顶部标签页中唯一、清晰可见的可逆导航入口时，可以用一次 `click` 完成定位、复核、点击和观察。比如进入「插件目录」可传 `{"observation_id":"<最新截图编号>","navigation_label":"插件目录"}`。支持的中英文标签见工具参数列表。省略坐标、区域和宽度，插件复用上次截图范围。尽量让截图同时包含导航栏和结果区域，直接核对返回的新画面。

文字导航在两次调用间只保留可见前台窗口的进程内摘要和位置，45 秒后拒绝使用。仅在明确请求时，用系统 Vision 在本地识别文字。窗口内容在上次截图、识别前和移动准星后必须一致。目标文字重复、识别不可靠、准星遮挡、窗口命中不符或检测到用户输入均会中止。拒绝后先重新观察，再走普通定位流程。

默认只点一次。若已确认第一步会展开一个此前不可见的子入口，可添加 `navigation_next`，例如 `{"observation_id":"<最新截图编号>","navigation_label":"插件","navigation_next":"插件目录"}`。两项必须是同一语言的不同受支持标签。不要猜测子入口，若它已经可见就直接导航到它。

第一步后必须确认画面变化且稳定、窗口和桌面未切换、系统仅多出一次点击且没有键盘输入。插件在本次调用内暂存第一步前的原图，比对子入口附近的像素变化，重新识别并核对窗口，再决定是否执行第二步。中间画面不编码、不回传。成功派发两步后会返回 `navigationClicksPosted=2`，仍需核对最终图和 `visualResponse.state`。中途出错时先用 `observe_screen` 确认实际进度，禁止重放。

每一步只允许左键单击，至少等待 250 毫秒。不能与重复导航、`wait_for_text` 混用。禁止用于正文、对话框、表单、提交、上传、发布、删除、付款和授权。文字识别不能判断操作后果。

在插件目录运行 `COMPUTER_USE_BENCHMARK=1 swift test --no-parallel --filter 'benchmarkLocalLabelNavigation|benchmarkVerifiedSubmenu'` 可用合成图片测量本地核对和文字识别耗时，不操作桌面，也不包含模型、真实抓屏和点击耗时。

### macOS 重复导航

只在同一窗口反复浏览固定的标签页、侧栏条目等可逆导航目标时启用。普通点击流程保持原样。不要用于输入、发送、提交、确认、删除、付款或权限操作。插件能核对像素和窗口，具体操作的含义及授权仍由调用方判断。

1. 首次访问每个位置时，用 `move_mouse` 查看实际热点和周围文字。保留目标左右各 112 点、上下各 20 点的范围，选有清晰可辨文字或图案的区域。核对后调用 `click`，传入移动结果的 `observation_id` 和 `remember_navigation: true`。
2. 核对点击后的截图及实际结果。若截图中另一个已确认的位置再次匹配，返回的 `navigationTargets` 会列出可选的全局坐标。每轮都看最新截图，确认目标仍然正确。
3. 仅在最新结果列出了所需位置时，才可给 `click` 传入这次的 `observation_id` 和一个 `navigation_target` 对象（含 `x` 和 `y`），保持相同截图区域和宽度。插件会在本地移动虚拟准星，在派发事件前重新抓图核对目标及周围图像，并通过系统命中测试核对实际接收点击的窗口。每次仅发出一次左键单击，仍需核对返回的新画面。

两个选项互斥，要求至少 250 毫秒的动作后等待，不能与 `wait_for_text` 同用。未列出目标时，使用常规移动和视觉确认。验证失败时先重新观察，禁止直接补点。一次导航只在画面出现变化并稳定、前台窗口和显示器布局保持一致时提供后续候选。重新观察、普通点击、键盘输入、滚动和应用激活会清空导航记录。插件仅在进程内保留最多 8 个候选的热点采样和周围图像摘要，每个位置自首次登记起 120 秒后失效，复用不会续期。

### 等待明确的回执

点击提交后，加载页可能静止几秒。若已知当前应用会显示一行固定回执，例如“订单已提交”，可在核对热点后调用 `click`，传入 `{"wait_for_text": "订单已提交"}`。保留能同时看到目标和回执的截图范围。`type_text`、`key_press` 也支持这个参数。它与 `capture_after: false` 互斥。普通动作省略此参数和 `verify_field` 时不启动文字识别。

参数为 2–128 个 UTF-16 单元的单行文字。按 Unicode 兼容形式和空白归一化后，整行区分大小写匹配，避免“未提交成功”误中“提交成功”。只使用已知的固定文案，勿猜订单号、传入敏感信息或用加载提示作为完成条件。适用于当前应用内的简体中文和英文回执。

macOS 按需使用 VisionKit 的本机文字分析服务，减少新插件进程首次识别的等待。系统或目标语言不支持时回退到 Vision。**在 ChatOS 中使用时请同时更新 macOS 客户端和插件**，旧客户端的沙箱会阻止访问该服务。识别失败或超时会停止操作前的输入，操作后则返回 `text_unavailable`。Windows 使用本机 Windows OCR，需要对应的系统语言支持。

1. 发送前核对画面。已存在回执、识别不可用或识别时画面明显变化都会停止输入。冷启动较慢时单次识别最多等 1.5 秒。后台识别结束不会触发输入。
2. 操作只执行一次。回执需连续两次识别到，间隔至少 100 ms，画面相对操作前有变化且已稳定。每次识别后再抓图排除已过期的结果。等待预算约 3 秒，显式长等待会延长预算，最后一次抓屏和识别可能使耗时超出预算。
3. 返回 `visualResponse.state` 为 `text_visible` 时，仍需核对截图中的对象、状态及业务内容。`text_pending` 或 `text_unavailable` 表示未确认，已执行操作后会继续拦截真实输入。用 `observe_screen` 不带参数复查，沿用原显示器、区域和目标文字。切换前台进程不能放行。若截图明确显示了另一条最终回执（如失败原因），可在同一区域用 `observe_screen` 指定该行复核。不得以任意已有文字代替回执。
4. 单独使用 `observe_screen` 也能等待文字，不发送输入。插件只在内存中保留待核对条件和操作前的小幅像素采样，不回传 OCR 全文或中间帧。模型只接收最终截图和判断状态。

macOS 上使用 `wait_for_text` 复查输入结果时，前台窗口编号变化或窗口不共享会使识别结果保持 `text_pending`。如果 `click` 或 `key_press` 等到的文字与上次 `type_text` 输入的短单行文本相同，返回 `text_echo` 并要求先用 `observe_screen` 只读复查。插件只保留进程内的散列值来比较该行。聊天气泡即使带有红色叹号也能识别出正文。核对发送中、失败、断线和重新登录等提示，不能根据气泡出现、输入框清空或画面稳定宣称送达。

识别不到、界面没有固定回执、发生跨应用切换或回执含义不明确时，停止重复操作。优先通过可信的只读接口或历史记录核实结果。截图只能证明当时可见的内容。

在 macOS 的插件目录运行 `COMPUTER_USE_TEST_VISION=1 swift test --filter recognizeSyntheticReceiptsWithoutPrewarming`，可用合成图验证进程首次识别、切换语言和延迟回执。测试使用与插件相同的单次识别时限，不操作桌面。

### 操作后的画面确认

开启截图时，`click`、`scroll`、`type_text`、`key_press` 和 `activate_application` 每一步都先在本机采样操作前的画面，再执行一次动作。插件在同一显示器和区域内比较合成准星前的画面，只编码并回传最后一帧。中间帧不会发给模型。操作前采样失败时不执行动作。点击准星、选择焦点和核对实际结果仍由模型负责。

macOS 在动作及未确认结果的只读复查期间，优先用 ScreenCaptureKit 持续采集指定区域。采集流只保留最新一份未消费的完整帧。取样时要求系统显示时间和采集回调开始时间都晚于本次取样请求。流启动中、画面静止、帧不合格或短时等不到新帧时，立即切回相同区域的单次截图。默认在调用结束时关闭采集流，普通观察和准星定位直接单抓。

在默认模式下，同一显示器和区域连续两次尝试都没有用上流帧时，接下来 15 秒用单次截图完成每次采样，减少反复启动采集流。切换区域或显示器后可立即重试。每个采样点仍需抓取新画面。`structuredContent.frameCounts` 中的 `streamAttempted` 表示是否尝试启动流，`streamed` 和 `snapshots` 分别统计本次实际采用的流帧与单抓帧。设置环境变量 `COMPUTER_USE_DISABLE_STREAM=1` 可对照单抓路径。

### macOS 在调用间持续采集

连续操作同一区域时，可给 `observe_screen` 传 `{"keep_live":true,"max_image_width":1400}`，也可加 `region` 限定范围。默认不开启。后续调用沿用同一显示器、区域、实际像素尺寸和浮层排除列表时，可复用该流。每次符合条件的观察后，最多保留 30 秒。系统可能持续显示录屏标志。模型等待期间只有本机接收画面，模型只在工具返回时获取结果图。

复用时，插件还将上次返回画面的缩略采样与输入前的新帧比较。若出现明显变化，例如弹窗遮挡，插件会拒绝输入。微小变化可能不会触发拦截，仍须检查目标与焦点。保持截图开启，不要传 `capture_after:false`。收到拦截提示后用 `observe_screen` 重新确认，不要补发。

`structuredContent.frameCounts.streamReused` 表示本次复用了采集流，`liveWhileWaiting` 表示返回时已保留采集流。流没有可用新帧时仍会单抓。用 `observe_screen` 传 `keep_live:false` 可以停止保留并获取一次观察。切换采集范围、检测到应用切换、睡眠、点击、滚轮或按键，或发生错误、空闲超时、会话结束时，原有空闲流会关闭。是否仍在操作会话中以 ChatOS 状态条为准。

### 输入检查和耗时

重复导航和文字导航还会核对截图前的系统输入计数。若画面已稳定而点击计数还未更新，插件继续采样。只有一次新增指针输入、键盘计数和桌面会话未变时才接受稳定结果。无法确认时先通过 `observe_screen` 重新核对画面，禁止直接重复操作。

macOS 在第一组按下和抬起事件发出时记录待查回执。之后即使输入中断、显示器断开或截图失败，恢复时也要继续核对原来的回执。仅在发送前被拒绝时，插件会丢弃尚未启用的回执条件。

macOS 插件在已受理的 MCP 工具结果中返回 `_meta["chatos/timing"]`。统计使用单调时钟，字段只包含毫秒数。

- `processingMS` 从插件受理请求算到工具结果准备完毕，包含动作、画面监测、图像编码等实际执行的步骤。最终的 JSON-RPC 序列化和传输在此范围之外。
- `previousCallGapMS` 从同一插件进程上次受理的调用完成算到本次调用开始。首次调用省略。间隔包含传输、客户端调度、模型判断及人工停顿等因素，不能单独用来推算模型耗时。并发时被忙碌检查拒绝的请求不参与计时。

更新本地 Agent Host 后，调试日志 `local agent step timing` 会分别列出 `planning_ms`（准备模型和能力等）、`pre_dispatch_ms`（执行前准备）与 `model_step_ms`（执行器调度和模型调用）。后者包含模型推理以外的耗时。单独更换插件包不会更新宿主。

`structuredContent.visualResponse` 给出 `state`、本轮采样次数 `samples` 和耗时 `elapsedMS`。普通观察和虚拟移动不要求桌面发生变化。使用 `wait_for_text` 时采用上面的回执状态，其他操作使用下表。

| state | 判断依据 | 后续动作 |
| --- | --- | --- |
| `changed_stable` | 和操作前相比发生了变化，且采样画面至少约 100 ms 无明显变化 | 核对预期控件、焦点和内容，加载指示器也可能暂时静止 |
| `unchanged` | 到约 650 ms 或更长的显式等待后，仍与操作前一致 | 先用 `observe_screen` 复查，禁止盲目重试 |
| `unstable` | 约 1.2 秒的采样预算内未确认稳定，长等待时预算相应延长 | 先用 `observe_screen` 复查，界面仍在变化时暂停输入 |
| `observed_stable` | 只读复查得到了稳定画面 | 核对操作回执、内容或焦点，仍有疑问时停止操作 |

输入后结果不确定时，当前 MCP 会话拦截后续真实输入。此时 `observe_screen` 会在本机连续复查至少 500 ms，取得至少三帧，且最后 200 ms 画面无明显变化后才恢复输入。复查只读，不会重发上次操作。抓屏失败或画面仍为 `unstable` 时继续拦截。普通观察无需这段等待。

复查可以更换截图范围，所以 `observed_stable` 只表示当前画面已稳定。即使页面长时间没有变化，也不能据此认定上一次操作失败并重新提交。等待上限按采样间隔检查，系统抓屏耗时可能使实际时间更长。尽量用 `region` 限定目标窗口，避免其他区域的视频、时钟或动画影响检测。屏幕像素无法单独证明网络请求已经完成。

`key_press` 和 `type_text` 发送前要求当前前台进程和本次会话最近一次截图记录的进程一致。尚未观察、无法确认进程或应用已切换时会拒绝发送。此时用 `observe_screen` 重新确认目标窗口和输入焦点。即便进程相同，标签页、窗口或焦点仍可能变化。仅查询 `active_application` 不会刷新截图记录。

这两个工具额外支持 `capture_after`，默认仍为 `true`。只有在前台应用与焦点刚刚确认、而且步骤是确定性的中间操作时才应设为 `false`，例如连续执行 `Command+A`、`Command+C`；导航、粘贴、提交、打开新界面和最终写入结果必须保留截图。`move_mouse`、`click`、`scroll` 始终返回截图，不提供跳过开关，因此点击精度与滚动观察不会被快速模式削弱。

macOS 和 Windows 的 `move_mouse` 与 `scroll` 默认使用 `speed: "fast"`。演示时可以传 `speed: "smooth"` 恢复原来的动画节奏。显式传入的 `duration`（秒）、`steps` 和 `settle_ms` 分别覆盖对应设置。两种速度均保留动作后截图和点击前的准星确认。

| 操作 | fast 动画 | smooth 动画 | 动画后等待 |
| --- | --- | --- | --- |
| macOS 移动准星 | 直接定位，省略动画轨迹 | 1200 ms，60 个采样点 | 60 ms |
| Windows 移动准星 | 90 ms，6 个采样点 | 1200 ms，60 个采样点 | 60 ms |
| 滚动 | 120 ms，8 段 | 550 ms，18 段 | 180 ms |

两端根据动画开始时刻安排每一步，减少逐帧绘制与系统唤醒造成的累计延迟。已经落后的准星画面可以跳过，最终热点和全部滚动增量仍会保留。

在 macOS 的插件目录运行 `COMPUTER_USE_BENCHMARK=1 swift test --filter benchmarkMotionSchedule`，可分别测量两档动画调度和动作后等待，每组 30 次。目标为快速档移动中位数 ≤ 100 ms，滚动中位数 ≤ 350 ms。测试不操作桌面，未计入浮层、实际输入、截图及模型调用。

`scroll` 使用像素作为滚动单位，按缓入缓出曲线分段发送。`delta_y` 的正值向上、负值向下，建议每次使用 200–500 像素；水平和垂直滚动量均限制在 -1200…1200 像素。拆分前后的累计滚动量保持一致，可用现有工具的 `duration` 和 `steps` 参数调整节奏。查看聊天历史时，应先把虚拟鼠标放在聊天内容区，再反复执行“中等距离滚动 → 截图 → 阅读”，不要尝试一次滚动到底。

## 输入实现

`type_text` 不读取 DOM、Accessibility UI Tree 或应用内部编辑器，也不修改剪贴板。macOS 通过真实 CoreGraphics Unicode 键盘事件输入文字，换行与 Tab 使用对应的真实按键事件；因此可以在保留剪贴板正文的同时输入标题，不再需要等待剪贴板恢复。

macOS 上，`type_text` 使用 CoreGraphics 的 `postToPid`，只向最近截图确认且仍在前台的进程发送文字、换行和 Tab。若无法确认目标或应用未响应，插件不会改用全局键盘事件重发。进程匹配无法证明焦点仍在同一输入框，操作前后都要核对截图。

普通文字和快捷键使用独立的事件源。文字事件不会携带修饰键，也不使用字母 A 的键码。若硬件或当前会话仍有 Command、Shift、Option、Control 或 Fn 处于按下状态，插件会阻止键盘输入。松开后先用 `observe_screen` 核对焦点。`key_press` 仍会通过系统键盘通道发送明确指定的按键组合，可能触发全局快捷键。

插件在发送每段文字前和输入结束后都会复核目标窗口及桌面活动。若中途切换窗口、检测到额外输入或无法确认目标，插件会停止发送并要求重新观察。即使返回错误，部分文字也可能已写入，切勿直接重发。仍需从画面核实输入框内容。

### macOS 单行输入核验

只在截图中已确认焦点、内容为空、没有敏感信息且能完整显示的单行输入框上使用。给 `type_text` 传 `verify_field: true` 和最新的 `observation_id`，用全局点坐标的 `region` 紧贴输入框文字区域。区域必须位于上次截图和前台窗口内，宽 16–1600 点，高 10–100 点。保持截图开启，不能同时使用 `wait_for_text`。

```json
{"observation_id":"<最新截图编号>","text":"Report A2","verify_field":true,"region":{"x":300,"y":180,"width":280,"height":32}}
```

文字限 2–128 个 UTF-16 单元，禁止控制键、换行和首尾空格。若操作前已识别到文字（包括占位文字），插件会拒绝输入。确认区域后仍通过原有的进程定向通道输入，不切换为全局按键。只有两次读到唯一且完整的同一行、大小写和空格均匹配才返回 `field_visible`。这只能证明指定区域中的可见文字。焦点、控件含义和提交结果仍需核对。

`field_unconfirmed` 表示内容无法核实，即使画面已经稳定也要先用 `observe_screen` 复查，禁止重输、回车或提交。插件不会保留原文用于跨调用复查。系统文件选择器请用下方的专用操作。

### macOS 系统文件选择器

已获授权的本地文件可以用 `select_file` 一次选中。先从最新截图确认系统「打开」面板已聚焦，且完整位于同一显示器内。传入当次文件绝对路径和截图编号。

```json
{"path":"/private/tmp/export/summary.pdf","observation_id":"LATEST"}
```

插件核实「打开」「取消」的位置，发送一次 `/`，检查新出现的「前往」面板和原有斜杠，输入路径并复查候选。确认只有一个高亮候选后，插件才在「前往」面板按一次回车。回到原窗口后，插件再次识别选中的完整文件名，返回一张新图和 `workflowReport`。此工具不点击「打开」，不上传。学习任务时，整次调用记为一个需要当次授权的检查点，路径作为变量绑定。独立 MCP 进程也可使用，无须保存模板。

目前支持中英文面板、带扩展名的可见文件、蓝色高亮的单行选择以及最多 128 个 UTF-16 单元的路径。焦点被抢、用户干预、额外候选、文件名省略或回执不确定时，先用 `observe_screen` 复查，禁止重发输入或重跑整段。

需要单步控制时按下列步骤操作。系统「前往」路径框可能由独立服务处理，不能用普通 `type_text` 代替。

1. 从截图确认系统文件选择器已取得焦点后，用 `key_press` 发送单个 `/`，带上最新 `observation_id`。保留截图，覆盖面板中心。如果新面板尚未出现，先用 `observe_screen` 复查，切勿补按。
2. 确认出现「前往」或 “Go to” 面板，路径栏仅有 `/`，并且结果包含 `filePickerPathReady=true`。调用 `enter_file_path`，例如 `{"path":"/tmp/example.txt","observation_id":"<最新截图编号>"}`。传完整绝对路径，限 2–128 个 UTF-16 单元。该机会只在同一窗口、桌面及输入状态下有效，最多保留 30 秒。
3. 插件从新画面核对标题、斜杠及窗口命中位置，检查修饰键后，通过系统会话键盘通道一次性输入首个斜杠后的文字。该通道由系统路由，无法像 `type_text` 一样锁定接收进程。避免在操作时切换焦点。工具不改剪贴板、不按回车、不选择或上传文件，也不会在普通输入失败后自动启用。
4. 候选行变化后，插件在两个独立画面中识别路径，识别后再检查最新像素。`file_path_visible` 表示路径栏完整匹配。`file_path_breadcrumb` 表示路径栏左侧被截断，可见末尾包含父目录和文件名，且高亮候选的每一段目录和文件名都与原路径一致。两种结果仍需核对候选项。只有文件名、目录不符、无法识别或候选未更新时返回 `file_path_unconfirmed`。先用 `observe_screen` 复查，无法核实就取消面板并用鼠标选择，不要回车或重复输入。

## 快捷键目录

内置目录只含少量通用 macOS、Finder、Safari 和 Chrome 快捷键。它不会读取应用菜单、DOM 或 Accessibility tree。

可通过 JSON 扩展或覆盖目录：

```bash
VISUAL_COMPUTER_USE_SHORTCUTS=/absolute/path/to/shortcuts.json \
  .build/release/visual-computer-use-mcp
```

格式见 [`shortcuts.example.json`](./shortcuts.example.json)。应用配置键使用 bundle identifier；`list_shortcuts` 默认针对当前前台应用。

## MCP 工具

| 工具 | 行为 |
| --- | --- |
| `check_permissions` | 检查 Screen Recording / Accessibility |
| `request_permissions` | 请求系统权限 |
| `observe_screen` | JPEG/PNG 全屏或区域截图 + 坐标映射 + 光标标记 |
| `move_mouse` | 移动自绘虚拟鼠标，不移动真实光标，然后截图 |
| `click` | 在虚拟鼠标热点位置发送真实点击，然后截图 |
| `scroll` | 发送真实滚轮事件，然后截图 |
| `type_text` | 用真实 Unicode 键盘事件输入，不改剪贴板；可选跳过中间截图 |
| `run_visual_steps` | macOS 专用，在同一窗口按受限标签导航或滚动到已知文字，返回最后一张图和进度 |
| `select_file` | macOS 专用，在已核实的系统「打开」面板选择并验证一个文件，停在打开之前 |
| `enter_file_path` | macOS 专用，在已核实的「前往」面板填写路径并返回新画面 |
| `key_press` | 发送真实组合键；可选跳过确定性中间截图 |
| `active_application` | 获取前台应用的公开进程元数据 |
| `activate_application` | 激活或启动应用，然后返回真实截图 |
| `list_shortcuts` | 查询前台应用的已知快捷键 |

## 安全边界

截图可能包含敏感信息；点击、输入、快捷键可能触发发送、删除、购买或权限变更。服务端为工具提供了 MCP annotations，但最终确认策略应由 MCP 客户端执行。动作后自动截图减少的是 MCP 往返次数，不会取消视觉确认：仍应先观察目标、移动并确认位置，再点击并检查结果。
