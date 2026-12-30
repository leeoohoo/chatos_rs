# Docker 部署命令速查

## 3.1.0.5 配置归属与首次升级

配置中心内置 34 项业务策略。用户服务管理登录、注册、令牌、微信和 Harness 开通策略。插件管理控制自动同步和包大小。本地连接器管理设备接入、远控与会话策略。平台与共享管理模型预算和 Agent 执行限制。已有自定义值保留，不能通过自定义参数写入服务环境变量。

`crates/chatos_service_runtime/src/config_sources.tsv` 记录了原有 164 项的归属。`deployment` 表示部署文件与 Compose 管理的参数，`internal` 表示程序维护的技术值，`policy` 表示配置中心管理的策略。表中只列键和映射，不保存任何实际值。不要把整张表复制进部署文件。

### 首次从旧版迁移

1. 暂停配置发布，处理包含移管项的草稿。备份 `configuration_center` 数据库、现用 `docker/bootstrap.conf`、证书、连接器签名密钥与旧版镜像。备份和转存文件含凭证，只能保存在服务器的受保护目录中。不可提交、粘贴到聊天或打印完整 Compose 配置。
2. 在生产机上用目标提交的代码执行下列检查。第一条迁移命令仅通过 PostgreSQL 只读会话核对数据，第二条创建仅属主可读写的新文件，不覆盖已有文件。脚本拒绝多活环境、冲突的共享凭证、未处理的移管草稿和非默认技术值。遇到这些情况先核实差异，分环境制定迁移计划，不手填版本标识绕过检查。

```bash
umask 077
root=/opt/chatos-deploy
old="$root/current/docker/bootstrap.conf"
next="$root/bootstrap.$(git rev-parse HEAD).conf"
python3 scripts/migrate-config-sources.py --bootstrap "$old"
python3 scripts/migrate-config-sources.py --bootstrap "$old" --output "$next"
```

3. 校对新文件。旧发布版中显式调整过的部署值优先，例如连接器公网地址和插件跨域来源。中心空值沿用原部署文件，例如微信三项凭证。默认值交由新部署模板或程序提供。核对数据库、Valkey、SMTP、JWT、用户加密密钥、旧密钥列表、服务间共享密钥及签名文件的挂载路径。若 `LOCAL_CONNECTOR_MEMORY_ASSERTION_SECRET` 过去使用示例值，须按环境补齐有效密钥并与校验方保持一致。确认 `LOCAL_CONNECTOR_TRUSTED_RELAY_PUBLIC_KEYS` 是与私钥匹配的 JSON 公钥表。微信服务端凭证必须同时提供或全部留空。微信小程序码版本沿用配置中心的已发布值。未配置 OTLP 地址时不导出追踪数据。
4. 在服务器验证部署文件。`POSTGRES_SERVER_MAX_CONNECTIONS` 必须覆盖四项服务各自的连接池上限乘以副本数、独立同步服务的 10 个连接及预留容量。部署脚本还会校验生产凭证和证书。

```bash
CHATOS_DOCKER_BOOTSTRAP_FILE="$next" bash docker/deploy.sh validate-postgres-budget
CHATOS_DOCKER_BOOTSTRAP_FILE="$next" bash docker/deploy.sh render-routes
docker compose -f docker/compose.yml -f docker/compose.platform.yml --env-file "$next" config --quiet
```

5. 在开发机上用同一提交分两次发布。第一阶段只升级三个读取策略的后端。部署脚本仅在首次迁移时选用对应提交的 root 属主、权限 0600 的新文件。旧配置中心可继续下发旧快照，新后端只接受业务策略映射。确认登录、微信会话、插件同步、连接器签名和设备接入正常后再执行第二阶段。期间不发布新的配置版本。

```bash
export CHATOS_DEPLOY_BRANCH=3.1.0.5
./scripts/deploy-online.sh service user-service-backend plugin-management-backend local-connector-service-backend
./scripts/deploy-online.sh status
# 第一阶段健康检查和功能验证通过后单独执行
./scripts/deploy-online.sh service configuration-center-backend admin-console-frontend
./scripts/deploy-online.sh status
```

