# Memory Engine 做梦验收

回放在两个独立的本地 PostgreSQL 数据库中执行。基线为 `b7fe6fc28`。候选使用 `3.0.9.23` 的当前代码。两边使用同一份 `src/services/context/replay.rs`，从实际 compose 服务函数读取结果。候选数据库还会发布夹具中的事实版本，覆盖项目当前视图和会话历史同时召回的路径。

每组有 40 个查询场景。两次独立验证都有相同的结果，项目摘要复述其中一次。另有一条独立的项目交接事实和一条其他项目的隔离标记。回放统计临界事实命中、重复事实 token、隔离标记命中以及首轮和热态延迟。首轮共 40 次。热态统计预热后 400 次。

## 复现

1. 为基线和候选分别准备空的本地数据库，数据库名以 `memory_dream_` 开头。分别用对应代码的迁移程序初始化。
2. 将候选的 `memory_engine/backend/src/services/context/replay.rs` 复制到基线检出目录的相同路径。在基线的 `services/context/mod.rs` 添加 `#[cfg(test)] mod replay;`。
3. 在两个检出目录各执行一次迁移和回放。把示例 URL 换成该检出对应的数据库。

```sh
export MEMORY_ENGINE_REPLAY_DATABASE_URL=postgresql://postgres@127.0.0.1:54396/memory_dream_replay
MEMORY_ENGINE_MIGRATION_DATABASE_URL="$MEMORY_ENGINE_REPLAY_DATABASE_URL" \
  cargo run --offline --manifest-path memory_engine/backend/Cargo.toml --bin migrate
cargo test --offline --manifest-path memory_engine/backend/Cargo.toml \
  --bin memory_engine dream_compose_replay -- --ignored --nocapture --test-threads=1
```

候选回放可分别设置 `MEMORY_ENGINE_REPLAY_BASELINE_P95_MS` 和 `MEMORY_ENGINE_REPLAY_BASELINE_COLD_P95_MS`，用相同环境中的基线 P95 校验热态及首轮的 10% 延迟预算。设置 `MEMORY_ENGINE_REPLAY_SAMPLE_PATH` 可将每次查询耗时保存到新 JSON 文件。每组使用独立文件，将同一侧各组的 `cold_ms` 和 `hot_ms` 分别合并后计算 P95。回放会写入虚构夹具，仅接受本地数据库地址。

可设置 `MEMORY_ENGINE_REPLAY_MIN_CONNECTIONS` 在计时前建立指定数量的连接。默认使用 SQLx 的最小连接数 `0`，和此前的回放一致。回放报告的 `pool_open_ms` 单独记录连接池打开耗时，两侧对照使用相同的池配置。

## 2026-12-10 本地结果

| 指标 | 基线 | 做梦 |
| --- | ---: | ---: |
| 热态查询 | 400 | 400 |
| 留下的同文验证观察 | 1,200 | 800 |
| 重复事实估算 token | 5,200 | 0 |
| 关键交接事实命中 | 400 | 400 |
| 越权内容命中 | 0 | 0 |
| 热态 compose P95 | 7.21 ms | 6.93 ms |
| 首轮 compose P95 | 7.82 ms | 14.37 ms |

线上只读抽样发现 152 条项目记忆与源摘要有重叠，并选出了 304 对高文本相似候选。语义误并率通过真实候选的证据参考判定与模型答复对照计算。接近线上流量和数据分布时的延迟需单独测量。

## 并发复测与线上只读核验

并发回放可设 `MEMORY_ENGINE_REPLAY_CONCURRENCY=8`。复测给基线和候选写入相同的词法投影，候选额外保存结构化事实值。在两个干净数据库、每侧 400 次热态查询的复测中，重复事实估算 token 从 7,800 降到 0，关键事实命中两侧均为 400，隔离标记命中两侧均为 0。热态 P95 从 14.15 ms 变为 13.63 ms，首轮 P95 从 27.10 ms 变为 32.44 ms。

