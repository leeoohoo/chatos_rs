# 桌面 PostgreSQL

macOS arm64 和 Windows x64 安装包携带 PostgreSQL 18.7。客户端按需初始化当前用户的本地实例，Host 和原生客户端持有进程租约。最后一个使用者正常退出时通过 pg_ctl 停库。异常退出后，下次启动会检查已有进程，由 PostgreSQL 自己执行崩溃恢复。应用不注册系统服务，不使用系统数据库，也不从旧客户端数据库导入数据。

## 开发和验证

在仓库根目录准备运行时。首次构建需要访问 Maven Central。脚本对下载内容和本地缓存都校验 SHA-256，之后可离线重建。应用运行时无需联网下载数据库。

```sh
python3 scripts/prepare-desktop-postgres.py
cargo build --locked -p chatos_desktop_postgres -p chatos_local_agent_host --bins
```

在 macOS 上可以用独立目录跑回归。测试会创建多个 schema，建议使用专用临时目录，测试进程全部结束后再清理。

```sh
export CHATOS_POSTGRES_ROOT="$(mktemp -d)/Application Support"
cargo test --locked -p chatos_desktop_postgres -p chatos_client_storage -p chatos_memory_core -p chatos_local_agent_host -p chatos_local_agent_runtime
swift test --package-path clients/macos --filter 'Postgres|NativeLocalAgentHostLifecycleTests'
```

调试版可以设置 `CHATOS_POSTGRES_HOME` 指向包含 bin、lib 和 share 的目录，Swift 测试还可以用 `CHATOS_POSTGRES_HELPER` 指向租约助手。发布版只使用安装包内的工具。Linux 仅供 Rust 开发，可通过 `CHATOS_POSTGRES_HOME`指定 PostgreSQL 18 的安装前缀，或使用 /usr/lib/postgresql/18。

## 打包

- macOS 的 `clients/macos/scripts/package-app.sh` 构建 Host 和租约助手，准备 arm64 服务端、libpq、语言模块和引导目录，逐项签名并验证。运行时目录为 `Contents/Resources/Tools/darwin-arm64/postgresql`。
- Windows 的 `npm --prefix clients/windows-react run prepare:sidecar` 在 Tauri 打包前生成 Host 和 `src-tauri/resources/postgresql`。构建机需有 Python 3 和 Visual Studio C++ x64 可再分发运行库。自动发现失败时将 `CHATOS_MSVC_REDIST` 指向 `VC/Redist/MSVC/<版本>/x64/Microsoft.VC143.CRT`。安装后 postgres.exe 位于应用旁的 `postgresql/bin`。用户无需单独安装数据库或编译工具。

## 数据和安全

- macOS 的正式数据目录为 `~/Library/Application Support/ChatOS/DesktopPostgres/18`，Windows 为 `%LOCALAPPDATA%\ChatOS\DesktopPostgres\18`。调试版默认在其下的 `development` 目录。各个 `.pgstore` 路径是 schema 标识，路径的规范化结果决定 schema，移动目录或更改标识会切换存储空间。附件、剪贴板载荷和 HookData 仍在各自的业务目录。
- macOS 只开放用户私有 Unix socket，Windows 仅监听 127.0.0.1 上的动态端口。数据库开启页校验和、fsync、完整页写和同步提交。客户端角色无超级用户权限，使用 SCRAM 认证。应用通过私有管道获取连接信息。不要输出连接字符串或复制凭据到命令行。
- 初始化和建表分别使用目录锁、事务锁保护。Host 的结构版本与 IPC 版本独立。遇到不支持的数据目录或结构版本会报错并保留数据。不要删除锁文件、凭据、pg_wal 或单个关系文件尝试修复。
- 备份前先退出所有桌面客户端与 Host，确认数据库干净停机。完整保留 store 目录（含 client.secret 和 data）以及关联的附件目录，限制备份访问权限。数据库校验和不能替代备份。业务数据未额外做磁盘加密，建议启用 FileVault 或 BitLocker。

## 升级与重新配对

- macOS 通过原有根工作区验证项目目录后，会在本机项目库中保存卷标识、文件编号、创建时间和规范路径的摘要。重新配对时，只有原登记的相对路径非空、当前授权仍是文件系统根目录且目录摘要一致，才会自动更新工作区编号。仅凭旧的 `local://connector` 链接无法替换授权，请从项目列表重新打开项目。
- 如果旧授权已失效且没有可核对的目录身份，应用会保留原登记。外接卷离线时先恢复挂载。目录已经更换、无法确认原位置或旧版本曾将项目指向 `/` 时，请先核对实际目录，再继续执行任务。升级不会自动更改已经写入的有效登记。
- Host 在每个 PostgreSQL 存储中保存独立的 Hook 输出标识。新文件在 `.hook-outputs` 下使用该标识作为前缀。过期记录仍按七天保留期清理。启动时只回收属于本库、没有引用且已满七天的输出文件。旧版无前缀文件可能由多个存储共用，记录到期后文件仍会保留。备份时请保留该目录，不要仅凭新库的记录判断旧文件是否仍被使用。
