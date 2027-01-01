# Task 结果上报与交付

## 谁决定结果

Agent 根据用户目标和实际执行情况判断任务结果。ChatOS 负责记录、传递和展示结果，按任务状态调度依赖。用户仍可手动审核交付物。主聊天、私聊和群聊创建的执行任务遵循同一规则。

- 普通最终回复直接结束执行。运行正常结束时，缺少单独的验收报告不会让任务受阻。
- 通过 `task_run_process_report_outcome` 上报时，只要求 `result_status`，支持 `succeeded`、`failed` 和 `blocked`。旧版字段 `status` 仍可读取。报告一经记录即可结束本次执行，无需模型再转述一次。
- `final_response` 保留 Agent 的交付原文，省略时可显示 `reason`。只提供状态时，系统不生成业务判断。独立的用户问题随回执送达。
- 工具超时、退出码和部分输出留在执行记录中供 Agent 判断。程序不比对工具调用编号、输出片段或检查项来改写任务结果。预期的超时可以是验证目标的一部分。
- 执行过程中的取消、实际运行失败、授权检查及结果未知的写操作沿用各自的处理流程。结果未确认的操作不会因此自动重放。

## 任务上下文和可选记录

`acceptance_criteria`、`expected_outputs`、`final_response_max_chars` 和 `verification_contract` 用于向执行者传递要求。`acceptance_report_version` 标识上下文格式。上报的 `acceptance_checks`、`verification_report` 和 `blocker` 可用于展示进度与安排后续工作。检查项缺失、未通过或未核实都不会覆盖 Agent 的总体结论。

例如用户要求测试超时恢复，Agent 可以提交下面的结果。

```json
{
  "result_status": "succeeded",
  "final_response": "首条命令按预期超时，随后只读查询成功。"
}
```

运行记录中的 `task_acceptance` 保存 Agent 报告。前置任务摘要可携带报告状态、实际字符数和用户指定的长度。Host 不生成字数是否合格的判定。新规则不回写历史记录，也不会重新启动已结束的任务。

## 已完成前置与回调

跨图引用成功 Task 时，新任务需在创建事务中判断其前置已满足，不能只因“存在前置”而永久 pending。调度前的只读快速检查也识别满足条件的旧 pending 记录，再在事务内按 owner 解除等待；未完成前置、跟进hold、定时执行和写入冲突约束不取消。不为旧 A/B 重跑或重复发开始回调。

`progress_summary` 的开始/完成是同一个状态消息：真实开始时创建“已开始”，完成后更新为“已完成”，另有最终综合交付。开始与完成事件都保留，但会话回看不会出现两条重复状态。引用历史任务的图节点不会触发一次新的开始回调。Windows应保持这些语义，不能把引用旧成功节点等同于重新执行。

## 配置刷新与执行中断

macOS启动先用IPC-only进程加载持久状态，再恢复带凭据的worker。后续控制面刷新必须复用相同owner、相同凭据环境的worker，不能无条件restart。生命周期仅保留长度分隔的SHA-256指纹，不记录凭据原文。能力/schema/model revision仍照常发布；真正变更的凭据（包括memory token）暂缓应用并明确提示用户，在任务完成后正常重新启动应用。当前不提供运行中凭据热替换或无损drain，不能用“查询当前空闲后立即重启”绕过并发领取竞态。Windows原生生命周期也应遵循此原则。

恢复与联网刷新必须使用一致的模型凭据装配规则：先加载同owner持久模型的有效本地凭据，再以当前目录的权威凭据覆盖匹配key。历史模型不在当前可选目录中不等于密钥发生变化；保留其环境变量供冻结Run使用，不将其重新加入联网刷新后的可选模型或扩充能力权限。缺失、空白凭据和不匹配的credentialRef不加载，规范化变量名碰撞拒绝。真正新增模型key、密钥轮换或memory token变更/缺失仍暂缓；不是凭据热更新。Windows应对齐此规则，避免每次启动后因历史目录过滤反复提示重开。