`dream-production-overlap.sql` 在只读事务里抽取最近 40 条有效项目派生关系，输出聚合数。最后一次运行比较了 462 条字符串事实，找到 42 对有引用的高相似候选，其中 3 对满足相同事实键、值、类别、相容时间和单来源引用。该次核验的生产数据库迁移为 29。

## 事实文档查询剖析

限定召回文档 ID 后再查事实与归并标注。在本地 PostgreSQL 18 的相同虚构夹具上启用 `pg_stat_statements.track_planning`，每组回放有 560 次事实文档查询。规划从 572 次、累计 1,513 ms 降至 72 次、累计 233 ms，执行时间从 179 ms 变为 212 ms。

关闭规划采样，各用干净数据库交替回放三组，每组首轮 40 次、热态 400 次，查询并发为 8。

| P95 | 基线三组 | 候选三组 |
| --- | --- | --- |
| 热态 | 34.23 / 34.26 / 31.50 ms | 30.27 / 25.67 / 22.91 ms |
| 首轮 | 41.73 / 41.54 / 41.49 ms | 82.46 / 86.47 / 54.75 ms |

在另一套本地实例上停用规划采样后复跑三组，热态 P95 的三组中位数从 13.85 ms 降至 11.35 ms，首轮从 23.47 ms 升至 31.43 ms。各候选组关键事实命中 400 次、重复事实估算 token 为 0、隔离标记命中为 0。首轮延迟高于 10% 的预算，仍需验证。

将会话摘要、项目和 Agent 记忆的选择与事实渲染合进同一条 SQL 后，使用干净源码和数据库完成五组成对回放。

| P95 | 基线五组 | 候选五组 | 两侧中位数 |
| --- | --- | --- | --- |
| 热态 | 14.26 / 14.61 / 13.37 / 13.80 / 13.48 ms | 9.43 / 9.02 / 9.53 / 8.40 / 9.61 ms | 13.80 / 9.43 ms |
| 首轮 | 22.30 / 24.05 / 24.29 / 23.68 / 24.39 ms | 32.90 / 28.05 / 27.38 / 27.28 / 37.34 ms | 24.05 / 28.05 ms |

每组仍保留两次独立观察和关键项目交接事实，重复事实估算 token 由 7,800 降至 0，隔离标记命中为 0。首轮中位数高出基线 16.7%。PostgreSQL 回归另行覆盖会话摘要与其他项目记忆共用 ID 时的隔离。

客户端回退到缓存时会核对召回版本。迁移 48 让多类文档共用 ID 的来源失效旧缓存。用迁移 47 的回归库分别验证了既有版本从 2 升为 3、隐式版本从 0 升为 1。其余来源的版本校验值一致，原始记录均为 75 条。

### 首轮分段与结构化文档传输

在隔离检出目录分别记录连接申请及查询耗时，8 并发的三组首轮中，文档读取阶段的连接申请 P95 为 9.57–13.42 ms，取得连接后的 P95 为 11.50–13.71 ms。热态分别为 2.64–3.30 ms 和 1.68–2.04 ms。合并已发布事实查询及关闭连接预检分别做了对照，两个实验的首轮中位数均高于现有实现的对应回放结果。

结构化文档已从事实字段重建，查询结果因此省去了重复的归档正文和载荷。在同一份本地夹具中，给 2 条会话摘要和 1 条项目记忆填充长归档文本，查询结果的 JSON 字节数从 237,454 降至 4,246。文档 ID、可见性、载荷类型、当前目标和事实的联合校验值一致。

用 `cargo test --release` 编译基线和候选，8 并发、8 组独立数据库交替回放，按查询合并样本。

