import ChatOSCore
import Foundation

extension NativeMCPRemoteConnectionController {
    static let readOnlyNames: Set<String> = [
        "test_connection", "read_file", "download_file", "list_directory",
        "stat_file", "read_file_range", "job_status",
    ]

    static var extendedDefinitions: [NativeJSONValue] {
        let text = NativeJSONValue.object(["type": .string("string"), "minLength": .number(1)])
        let size = integer(minimum: 1, maximum: NativeRemoteJobs.maximumBytes)
        let table: [String: NativeJSONValue] = ["database": text, "schema": text, "table": text]
        return [
            definition(name: "stat_file", description: "查询远端普通文件大小、时间和权限，不读取内容。",
                       properties: ["path": text], required: ["path"]),
            definition(name: "read_file_range", description: "读取非敏感 UTF-8 文本。offset 从零开始，指定 lines 时按行，否则按字节。使用 next_offset 翻页。",
                       properties: ["path": text, "offset": integer(minimum: 0, maximum: 9_007_199_254_000_000),
                                    "lines": integer(minimum: 1, maximum: 2000),
                                    "max_bytes": integer(minimum: 4, maximum: 65_536)], required: ["path"]),
            definition(name: "download_to_staging", description: "异步直传远端普通文件到本机任务私有存储，内容不进入工具记录，校验 SHA-256。请用 job_status 查询。",
                       properties: ["path": text, "max_bytes": size], required: ["path"]),
            definition(name: "export_to_staging", description: "通过远端 psql 只读导出指定 PostgreSQL 表的二进制 COPY 流到本机任务私有存储。依赖主机已有认证，默认 public 模式。",
                       properties: table.merging(["max_bytes": size]) { a, _ in a }, required: ["database", "table"]),
            definition(name: "import_staged_file", description: "将已校验的 PostgreSQL 二进制 COPY 文件追加导入本机项目的离线容器已有表。需要完整容器 ID、项目写入和终端权限。成功后释放文件。",
                       properties: table.merging(["container_id": text, "artifact_id": text]) { a, _ in a },
                       required: ["artifact_id", "container_id", "database", "table"]),
            definition(name: "start_command", description: "异步执行长耗时 SSH 命令，仅返回任务状态和退出码。使用 job_status 等待结果。取消或超时后先核对远端状态。",
                       properties: ["command": text, "timeout_seconds": integer(minimum: 1, maximum: 3600),
                                    "allow_dangerous": .object(["type": .string("boolean")])], required: ["command"]),
            definition(name: "job_status", description: "按当前运行的 job_id 查询进度、速度、预计剩余时间和完成后的 artifact_id 与校验值。",
                       properties: ["job_id": text, "wait_seconds": integer(minimum: 0, maximum: 20)], required: ["job_id"]),
            definition(name: "cancel_job", description: "取消本任务的传输或命令，释放隔离文件。无法保证远端命令已回滚。",
                       properties: ["job_id": text], required: ["job_id"]),
        ]
    }

    func callScoped(
        name: String, arguments args: [String: NativeJSONValue], scope: NativeRemoteJobScope,
        project: URL?, jobs: NativeRemoteJobs
    ) async throws -> NativeJSONValue {
        func number(_ key: String, _ fallback: Int, _ range: ClosedRange<Int>) throws -> Int {
            guard let value = args[key] else { return fallback }
            guard case let .number(raw) = value, let parsed = Int(exactly: raw), range.contains(parsed) else {
                throw NativeRemoteFailure.invalidArgument
            }
            return parsed
        }
        func table() throws -> NativeRemoteTable {
            try NativeRemoteTable(database: requiredString(args, "database"),
                                  schema: args["schema"] == nil ? "public" : requiredString(args, "schema"),
                                  table: requiredString(args, "table"))
        }
        switch name {
        case "job_status":
            return try await jobs.status(requiredString(args, "job_id"), scope: scope,
                                         wait: number("wait_seconds", 0, 0...20))
        case "cancel_job":
            return try await jobs.cancel(requiredString(args, "job_id"), scope: scope)
        case "import_staged_file":
            guard let project else { throw NativeRemoteFailure.denied }
            let target = try table()
            let container = try requiredString(args, "container_id")
            return try await jobs.consume(requiredString(args, "artifact_id"), scope: scope) { file in
                try await target.importFile(file, containerID: container, project: project)
            }
        case "upload_project_file":
            guard let project else { throw NativeMCPRemoteConnectionError.projectContextRequired }
            return try await uploadProjectFile(args, projectRoot: project)
        case "download_to_staging", "export_to_staging", "start_command":
            let operation: NativeRemoteJobs.Operation
            if name == "start_command" {
                let command = try requiredString(args, "command")
                guard !Self.isDangerous(command) || args["allow_dangerous"] == .bool(true) else {
                    throw NativeMCPRemoteConnectionError.dangerousCommand
                }
                operation = .command(command, try number("timeout_seconds", 600, 1...3600))
            } else if name == "download_to_staging" {
                operation = .download(try requiredString(args, "path"))
            } else {
                operation = .export(try table())
            }
            let draft = try await provider.resolvedDraft(id: scope.connection)
            let limit = try number("max_bytes", 1024 * 1024 * 1024, 1...NativeRemoteJobs.maximumBytes)
            return try await jobs.start(scope: scope, operation: operation, stream: .init(draft: draft), limit: limit)
        case "stat_file", "read_file_range":
            let path = try requiredString(args, "path")
            let stream = NativeRemoteStream(draft: try await provider.resolvedDraft(id: scope.connection))
            if name == "stat_file" {
                let info = try await stream.stat(path)
                return .object(["size_bytes": .number(Double(info.size)), "modified_unix": .number(Double(info.modified)),
                                "permissions": .string(info.mode)])
            }
            return try await stream.range(path, offset: number("offset", 0, 0...9_007_199_254_000_000),
                                          lines: args["lines"] == nil ? nil : number("lines", 1, 1...2000),
                                          limit: number("max_bytes", 16384, 4...65536))
        default:
            return try await call(name: name, arguments: args)
        }
    }
}
