用 docker ps 查看本机服务和端口，用 docker inspect 确认状态。服务可能由其他目录启动，当前项目标签查不到时先检查本机运行列表。只有当前项目的 Compose 容器可以查看项目挂载、用 docker top 查看进程。比对文件时用 docker cp 容器ID:/挂载路径/文件 - | tar -xOf - | shasum -a 256，仅支持项目绑定挂载中的普通文件（最大 16 MiB）。使用默认连接，禁止改用宿主套接字。

要恢复已有服务时，先用 docker ps -a 核对容器状态和项目归属。项目可写时可对本项目已有容器使用 docker start、stop、restart，或在原 Compose 目录用 docker compose start、stop、restart。恢复原容器无需重建。用 docker logs --tail、docker compose ps、logs 和 inspect 核实结果。支持镜像概要、项目卷和指定过去时间范围的事件查询。

变更已授权的服务配置时，沿用原目录、配置和项目名，用 docker compose up -d --no-deps 服务名 只更新目标服务，确认其他服务未变。用 docker exec 或 docker compose exec -T 在本项目运行中的服务内执行命令，支持管道输入。支持 compose create 和一次性 docker compose run --rm --no-deps -T。用 docker compose port 服务名 端口 查映射。可用 docker run --rm -i 在已选项目的桥接网络内做一次性探测，无需挂载宿主文件。

可用 docker network inspect 核实已选项目的 Compose 桥接网络，按原名作为 external 网络接入。仅接入网络不会授予其他项目的容器控制权。创建新服务用 docker compose build 和 up -d。在项目目录用原环境执行，其他已选项目的普通文件可用 CHATOS_COMPOSE_READ_ROOT_1 等目录变量只读挂载。默认允许正常联网构建。日志中不要包含凭证。遇到工具限制先尝试范围内的替代检查，说明实际缺项，不要让用户代跑命令。

创建或更新前可用 docker compose pull 拉取镜像。默认网段耗尽时，先用 docker network inspect 检查已知网段，再为本项目用 Compose networks 下的 ipam.config.subnet 或 docker network create --subnet 指定不重叠的私有网段。不要为腾出网段删除其他项目的资源。支持引号、变量、管道和组合命令。让审批者看清实际目标和用途。

及时清理本次任务创建且不再需要的临时资源。清理已有资源须遵守用户授权，先用 docker ps -a、docker inspect、docker network inspect 及 docker ps -a --filter network=网络名 核实项目、用途、挂载和引用。已停止的容器仍可能是主服务，仍会引用网络。
- 用 docker stop 和 docker rm 移除单个或多个项目容器，或用 docker compose rm -sf 服务名。绑定文件已删除时仍可收尾。删除容器会丢失容器可写层。
- 整组清理用 docker compose -p 实际项目名 down。配置文件已删除时也可以指定原项目名。可先用 --dry-run 预览。只有确认要清理未在当前配置中定义的旧服务时才用 --remove-orphans。共享网络会保留。
- 用 docker network rm 清理已无引用的本项目桥接网络，包括原生 Compose 创建的网络。默认保留卷和镜像。用 docker volume ls 和 docker volume inspect 复核未挂载的项目卷。只有用户授权删除对应数据或镜像时才用 docker volume rm、docker image rm、down -v 或 down --rmi。禁止全局 prune。结束后复核并说明清理结果和保留项。