| 指标 | 每侧样本 | 基线 | 候选 |
| --- | ---: | ---: | ---: |
| 首轮 compose P95 | 320 | 23.77 ms | 31.97 ms |
| 热态 compose P95 | 3,200 | 13.66 ms | 7.84 ms |
| 关键事实命中 | 3,200 | 3,200 | 3,200 |
| 越权内容命中 | 3,200 | 0 | 0 |

热态 P95 下降 42.6%，首轮 P95 上升 34.5%，首轮 10% 延迟预算仍未通过。macOS 本机编译为两侧采用了相同的宿主过程宏调试符号和链接器参数。

另做了按单个授权文档读取事实的实验。单请求的 PostgreSQL 规划耗时从 6.32 ms 降为 5.02 ms，召回行一致。8 并发、每侧 320 次首轮的对照中，基线、分支现状和实验的首轮 P95 分别为 27.03、33.69 和 31.67 ms。停用规划采样后，在两侧都先建立 12 条连接的对照中，基线与实验为 24.57 和 28.02 ms。实验建立连接池的各组中位数为 25.36 ms，首轮仍比同配置基线慢 14.0%。这两种实验配置均未通过首轮预算。

## 其他回归

在迁移过的隔离库设置 `MEMORY_ENGINE_DATABASE_URL`，从同一提交执行后端测试。两项历史重建测试各使用独立库，避免共享队列上的全局领取互相影响。

```sh
cargo test --offline --manifest-path memory_engine/backend/Cargo.toml \
  --bin memory_engine -- --test-threads=1 --skip history_migration_contracts
```

另外分别运行 `history_repair_quarantines_untrusted_outputs_and_restores_partition_backlog` 和 `rebuild_rearm_preserves_attempt_history_and_resets_retry_budget`。关系复核、版本争抢、历史状态、原文保留、跨范围召回、独立证据和擦除回归均包含在后端测试中。

`compose_reads_published_dream_states_and_conflicts_until_erasure` 通过生产使用的 compose 函数检查整理结果。三个派生事实对应两次有效观察，召回保留两次观察和三条来源引用。发布状态变更后，默认召回只带当前状态，按时间查阅仍能读取旧状态。冲突双方同时出现并标明尚未裁决。擦除后该会话的召回被拒绝。

`forgetting_project_fact_preserves_provably_independent_evidence` 从生成提交写入会话摘要及项目派生事实，再从项目视角遗忘一条事实。它用无查询词的 compose 检查会话和项目的剩余事实，以及撤回前后召回版本的变化。它还检查生成输入是否已退出、原文是否仍能从授权历史读取，以及父摘要有两条匹配且其中一条引用缺失时是否停用相关输入。用含 71 条原始记录、31 条事实投影和 63 个召回版本的本地迁移 46 快照升级到 47，原始记录和投影数量一致，63 个版本均递增。

## 语义判定评测

`dream-production-reference-labels.sql` 从生产历史的派生关系和原始记录覆盖生成可核实的参考判定。单一、完整覆盖的来源观察被逐字派生时判为等价。相同完成结果能分别追溯到不同工具调用及观测时间时判为独立事件。来源有歧义或覆盖缺失的候选保持待核实。脚本在有时限的只读事务中运行，输出匿名案例编号和证据类型。

迁移 29 的生产库抽查 100 条有效派生关系得到 818 对候选，其中 5 对可核实为等价，813 对依据现有规则待核实。这是参考判定覆盖率。模型表现需要把候选与开发环境生成的冻结答复对照后计算。隔离数据库中的同事件复述及不同工具调用夹具各生成 1 条对应参考判定。撤掉派生事实对应的原始引用后，两个参考判定都退出结果。

将覆盖验证的查询限制在单条引用，并使用哈希连接关联候选后，同样的 6 秒只读会话覆盖了 734 条有效派生关系。3,711 对候选中自动核实 6 对等价，3,705 对待核实。覆盖到的 6 对已生成私有的脱敏待审样本。这个子集覆盖可举证的精确复述，完整精确率验收还需要包含语义复述和相似的独立事件。

