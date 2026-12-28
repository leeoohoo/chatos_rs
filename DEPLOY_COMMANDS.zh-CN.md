# Docker 部署命令速查

## 3.1.0.5 配置清理的升级顺序

首次升级前备份 `configuration_center` 数据库。先更新 `plugin-management-backend` 和 `local-connector-service-backend`，确认插件目录和设备运行配置可正常读取，再更新 `configuration-center-backend` 和 `admin-console-frontend`。旧版插件服务启动时要求提供连接器检查结果的缓存有效期和工具快照大小上限，旧版连接器启动及返回运行配置时要求提供三项任务复核阈值和两项提示词缓存开关。

新版配置中心启动时会清理这 7 个键及其历史快照和草稿中的对应值，保留任务迭代上限和其他修改。回滚配置版本不会恢复这些键。如需回退服务二进制，先恢复兼容的配置中心和配置数据，再回退依赖它的两个服务。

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
# 所有云服务和三个正式插件
./scripts/deploy-online.sh all

# 所有云服务 / 所有后端 / 所有前端
./scripts/deploy-online.sh cloud
./scripts/deploy-online.sh cloud-backends
./scripts/deploy-online.sh cloud-frontends

# 只部署 APISIX 和公网 Nginx 路由配置
./scripts/deploy-online.sh gateway

# 一个或多个指定服务
./scripts/deploy-online.sh service plugin-management-backend local-connector-service-backend

# 一个、多个或全部插件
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
