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

候选回放可以设置 `MEMORY_ENGINE_REPLAY_BASELINE_P95_MS`，以相同环境中的基线热态 P95 校验 10% 的预算。回放会写入虚构夹具，仅接受本地数据库地址。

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

语义误并率需要对真实候选逐对标注。线上只读抽样发现 152 条项目记忆与源摘要有重叠，并选出了 304 对高文本相似候选。需单独验证模型判定的准确率以及接近线上流量和数据分布时的延迟。

## 并发复测与线上只读核验

并发回放可设 `MEMORY_ENGINE_REPLAY_CONCURRENCY=8`。复测给基线和候选写入相同的词法投影，候选额外保存结构化事实值。在两个干净数据库、每侧 400 次热态查询的复测中，重复事实估算 token 从 7,800 降到 0，关键事实命中两侧均为 400，隔离标记命中两侧均为 0。热态 P95 从 14.15 ms 变为 13.63 ms，首轮 P95 从 27.10 ms 变为 32.44 ms。

`dream-production-overlap.sql` 在只读事务里抽取最近 40 条有效项目派生关系，输出聚合数。最后一次运行比较了 462 条字符串事实，找到 42 对有引用的高相似候选，其中 3 对满足相同事实键、值、类别、相容时间和单来源引用。生产数据库迁移仍为 29，真实语义判定需用已标注候选和冻结模型答复复放。

## 其他回归

在迁移过的隔离库设置 `MEMORY_ENGINE_DATABASE_URL`，从同一提交执行后端测试。两项历史重建测试各使用独立库，避免共享队列上的全局领取互相影响。

```sh
cargo test --offline --manifest-path memory_engine/backend/Cargo.toml \
  --bin memory_engine -- --test-threads=1 --skip history_migration_contracts
```

另外分别运行 `history_repair_quarantines_untrusted_outputs_and_restores_partition_backlog` 和 `rebuild_rearm_preserves_attempt_history_and_resets_retry_budget`。关系复核、版本争抢、历史状态、原文保留、跨范围召回、独立证据和擦除回归均包含在后端测试中。

`forgetting_project_fact_preserves_provably_independent_evidence` 从生成提交写入会话摘要及项目派生事实，再从项目视角遗忘一条事实。它用无查询词的 compose 检查会话和项目的剩余事实，以及撤回前后召回版本的变化。它还检查生成输入是否已退出、原文是否仍能从授权历史读取，以及父摘要有两条匹配且其中一条引用缺失时是否停用相关输入。用含 71 条原始记录、31 条事实投影和 63 个召回版本的本地迁移 46 快照升级到 47，原始记录和投影数量一致，63 个版本均递增。

## 语义判定评测

评测文件用 JSON 数组保存批次。每个批次包含 `pairs`、`model_response` 和 `expected`。候选与模型答复沿用后台判定协议，`expected` 为与候选顺序一致的人工标签。标签可用 `equivalent`、`left_superseded`、`right_superseded`、`conflict`、`distinct` 和 `review`。脱敏时对同一事实、输出和证据使用一致的替代 ID，保留决定时序、数量、否定和适用范围的文字。

评测重放冻结答复，使用实际发布前的判定逻辑，并统计误并、漏并和转人工复核数量。脚本读取本地文件，评测期间无模型调用。

```sh
MEMORY_ENGINE_DREAM_LABELED_REPLAY=/path/to/labeled-replay.json \
  cargo test --offline --manifest-path memory_engine/backend/Cargo.toml \
  --bin memory_engine dream_semantic_precision_replay -- --ignored --nocapture
```
