# Chat OS 安装与部署指南

当前项目以 Docker Compose 作为云端/服务器部署入口。旧的宿主机 systemd、nginx 模板、远程 rsync 脚本、Windows/WSL 启动脚本已经不再维护。

## 1. 前置依赖

- Docker Engine
- Docker Compose v2，也就是 `docker compose`
- Git，可选；如果不是通过 git 获取部署文件，可以不装
- Bash
- Python 3.9 或更高版本，用于读取部署配置和生成网关、监控配置
- OpenSSL（生成和校验 Configuration Center mTLS 证书）
- 可选：`make`

服务器部署使用镜像运行文件：`docker/compose.yml`。本地源码构建只在 `docker/compose.build.yml` overlay 里启用。

## 2. 准备配置

```bash
cp docker/bootstrap.conf.example docker/bootstrap.conf
```

至少检查这些引导值：

- `POSTGRES_ADMIN_PASSWORD`
- `POSTGRES_APP_PASSWORD`
- `POSTGRES_MIGRATION_PASSWORD`
- `VALKEY_PASSWORD`
- `HARNESS_ADMIN_PASSWORD`
- 10 个 `CONFIG_CENTER_*_CALLER_SIGNING_SECRET`

JWT、OpenAI、SMTP 和服务间业务密钥不放在该文件中，统一通过配置中心发布。

Configuration Center 的内部 Snapshot/heartbeat 只监听独立 mTLS 端口。Compose 从
`CONFIG_CENTER_MTLS_DIR` 挂载私有 CA、服务端证书和每个调用方独立的客户端身份；这些
文件不得提交到 Git。非生产环境执行 `docker/deploy.sh up` 时会在缺失时生成，生产环境
必须提前从部署 Secret 系统提供。也可以显式生成：

```bash
scripts/generate-config-center-mtls.sh docker/secrets/config-center-mtls
```

内部服务使用调用方专属启动签名根和短期 token；浏览器管理接口使用 User Service Bearer，不再使用全局 operator token 或内置 system client。

开发环境可以先用默认值跑通；共享环境和生产环境必须把上面列出的外部可见密钥换成强随机密钥。

## 3. 启动

```bash
docker/deploy.sh up
```

默认模式会从 GHCR 拉取 CI 已构建好的镜像并启动，不需要在部署机器上编译 Rust 或前端。

默认 `docker/compose.yml` 不包含 `build:` 配置；部署机器只要能拉镜像，就不会触发本地源码构建。

等价 Make 入口：

```bash
make docker-up
```

如需使用本地源码重新构建镜像：

```bash
docker/deploy.sh dev
# 或
make dev
```

重复部署但不需要拉最新镜像时，用快路径跳过 pull：

```bash
docker/deploy.sh fast
# 或
make docker-fast
```

本地只改了某个服务时，不要全量 `dev`，直接重建对应 Compose service：

```bash
docker/deploy.sh rebuild local-connector-service-backend
docker/deploy.sh rebuild memory-engine-backend
docker/deploy.sh build-services
# 或
make docker-rebuild SERVICES="local-connector-service-backend"
```

部署脚本默认会在成功更新镜像后自动清理 `<none>:<none>` dangling 镜像。如果调试时需要保留这些镜像，可以在 `docker/bootstrap.conf` 里设置：

```env
CHATOS_DOCKER_PRUNE_DANGLING_IMAGES=false
```

## 4. 常用运维命令

```bash
docker/deploy.sh ps
docker/deploy.sh logs
docker/deploy.sh logs local-connector-service-backend
docker/deploy.sh restart
docker/deploy.sh fast
docker/deploy.sh dev
docker/deploy.sh rebuild local-connector-service-backend
docker/deploy.sh build
docker/deploy.sh clean-images
docker/deploy.sh down
docker/deploy.sh reset
```

`reset` 会删除 Compose volumes，包括 PostgreSQL 数据，仅用于需要清空环境的时候。

本机开发测试如果不想频繁构建 Docker 镜像，可以使用宿主机开发栈：

```bash
make local-dev
make local-dev-status
make local-dev-stop
```

这个入口只用 Docker 启动 PostgreSQL/Harness 等基础依赖，先完成 8 个隔离 database 的 provisioning 和 migration，再在宿主机运行业务服务，并自动在 `.chatos-local-dev/config-center-mtls/` 生成本机开发证书。DB Connection Hub 已归档到 `docs/db_connection_hub/`，不会启动。

