# ChatOS Local Agent Host v54 · 委托、变更与交付

适用分支为 3.1.0.5 与 3.1.0.6。桌面和 Host 按 v54 一起构建，版本不匹配时拒绝请求。会话历史、调度和旧回执的已有语义见 [v53](../v53/README.md)。本分支未发布。

## 需求与方案

3.1.0.6 增加账号级摘要查询和人工修订请求。见[入口、状态与授权约束](../../../docs/requirements-and-plans.md)和[跨端样例](fixtures/requirement-records.json)。

## 群聊

创建群聊只需要名称。成员可以在建群后邀请。普通消息发给全体成员，使用 @ 时只有点名的成员会被唤醒。每条消息最多唤醒 12 位成员，人数超限时需点名。成员回复不会自动唤醒全群。

- 群聊不绑定项目。发送时可清空选择、选一个或多选，最多 32 个。消息及其回复保存发送时的项目快照。Mac 对所选项目开放目录、文本搜索和文件片段读取。Windows 将所选项目名称传给模型，不授予本地项目文件访问权。
- 群内没有项目经理、团队待办或交付页面。项目页继续显示项目会话和私聊的交付记录。成员的群聊记忆按账号、群、成员和项目集合隔离。
- 为保留历史和引用，房间沿用 `project_team` 类型，使用 `group:<房间 ID>` 作为内部会话标识。它不对应项目注册表中的项目。升级保留成员和历史消息，清除经理及默认接收人，取消旧群本地未完成投递并阻止旧待办自动调度。已发出的外部操作仍需单独核实。

## 变更协议

- 先以 `get_delivery_target` 读取账号、原消息、任务及所在会话或房间共同定位的目标。项目会话从回调定位原用户消息。私聊改令还要匹配房间暂停代次。
- [变更命令](fixtures/request-task-change.json) 同时比较任务版本、要求版本、最近审核 ID。客户端为一次明确操作生成一个操作 ID。原样重试复用 ID，修改内容后生成新 ID。相同账号复用 ID 提交不同请求会冲突。
- [成功回执](fixtures/task-change-success.json) 给出提交阶段。传入操作 ID 再读目标可查询当前进度。[冲突](fixtures/task-change-conflict.json) 时保留草稿，重新核实原目标和当前版本。不能将目标变更降级为普通发言。
- 微信在已有设备和会话路径下使用 `POST tasks/{task_id}/changes` 和 `GET tasks/{task_id}/changes/{operation_id}?source_message_id=…`。三个版本字段用十进制字符串。桌面从登录态确定账号。旧消息或指导请求如带任务 ID，只允许核对已保存的同一历史回执。
- `record` 只记录并阻止旧任务继续领取。用户确认后，Mac 用 `apply` 派发同一版要求。`dispatch` 一次记录并派发。`cancel` 限已暂停的私聊。执行中的模型或工具、结果待核验、受保护的依赖等可能阻止派发。派发沿用原任务身份，新 Run 保留先前已完成的操作引用。已发生的外部操作不会撤销。

| 阶段 | 用户能确认的事实 |
| --- | --- |
| recorded | 变更已保存，等待明确处理 |
| queued | 已提交调度，尚未绑定新 Run |
| applied | 新 Run 已读取本版要求，结果仍需核验 |
| superseded | 有后续操作取代这次未执行的要求 |
| cancelled | 选中任务已取消 |

## 使用与恢复

1. 在私聊暂停后等已开始的调用收尾。多项工作先选目标，再提交新要求或取消。部分继续后可再次全部暂停。按原计划继续不会发送输入框草稿。
2. 私聊库先写准备记录，Host 提交后再确认并终止旧沟通检查点。断线后重新进入房间，按原操作 ID 核对。保留待核验的调用和原始证据，避免手工删除暂停、回执或检查点。
3. 项目交付列表读取时检查账号、项目及快照。私聊和会话原文在授权后按 ID 打开，语音仅提示回原私聊核对。
4. Mac 启动参数 `-ChatOSDisableTaskChanges YES` 可停止新变更。保持 v54 服务可用，以便读回执、核对未确认的操作并恢复已准备的事务。开关不会撤销已启动的任务。