6. 核对内置项数量、原登录限制、微信版本、模型预算和服务快照。新中心在清理前核对 `CONFIG_CENTER_MIGRATED_RELEASE_IDS` 与活跃版本。若版本已变化，先从原部署备份和最新版本重新导出并核对，重新部署三个后端。清理后重启不再需要该标识。妥善归档转存文件，避免重复使用。之后只通过部署文件调整连接与凭证，按界面标注发布策略。轮换 `USER_SERVICE_SECRET_KEY` 时把原密钥加入 `USER_SERVICE_PREVIOUS_SECRET_KEYS`，按逗号分隔，直至完成存量数据重加密并验证解密。

中心升级会重建历史快照，并移除移管项和先前废弃的 7 个键。业务策略回滚不会恢复这些值。若要回退旧二进制，应停止新中心写入，恢复升级前的配置库和部署文件，恢复旧中心并确认快照正常后，再回退依赖服务。仅切回旧镜像无法恢复已清理的数据。

新建环境直接使用 `docker/bootstrap.conf.example`，替换示例凭证并准备签名文件和公钥表，无须执行旧库转存。`python3 scripts/tests/test_code_quality_config_sources.py` 使用模拟数据离线验证迁移和 Compose 接线，不启动容器。

## 自定义服务端口

在 `docker/bootstrap.conf` 中设置 `USER_SERVICE_PORT`、`PLUGIN_MANAGEMENT_SERVICE_PORT` 和 `LOCAL_CONNECTOR_SERVICE_PORT`。插件内部 mTLS 端口使用 `PLUGIN_MANAGEMENT_INTERNAL_MTLS_PORT`。显式配置的完整 URL 仍然优先，调整端口时要一起核对这些地址，尤其是已有的 `LOCAL_CONNECTOR_PUBLIC_BASE_URL`。

`make docker-config` 可以先检查配置。`docker/deploy.sh` 启动时会根据有效端口生成 APISIX 和 Prometheus 配置。修改监听端口时要一同更新调用方、网关和已启用的监控服务。只重启单个服务不会重建其他容器。使用 `make local-dev` 时，本地启动脚本按宿主机地址和端口分别生成路由。可用 `bash scripts/local-dev-stack.sh render-routes` 单独检查生成结果。

直接调用 Docker Compose 并指定非默认端口时，先运行下面的预检。第二个环境文件把两个挂载路径传给 Compose。省略它会继续挂载默认路由。端口变化后重新生成，后续启动命令也要传入这两个环境文件。

```bash
mkdir -p .chatos
docker/deploy.sh render-routes > .chatos/routes.env
docker compose -f docker/compose.yml -f docker/compose.platform.yml \
  --env-file docker/bootstrap.conf --env-file .chatos/routes.env config --quiet
```

## 只发布 Memory 同步服务

在已配置生产 SSH 权限的开发机上进入仓库，确认 `3.0.9.25` 已提交并推送。先执行 `./scripts/deploy-online.sh status`，确认没有其他发布在运行。备份生产库 `memory_engine` 后执行以下命令。

```bash
CHATOS_DEPLOY_BRANCH=3.0.9.25 ./scripts/deploy-online.sh service memory-engine-backend gateway-config
./scripts/deploy-online.sh status
```

第一条命令会在后台构建 Memory、运行数据库迁移、切换 API 和网关、移除旧 Worker，再检查匿名同步返回 401、旧接口返回 404。重复查看状态，直到本次提交显示 `status=complete` 和 `stage=healthy`。独立复查时，在生产机 `/opt/chatos-deploy/current` 执行 `bash scripts/check-memory-deploy.sh https://gateway.jgoool.com`。无需在服务器配置个人模型 Key。旧版客户端需升级。

## 一键部署生产环境

在仓库根目录执行：

```bash
./scripts/deploy-online.sh
```

不带参数时会显示交互菜单。也可以直接指定范围：