同一份派生关系核验另统计事实键、类别相同且原始引用完整的不同措辞候选。只读复测找到 517 对，其中 311 对的观察时间完全一致。跨摘要的 `dream-production-tool-evidence.sql` 核验同一线程和项目分区内的完成观察。在 1,070 条摘要中，有 859 条事实的全部引用均可追溯到单次工具调用，构成 183 对相似文字记录，且两次调用的记录时间不重叠。重复读取同一份板载状态也可能产生这种候选，因此逐对核查文字陈述的事件后才写入参考答案。本地脱敏批次包含 23 对等价和 5 对独立事件。

评测者根据原始记录的引用、时间和事件边界确定参考答案，把可举证的候选及对应答案保存在本地评测批次。证据不足的候选列为待核实。脱敏时对同一事实、输出和证据使用一致的替代 ID，保留决定时序、数量、否定和适用范围的文字。评测批次由执行评测的一方整理，用户无需逐对判断或编写 JSON。

回放文件以 JSON 数组保存批次，每批含 `pairs`、`model_response` 和 `expected`。`expected` 按候选顺序保存参考答案，可用 `equivalent`、`left_superseded`、`right_superseded`、`conflict`、`distinct` 和 `review`。

评测重放冻结答复，使用实际发布前的判定逻辑，并统计误并、漏并和转人工复核数量。自动归并精确率门槛为 99.5%，样本须包含应合并与应保留为独立事实的案例。把独立事件、尚未解决的冲突或不同状态版本错并在一起时，验收失败。报告列出两组参考案例的数量、答复通过捕获校验的样本数，以及自动归并精确率的 95% Wilson 区间。

在已有的 Memory Engine 开发环境中，用 `dream_capture_frozen_answers` 从脱敏候选和参考判定生成回放文件。指定开发账号后，程序通过 User Service 读取该账号已选的 Memory Engine 摘要模型，与后台「做梦」任务使用同一入口。它也使用后台相同的提示词、输出结构、令牌容量检查和响应校验，并将模型版本、请求及答复校验值保存到新的私有文件。输入批次含 `pairs` 和 `expected`。

```sh
MEMORY_ENGINE_DREAM_REFERENCE_REPLAY=/path/to/reference-replay.json \
MEMORY_ENGINE_DREAM_DEV_OWNER_USER_ID=development-account-id \
MEMORY_ENGINE_DREAM_LABELED_REPLAY=/path/to/labeled-replay.json \
  cargo test --offline --manifest-path memory_engine/backend/Cargo.toml \
  --bin memory_engine dream_capture_frozen_answers -- --ignored --nocapture
```

使用冻结文件执行离线回放。

```sh
MEMORY_ENGINE_DREAM_LABELED_REPLAY=/path/to/labeled-replay.json \
  cargo test --offline --manifest-path memory_engine/backend/Cargo.toml \
  --bin memory_engine dream_semantic_precision_replay -- --ignored --nocapture
```

### 已配置模型的真实答复

经授权对 28 对脱敏样本执行了 6 次现有模型请求。评测选用启用摘要模型的账号中记忆会话最多的账号。模型由现有 User Service 配置解析得到，为 `gpt-6.1-sol`，已发布能力版本为 `vendor-common-2026-11-12-v1`。样本和冻结答复保存在本地私有评测目录。28 对的请求与答复校验值均通过离线回放。

| 参考判定 | 样本 | 模型判定 | 发布规则结果 |
| --- | ---: | --- | --- |
| 同一事件 | 23 | 23 对等价 | 19 对自动归并，4 对保留原样 |
| 独立事件 | 5 | 4 对独立，1 对不确定 | 5 对保留原样 |

本样本的自动归并精确率是 19/19，误并为 0，等价事实归并率为 19/23。精确率的 95% Wilson 区间为 83.2%–100%。四对等价复述因限定条件校验仍保留原样。样本量和取样范围限制了结果可推及的范围。