## 部署与回退

- 先在隔离环境备份同一时间点的 Host 库、群聊库、文件与附件。Host 的 1 → 2 迁移与房间屏障在一个事务内安装，Mac 群聊库通过 4 → 5 迁移保存原有变更记录，通过 5 → 6 解开群与项目的绑定。Windows 群聊库执行一次 `group_chats` 升级。两库分别提交。保留原数据路径和已授权的外部卷。
- 联调顺序为全部 Relay 实例的旧入口保护、匹配的桌面与 Host、最后开启支持任务变更的小程序。混用旧端时检查普通消息、停止和查旧回执。确认设备归属、登录账号、任务来源三者一致。
- 发现误投、未知副作用、跨账号显示或重复写入时，停止扩量，关闭新增变更并暂停相关任务。用脱敏操作 ID、版本、Run 和工具回执定位。先核实外部效果，再决定是否继续。不要记录私聊内容、模型凭据或文件正文。
- 优先使用能读新结构的配套维护包修复。旧程序无法保证识别暂停与变更记录。仅当恢复演练已通过且升级后写入全部核对，才可在停写后成套恢复备份。不可单独降级一个库。
- 发版负责人需记录客户端、Host 与 Relay 构建号、备份位置、恢复演练和回滚责任人。先内部测试，再按邀请范围逐步放开。每阶段覆盖正常提交、并发冲突、离线重连，出现错目标或重复执行应立即停发。

## 回归与边界

在仓库根目录准备 PostgreSQL 18 及前端依赖。使用独立临时目录执行测试。

```sh
export CHATOS_POSTGRES_ROOT="$(mktemp -d)"
export CHATOS_POSTGRES_HOME="$PWD/.build/desktop-postgres/18"
bash scripts/verify-repository.sh quality
bash scripts/verify-repository.sh rust-fmt
bash scripts/verify-repository.sh native-platform
cargo test --locked -p chatos_client_storage --lib -- delivery_ direct_room_pause_survives project_graph_index --nocapture
cargo test --locked -p local_connector_service_backend
npm --prefix clients/wechat-miniprogram run typecheck
npm --prefix clients/wechat-miniprogram test
npm --prefix clients/windows-react run typecheck
npm --prefix clients/windows-react test
cargo test --locked --manifest-path clients/windows-react/src-tauri/Cargo.toml --lib --test delivery
```

- 已覆盖同会话 A、B 隔离，手机和两个审核窗口竞争，操作 ID 重放，原手机回执随 Mac 派发推进，旧调用不再领取，私聊准备后及 Host 提交后重启，Host 升级失败回滚与二次重开，关闭写入口后读取回执。
- 活动摘要测试在聊天页读取纯历史 1、10、30、31 条时均为 0 次 Host 摘要请求。1、64、65 个活跃目标分别为 1、1、2 次。运行状态页单独按页读取本地历史。次数不含暂停查询和按需详情。
- Apple M2 Max、macOS 27.2.1、调试构建，隔离 PostgreSQL 18。单次样本中 1 万条同时间目标分 40 页读取，未重复、遗漏或混入其他项目。Host 存储首批 256 条初次读取 97.7 ms，随后 20 次 p50 为 58.7 ms，p95 为 60.7 ms，完整遍历 1.33 s。界面仍在 Mac 端汇总两侧精简记录并每次展示 40 条，尚未验证用户可见首屏 p95 或两秒内刷新。
- 发布前还需验证跨卷中断和成套恢复，实机微信离线重开、旧端组合及分布式 Relay，Windows 安装包与配套 Host，真实模型和测试项目的端到端操作。使用合成客户数据，核对导出只保留姓名、私聊只预览、并行文案任务未被改写。不得对线上文件或发布目标执行演练。