## 5. 默认端口

- 官网：`39251`
- 统一 API 网关：`9080`
- Configuration Center 内部 mTLS：`39272`（仅服务调用，不对浏览器开放）
- Harness Web：`3000`
- Harness SSH：`3022`
- User Service：`39191`
- User Service backend：`39190`
- Memory Engine：`4178`
- Memory Engine backend：`7081`
- Local Connector Service backend：`39230`
- Official Website：`39251`
- Official Website backend：`39250`
- PostgreSQL host port：`5433`

端口可以在 `docker/bootstrap.conf` 里覆盖。

## 6. CI 镜像

CI 会把自研服务镜像推送到 GHCR。默认配置：

```env
CHATOS_DOCKER_MODE=prebuilt
CHATOS_IMAGE_NAMESPACE=ghcr.io/leeoohoo
CHATOS_IMAGE_TAG=latest
```

部署机器只需要 Docker 和 Compose：

```bash
cp docker/bootstrap.conf.example docker/bootstrap.conf
docker/deploy.sh up
```

如果 GHCR package 不是公开可读，部署机器需要先登录：

```bash
docker login ghcr.io
```

如果要部署某次固定 CI 构建，把 tag 改成对应提交：

```env
CHATOS_IMAGE_TAG=sha-<commit>
```

本地源码构建入口使用 `docker/compose.build.yml` overlay；CI 会同时校验运行 Compose 和本地构建 overlay。

## 7. Harness

Harness 作为独立微服务纳入 Docker 栈：

- Compose 服务名：`harness`
- 默认访问地址：`http://localhost:3000`
- 默认 SSH 端口：`3022`
- 账号、仓库元数据和 CI 配置使用 PostgreSQL 中的 `harness` 数据库。启动时由 `postgres-provision` 创建独立角色 `harness_app`，Harness 负责建表和升级。
- Git 文件和制品存放在 `harness-files` 卷。生产环境请在启动前单独设置 `HARNESS_APP_PASSWORD`，使用 URL 安全字符。未设置时沿用 `POSTGRES_APP_PASSWORD`。
- 镜像：`harness/harness`

已有部署需先备份并核对原来的 `harness-data` 卷。新配置会启动独立的空实例，不会自动迁移旧账号、仓库或流水线。需要保留旧实例时，请先完成数据导入与验证再切换流量。备份新版时请同时保存 PostgreSQL 数据和 `harness-files` 卷。

根目录 `harness/` 是独立 Git checkout，不纳入父仓库提交。更新 Harness 源码时进入该目录使用它自己的 Git：

```bash
cd harness
git status
git pull
```

新工作区如需恢复源码副本：

```bash
git clone https://github.com/leeoohoo/harness.git harness
```

Harness 使用 Apache License 2.0。开源说明见 `THIRD_PARTY_NOTICES.md`，原始 license/notice 保留在 `harness/LICENSE` 和 `harness/NOTICE`。

当前 Compose 默认开启 `HARNESS_PROVISIONING_ENABLED=true`，`user_service` 会把 Harness API 地址指向 `http://harness:3000`。

## 9. 原生客户端

`local_connector_service` 在 Docker 栈中运行；访问工作区、本机凭据和设备能力的 Local Connector 已内置于 macOS 客户端。新的 Windows React 客户端将在 Tauri 原生层接入同一个 Rust Local Agent Host。

```bash
make build-macos-client
make test-macos-client
```

旧 Windows C# 客户端已经删除。新的 Windows 构建与安装流程将在 `clients/windows-react` 工程骨架完成后提供，当前实施依据见 [Windows React 实施方案](./clients/windows-react/docs/01-macos-first-refactor-and-windows-react-plan.md)。

## 10. 检查

```bash
make smoke
```

这会检查仓库约束、脚本语法和 Docker Compose 配置。

Rust 相关检查：

```bash
cargo fmt --check
cargo check
```

## 11. 旧部署入口

以下路径已经被移除或不再作为部署入口：

- 宿主机 systemd/nginx 安装模板
- `deploy_remote_prod.sh`
- 根目录和各服务的旧 `restart_services.sh`
- Windows/WSL PowerShell 启动脚本
- 本地多进程 Mongo/startup helper

后续部署请统一从 `docker/deploy.sh` 和 `docker/compose.yml` 维护。