shared Host将过期模型claim恢复为 `model_ready` 或 `continuation_ready` 并自动续跑，同时归还本次未提交step占用的iteration。模型输出只有在 `commit_step` 持久化后才会创建工具调用，因此单纯重放模型生成不会重复外部副作用。只有副作用工具租约过期、执行结果确实未知时才进入 `needs_review`，运行记录保存保守诊断并要求用户检查，绝不自动重放。

历史 `needs_review` 且terminal outcome为空的Run，仅在同owner下存在 `claim_expired_needs_review` 事件时补齐上述诊断。保留原中断时间、Task状态和任务版本，不生成新Run；已有诊断不覆盖，其他原因的needs_review不改写。旧状态消息可原地补齐说明，不重复创建开始通知。

回填旧尝试时，只有Task仍blocked、无active Run、该Run仍是最新尝试才允许修复其会话回调。若已经成功重试或正在执行新尝试，只补齐旧Run的诊断，不覆盖当前或历史成功消息。

回调事件ID不能只由Run version或内容摘要决定：显示修复可能不改变Run version，且同一内容可能先前已经出现。消息内容/metadata比较在写事务内判定幂等，完全相同则不写消息、不增加会话版本、不新增事件；确有消息变化时为这次变更生成独立UUID事件ID。不得用忽略所有UNIQUE冲突掩盖错误。恢复为以前出现过的内容仍必须成功，并且随后重复回放无增量。Windows应沿用shared Host的事件，不自行拼装旧版事件ID。

macOS CI必须先构建真实Rust Host、执行storage历史回归，再运行Swift生命周期与工作区集成测试。设置 `CHATOS_REQUIRE_NATIVE_HOST_TESTS=1` 后，缺失或不可执行的Host必须失败，不能XCTSkip。联系人/会话加载、相同凭据PID复用、改变凭据不终止旧进程、旧诊断回填不覆盖成功重试及回调修复循环均为回归重点。

## 待检查任务的取消

宠物对needs_review显示“取消任务”时，底层必须允许用户取消对应blocked Task，不能仅因Task是阻塞终态而拒绝。取消的是后续工作流，不是对原步骤副作用的认证或撤销：Task与未完成的依赖后续变为cancelled，原needs_review Run、terminal outcome、时间和版本保留。真正失败或成功的历史Task不伪装成被取消的执行。owner、当前任务版本、命令幂等和级联数量约束继续有效。

该Task从active Run投影移除；保留的未知Run仍可在执行历史查看。取消blocked Task时发布task_cancelled事件，触发宠物重新查询，不依赖纯UI隐藏；回调显示Task的实际取消时间，而不是旧Run中断时间。取消失败必须在当前浮窗中明确显示原因，不能只在另外的任务列表渲染错误。Windows原生取消入口及错误显示应对齐这些语义；shared Host已实现持久状态处理。

## Windows 对齐

1. 为单Task及批量item的 schema 增加同一可选长度字段，不增加工具，也不增加单Task不拆分理由。
2. 恢复旧配置时对**新能力revision**增补 schema，保留已安装插件选择、模型选项等动态字段；不覆盖旧 Run 快照。
3. 两个调研 companion (`requirement_survey_create` / `requirement_plan_save`) 都去重，迁移重复运行应零发布；仍只生成新revision，不修改历史。
4. Windows 展示 shared Host 保存的 Agent 原文和 Task 状态。Run 正常结束也可能对应 Agent 明确上报的失败或受阻。
5. UI 如展示验收证据，明确它是 worker 记录，不包装成独立审计认证；可从 terminal `task_acceptance` 读取，旧结果保持兼容。

## 回归重点

- 首次上报即保存完整原文，覆盖预期超时后查询成功、没有检查清单、检查项与总体结论不同、超过建议字数等情况。
- 普通回复和仅上报状态都可完成执行。Agent 明确上报失败或受阻时，依赖任务继续等待。
- 私聊、群聊、任务详情和桌面宠物显示一致。允许展示用户问题及历史报告，同时保留取消、授权和防重复执行检查。
