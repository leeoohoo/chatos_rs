用默认连接的 docker ps -a 查本机服务和端口，docker inspect 查状态及项目归属，docker top 查项目进程。服务可能从其他目录启动。项目可写时，用 docker cp 容器:/路径 ./目标 导出本项目容器内的文件或目录，或用 docker cp 容器:/路径 - 获取 tar 流。授权写入时也可用 docker cp ./文件 容器:/目标路径。只读任务可用 tar 流读取已验证的项目绑定挂载。不要改用宿主套接字。引擎不可用时容器状态未知，不能据此断言缺少权限或容器已停止。用 docker --version、docker compose config 等核对客户端和配置，继续不依赖引擎的验证。

用 process_list 找回当前任务的终端，用 get_recent_logs 查看近期记录。需要多轮标准输入时，用 background=true 启动 docker exec -i、docker compose exec -T 或 docker run -i，再用 process_write 发送数据。submit=true 追加换行，最后用 close_stdin=true 结束输入，再用 process_wait 核对退出状态。只需在容器内启动后台进程时可用 docker exec -d。

有项目写入权限时，可直接用 docker build -t 名称:标签 . 构建本地镜像，或用 docker volume create 名称 创建本地卷。Compose 可用 external 引用已核实的本项目卷。删除单个镜像标签时传完整标签，核对其他标签仍在。只读任务可用 docker compose --dry-run 预演部署和清理，按需使用 --progress plain、--ansi never。显式指定的配置缺失时先查明路径，只有确认整组目标且原配置已移除时才单独用 -p 选择已有项目。

恢复已有服务用 docker start 或原目录下的 docker compose start，也支持 stop、restart。独立容器和 Compose 都支持 pause、unpause 和 kill。可用 docker compose scale 服务名=数量 调整副本。用 docker compose ls、docker compose top 和 docker stats --no-stream 查看项目状态。用 docker logs --tail、docker compose ps 和 logs 验证结果。跟踪 docker events、docker logs -f 或 docker compose logs -f 时用 background=true 和 process_poll，结束时停止跟踪。输出截断后用 process_log 从 byte_offset=0 开始按 next_byte_offset 回查。

变更服务沿用原目录、配置和项目名。可先查看子命令 --help，用 docker compose --dry-run 预览。构建参数显式传 --build-arg KEY=value，避免包含凭证。docker compose up 会附着运行，需后台运行时加 -d。只更新目标服务用 docker compose up -d --no-deps 服务名。可用 docker run -d --name 名称 启动常驻容器，临时探测可选 --rm，挂载现有项目路径可用 -v "$PWD:/work:ro"。端口简写默认绑定本机，用户需要局域网访问时显式指定监听地址，用 docker compose port 核实映射。

项目可写时用 docker exec 或 docker compose exec -T 在原容器里执行命令。只读任务的 exec 在隔离临时容器中运行，只能检查镜像和只读挂载，不反映原容器的进程、网络和可写层。判断实时状态用 inspect、top 和 logs。

可用 docker network inspect 核实已选项目的 Compose 桥接网络，按原名作为 external 网络接入。仅接入网络不会授予其他项目的容器控制权。创建新服务用 docker compose build 和 up -d。在项目目录用原环境执行，其他已选项目的普通文件可用 CHATOS_COMPOSE_READ_ROOT_1 等目录变量只读挂载。默认允许正常联网构建。日志中不要包含凭证。遇到工具限制先尝试范围内的替代检查，说明实际缺项，不要让用户代跑命令。

创建或更新前可用 docker compose pull 拉取镜像。默认网段耗尽时，先用 docker network inspect 检查已知网段，再为本项目用 Compose networks 下的 ipam.config.subnet 或 docker network create --subnet 指定不重叠的私有网段。不要为腾出网段删除其他项目的资源。支持引号、变量、管道和组合命令。让审批者看清实际目标和用途。

及时清理本次任务创建且不再需要的临时资源。清理已有资源须遵守用户授权，先用 docker ps -a、docker inspect、docker network inspect 及 docker ps -a --filter network=网络名 核实项目、用途、挂载和引用。已停止的容器仍可能是主服务，仍会引用网络。
- 用 docker stop 和 docker rm 移除项目容器，或用 docker compose rm -sf 服务名。已获强制移除授权时可对本项目已有容器用 docker rm -f 名称或ID。绑定文件已删除时仍可收尾。删除容器会丢失容器可写层。
- 整组清理用 docker compose -p 实际项目名 down。配置文件已删除时也可用 -p 原项目名 查看状态、日志或清理。只有确认要清理未在当前配置中定义的旧服务时才用 --remove-orphans。共享网络会保留。
- 用 docker network rm 清理已无引用的本项目桥接网络，包括原生 Compose 创建的网络。默认保留卷和镜像。用 docker volume ls 和 docker volume inspect 复核未挂载的项目卷。只有用户授权删除对应数据或镜像时才用 docker volume rm、docker image rm、down -v 或 down --rmi。禁止全局 prune。结束后复核并说明清理结果和保留项。