```bash
# 所有云服务和默认插件
./scripts/deploy-online.sh all

# 所有云服务 / 所有后端 / 所有前端
./scripts/deploy-online.sh cloud
./scripts/deploy-online.sh cloud-backends
./scripts/deploy-online.sh cloud-frontends

# 只部署 APISIX 和公网 Nginx 路由配置
./scripts/deploy-online.sh gateway

# 一个或多个指定服务
./scripts/deploy-online.sh service plugin-management-backend local-connector-service-backend

# 指定插件，或用 all 发布默认插件
./scripts/deploy-online.sh plugin computer-use
./scripts/deploy-online.sh plugin browser
./scripts/deploy-online.sh plugin document
./scripts/deploy-online.sh plugin browser computer-use
./scripts/deploy-online.sh plugin all

# 查看部署阶段、当前 Release 和服务状态
./scripts/deploy-online.sh status

# 持续查看指定服务日志，按 Ctrl-C 退出
./scripts/deploy-online.sh logs plugin-management-backend
```

指定服务部署只构建所选镜像，并且只重启使用这些镜像的运行服务。例如选择 `local-connector-service-backend` 时只重启对应的 Companion Relay 服务；没有选择的容器不会重启。`gateway` 只更新 APISIX 与公网 Nginx 配置。`cloud`、`cloud-backends`、`cloud-frontends` 和 `all` 是显式的批量范围。

生产云服务部署要求当前位于 `3.0.9.25` 分支、所有已跟踪文件均已提交，并且提交已经推送到 `origin/3.0.9.25`。本地未跟踪且不会进入 Release 的目录不会阻断部署。插件部署会安全地提示输入管理员密码；自动化环境可通过 `CHATOS_DEPLOY_ADMIN_PASSWORD` 提供。插件管理和管理员登录均通过统一管理端网关访问，不依赖服务自身端口。

## 首次启动

```bash
cp docker/bootstrap.conf.example docker/bootstrap.conf
# 填写引导配置，并明确设置以下生产门禁：
# POSTGRES_IMAGE=postgres:18.6-bookworm@sha256:<digest>
# EXPECTED_MIGRATED_USER_COUNT=<Mongo 权威用户数>
# EXPECTED_MIGRATED_WECHAT_IDENTITY_COUNT=<未撤销的微信身份数>

# 只启动 PostgreSQL、创建隔离 database/role，并执行全部 schema migration
docker/deploy.sh postgres-prepare

# 先 dry-run，再执行一次性用户迁移；连接串不要写进脚本或日志
export SOURCE_USER_MONGO_URL TARGET_USER_POSTGRES_URL
cargo run --manifest-path tools/postgres-user-migration/Cargo.toml -- \
  --mongo-database user_service \
  --all-users \
  --expected-user-count "$EXPECTED_MIGRATED_USER_COUNT" \
  --dry-run
cargo run --manifest-path tools/postgres-user-migration/Cargo.toml -- \
  --mongo-database user_service \
  --all-users \
  --expected-user-count "$EXPECTED_MIGRATED_USER_COUNT" \
  --apply

# 数量、密码散列格式和身份外键全部通过后才允许启动应用
docker/deploy.sh verify-user-import
docker/deploy.sh up
```

默认会拉取 GHCR 预构建镜像。

如果存在微信小程序身份，在迁移命令中同时加入 `--include-wechat-identities`。生产 `up`、
`restart` 和单服务 `rebuild` 都会重复执行用户导入门禁，避免空库启动后静默创建错误管理员。

## 本地源码构建启动

```bash
docker/deploy.sh dev
```

## 查看状态

```bash
docker/deploy.sh ps
```

## 查看日志

```bash
docker/deploy.sh logs
docker/deploy.sh logs local-connector-service-backend
docker/deploy.sh logs harness
docker/deploy.sh logs memory-engine-backend
```

## 重启

```bash
docker/deploy.sh restart
```

`restart` 默认仍使用预构建镜像；本地构建重启用：

```bash
docker/deploy.sh restart-dev
```

## 只构建镜像

```bash
docker/deploy.sh build
```

## 停止

```bash
docker/deploy.sh down
```

## 清空环境

```bash
docker/deploy.sh reset
```

`reset` 会删除 volumes，包括 PostgreSQL 数据。

## 校验 Compose 配置

```bash
docker compose -f docker/compose.yml -f docker/compose.platform.yml config
docker compose -f docker/compose.yml -f docker/compose.platform.yml -f docker/compose.build.yml config
```

## Make 快捷入口

```bash
make docker-up
make dev
make docker-ps
make docker-logs
make docker-restart
make docker-down
make docker-reset
```

`make docker-up` 使用预构建镜像；`make dev` 使用本地源码构建。
