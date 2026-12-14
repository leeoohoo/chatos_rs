import ChatOSCodeReadWorkerClient
import ChatOSCore
import ChatOSProcessRuntime
import Darwin
import Dispatch
import Foundation

public actor NativeProjectRunService: ProjectRunServicing {
    private static let maximumPreferencesBytes = 4 * 1_024 * 1_024
    private static let processWaitQueue = DispatchQueue(
        label: "com.chatos.project-run.process-wait",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private let connector: NativeLocalConnectorService
    private let codeReadWorker: any CodeReadWorkerExecuting
    private let preferencesURL: URL
    private let maximumRetainedExitedInstances: Int
    private var rootsByProjectID: [String: String] = [:]
    private var analyses: [String: NativeProjectRunAnalysis] = [:]
    private var preferences: NativeProjectRunPreferences
    private var processes: [String: NativeProjectProcess] = [:]
    private var stateChangeContinuations: [
        String: [UUID: AsyncStream<Void>.Continuation]
    ] = [:]

    public init(
        connector: NativeLocalConnectorService,
        preferencesURL: URL,
        maximumRetainedExitedInstances: Int = 100,
        codeReadWorker: any CodeReadWorkerExecuting = CodeReadWorkerProcessClient.shared
    ) {
        self.connector = connector
        self.codeReadWorker = codeReadWorker
        self.preferencesURL = preferencesURL
        self.maximumRetainedExitedInstances = max(1, maximumRetainedExitedInstances)
        self.preferences = (try? Self.loadPreferences(from: preferencesURL)) ?? .init()
    }

    public func updateProjects(_ projects: [WorkspaceProject]) {
        let roots = Dictionary(
            uniqueKeysWithValues: projects.compactMap { project in
                project.rootPath.map { (project.id, $0) }
            }
        )
        analyses = analyses.filter { roots[$0.key] != nil && roots[$0.key] == rootsByProjectID[$0.key] }
        rootsByProjectID = roots
    }

    public func fetchCatalog(projectID: String) async throws -> ProjectRunCatalog {
        try await catalog(projectID: projectID, force: false)
    }

    public func analyze(projectID: String) async throws -> ProjectRunCatalog {
        try await catalog(projectID: projectID, force: true)
    }

    public func changes(projectID: String) async -> AsyncStream<Void> {
        let subscriberID = UUID()
        let pair = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        var projectContinuations = stateChangeContinuations[projectID] ?? [:]
        projectContinuations[subscriberID] = pair.continuation
        stateChangeContinuations[projectID] = projectContinuations
        pair.continuation.onTermination = { [weak self] _ in
            Task {
                await self?.removeStateChangeSubscriber(
                    subscriberID,
                    projectID: projectID
                )
            }
        }
        return pair.stream
    }

    public func fetchState(projectID: String) async throws -> ProjectRunState {
        let projectInstances = processes.values
            .filter { $0.projectID == projectID }
            .map(\.domainModel)
            .sorted { ($0.startedAt ?? .distantPast) > ($1.startedAt ?? .distantPast) }
        return .init(
            projectID: projectID,
            status: projectInstances.contains(where: \.isRunning) ? "running" : "idle",
            isBusy: false,
            isRunning: projectInstances.contains(where: \.isRunning),
            instances: projectInstances
        )
    }

    public func fetchEnvironment(projectID: String) async throws -> ProjectRunEnvironment {
        let catalog = try await catalog(projectID: projectID, force: false)
        guard let analysis = analyses[projectID] else { throw NativeProjectRunError.projectDirectoryUnavailable }
        return environment(projectID: projectID, catalog: catalog, analysis: analysis)
    }

    private func environment(projectID: String, catalog: ProjectRunCatalog, analysis: NativeProjectRunAnalysis) -> ProjectRunEnvironment {
        let selection = preferences.projects[projectID] ?? .init()
        let target = catalog.targets.first(where: { $0.id == catalog.defaultTargetID }) ?? catalog.targets.first
        func missingToolchains(_ target: ProjectRunTarget) -> [String] {
            target.requiredToolchains.filter { kind in
                if let selected = selection.selectedToolchains[kind], !selected.isEmpty {
                    return !FileManager.default.isExecutableFile(atPath: selected)
                }
                return analysis.toolchainOptions[kind]?.isEmpty != false
            }
        }
        let missing = target.map(missingToolchains) ?? []
        var issues = missing.map { kind in
            ProjectRunValidationIssue(
                kind: "error",
                message: "没有发现可用的 \(kind) 工具链",
                targetID: target?.id,
                targetLabel: target?.label,
                path: nil,
                hint: "请安装 \(kind)，或在工具链设置中选择可执行文件。"
            )
        }
        var javaRepair: ProjectRunJavaRepair?
        if let target, target.kind == "java", !missing.contains("java") {
            let configuredHome = selection.environmentVariables["JAVA_HOME"] ?? ProcessInfo.processInfo.environment["JAVA_HOME"]
            let installed = analysis.toolchainOptions["java"] ?? []
            let javaHome = launchJavaHome(selected: selection.selectedToolchains["java"], automatic: installed.first?.path, configuredHome: configuredHome)
            let reactor = catalog.targets.first {
                $0.manifestPath == target.manifestPath && $0.rebuildsMavenDependencies && missingToolchains($0).isEmpty
            }
            let latestRun = processes.values.filter { $0.projectID == projectID && $0.targetID == target.id && $0.javaHome == javaHome }
                .max { $0.startedAt < $1.startedAt }
            let result = NativeProjectJavaDiagnostics.preflight(
                target: target, reactor: reactor, javaHome: javaHome, installedJDKs: installed, failure: latestRun?.failureSummary
            )
            if let issue = result.issue { issues.append(issue) }
            if let repair = result.repair, missing.isEmpty || repair.targetID == reactor?.id { javaRepair = repair }
        }
        return .init(
            toolchainOptions: analysis.toolchainOptions,
            configurationFiles: analysis.configurationFiles,
            validationIssues: issues,
            selectedToolchains: selection.selectedToolchains,
            customToolchains: selection.customToolchains,
            environmentVariables: selection.environmentVariables,
            terminalUIEnabled: false,
            javaRepair: javaRepair
        )
    }

    public func applyJavaRepair(projectID: String, repair: ProjectRunJavaRepair) async throws -> ProjectRunCatalog {
        let catalog = try await catalog(projectID: projectID, force: true)
        guard let analysis = analyses[projectID], environment(projectID: projectID, catalog: catalog, analysis: analysis).javaRepair == repair else {
            throw NativeProjectRunError.javaRepairUnavailable
        }
        var updated = preferences
        var selection = updated.projects[projectID] ?? .init()
        selection.selectedToolchains["java"] = repair.javaPath
        selection.defaultTargetID = repair.targetID
        updated.projects[projectID] = selection
        try persistPreferences(updated)
        preferences = updated
        return self.catalog(projectID: projectID, analysis: analysis)
    }

    public func updateEnvironment(
        projectID: String,
        selectedToolchains: [String: String],
        customToolchains: [String: ProjectRunCustomToolchain],
        environmentVariables: [String: String]
    ) async throws -> ProjectRunEnvironment {
        var selection = preferences.projects[projectID] ?? .init()
        let previousPath = selection.environmentVariables["PATH"]
        selection.selectedToolchains = selectedToolchains.filter { !$0.value.isEmpty }
        selection.customToolchains = customToolchains
        selection.environmentVariables = environmentVariables
        preferences.projects[projectID] = selection
        if previousPath != environmentVariables["PATH"] { analyses[projectID] = nil }
        try persistPreferences(preferences)
        return try await fetchEnvironment(projectID: projectID)
    }

    public func setDefaultTarget(projectID: String, targetID: String) async throws -> ProjectRunCatalog {
        var catalog = try await catalog(projectID: projectID, force: false)
        guard catalog.targets.contains(where: { $0.id == targetID }) else {
            throw NativeProjectRunError.targetNotFound
        }
        var selection = preferences.projects[projectID] ?? .init()
        selection.defaultTargetID = targetID
        preferences.projects[projectID] = selection
        try persistPreferences(preferences)
        catalog.defaultTargetID = targetID
        catalog.targets = catalog.targets.map { target in
            var target = target
            target.isDefault = target.id == targetID
            return target
        }
        return catalog
    }

    public func start(projectID: String, targetID: String) async throws {
        let catalog = try await catalog(projectID: projectID, force: false)
        guard let target = catalog.targets.first(where: { $0.id == targetID }) else {
            throw NativeProjectRunError.targetNotFound
        }
        let selection = preferences.projects[projectID] ?? .init()
        for kind in target.requiredToolchains {
            if let selected = selection.selectedToolchains[kind], !FileManager.default.isExecutableFile(atPath: selected) {
                throw NativeProjectRunError.processLaunchFailed("找不到选中的 \(kind) 程序：\(selected)")
            }
        }
        let outputPipe = Pipe()
        let logBuffer = NativeProjectLogBuffer(initialText: "$ \(target.command)\n")
        NativeProcessPipeReader.install(
            on: outputPipe.fileHandleForReading,
            onData: logBuffer.append
        )
        let nullInput = open("/dev/null", O_RDONLY)
        guard nullInput >= 0 else {
            outputPipe.fileHandleForReading.readabilityHandler = nil
            throw NativeProjectRunError.processLaunchFailed("无法打开项目运行标准输入")
        }
        defer { close(nullInput) }
        let executable = "/bin/zsh"
        let environment = ProcessInfo.processInfo.environment.merging(selection.environmentVariables) { _, project in project }
        let tools = analyses[projectID]?.toolchainOptions ?? [:]
        let javaHome = target.requiredToolchains.contains("java") ? launchJavaHome(
            selected: selection.selectedToolchains["java"], automatic: tools["java"]?.first?.path, configuredHome: environment["JAVA_HOME"]
        ) : nil
        let arguments = launchArguments(
            shell: executable, target: target, selection: selection,
            toolchains: tools, javaHome: javaHome
        )
        var processID: pid_t = 0
        let spawnResult = Self.withCStringArray(arguments) { argv in
            Self.withCStringArray(environment.map { "\($0.key)=\($0.value)" }) { envp in
                chatos_spawn_process_group(
                    executable,
                    argv,
                    envp,
                    target.cwd,
                    nullInput,
                    outputPipe.fileHandleForWriting.fileDescriptor,
                    outputPipe.fileHandleForWriting.fileDescriptor,
                    &processID
                )
            }
        }
        outputPipe.fileHandleForWriting.closeFile()
        guard spawnResult == 0, processID > 0 else {
            outputPipe.fileHandleForReading.readabilityHandler = nil
            throw NativeProjectRunError.processLaunchFailed(
                String(cString: strerror(spawnResult))
            )
        }
        var startSeconds: UInt64 = 0
        var startMicroseconds: UInt64 = 0
        let hasProcessIdentity = chatos_process_start_time(
            processID,
            &startSeconds,
            &startMicroseconds
        ) == 0
        let instanceID = UUID().uuidString
        let instance = NativeProjectProcess(
            id: instanceID,
            projectID: projectID,
            targetID: targetID,
            name: target.label,
            cwd: target.cwd,
            processID: processID,
            hasProcessIdentity: hasProcessIdentity,
            processStartSeconds: startSeconds,
            processStartMicroseconds: startMicroseconds,
            outputPipe: outputPipe,
            logBuffer: logBuffer,
            isJava: target.kind == "java",
            javaHome: javaHome
        )
        instance.status = "running"
        instance.isRunning = true
        processes[instanceID] = instance
        notifyStateChanged(projectID: projectID)
        Self.processWaitQueue.async { [weak self, instance] in
            var exitCode: Int32 = 1
            let reapResult = chatos_reap_process(instance.processID, &exitCode)
            // The command may exit while descendants still hold stdout or continue running.
            // Close the complete owned group before tail-draining so one orphan cannot block the
            // project-run actor or another project's lifecycle.
            _ = chatos_signal_process_group(instance.processID, SIGKILL)
            instance.outputPipe.fileHandleForReading.readabilityHandler = nil
            let remainingOutput = instance.outputPipe.fileHandleForReading.readDataToEndOfFile()
            if !remainingOutput.isEmpty { instance.logBuffer.append(remainingOutput) }
            try? instance.outputPipe.fileHandleForReading.close()
            Task {
                await self?.processTerminated(
                    id: instance.id,
                    exitCode: reapResult == 0 ? exitCode : 1
                )
            }
        }
    }

    public func stop(instanceID: String) async throws {
        guard let instance = processes[instanceID] else { throw NativeProjectRunError.instanceNotFound }
        if instance.isRunning {
            Self.signalProcessGroup(instance, signal: SIGTERM)
            instance.status = "stopping"
            Self.scheduleForcedTermination(instance)
        } else {
            instance.isRunning = false
            instance.status = "exited"
        }
        notifyStateChanged(projectID: instance.projectID)
    }

    public func delete(instanceID: String) async throws {
        guard let instance = processes.removeValue(forKey: instanceID) else {
            throw NativeProjectRunError.instanceNotFound
        }
        if instance.isRunning {
            Self.signalProcessGroup(instance, signal: SIGTERM)
            Self.scheduleForcedTermination(instance)
        }
        notifyStateChanged(projectID: instance.projectID)
    }

    private func catalog(projectID: String, force: Bool) async throws -> ProjectRunCatalog {
        if !force, let analysis = analyses[projectID] {
            return catalog(projectID: projectID, analysis: analysis)
        }
        guard let rootPath = rootsByProjectID[projectID] else {
            throw NativeProjectRunError.projectNotRegistered
        }
        let resolved = try await connector.resolveProjectPath(rootPath)
        let searchPath = toolchainSearchPath(projectID: projectID)
        let analysis = try await NativeProjectRunAnalyzer(codeReadWorker: codeReadWorker)
            .analyze(root: resolved.absoluteURL, searchPath: searchPath)
        guard rootsByProjectID[projectID] == rootPath, toolchainSearchPath(projectID: projectID) == searchPath else {
            return try await catalog(projectID: projectID, force: false)
        }
        analyses[projectID] = analysis
        return catalog(projectID: projectID, analysis: analysis)
    }

    private func toolchainSearchPath(projectID: String) -> String? {
        preferences.projects[projectID]?.environmentVariables["PATH"] ?? ProcessInfo.processInfo.environment["PATH"]
    }

    private func catalog(projectID: String, analysis: NativeProjectRunAnalysis) -> ProjectRunCatalog {
        let selected = preferences.projects[projectID]?.defaultTargetID
        let defaultID = selected.flatMap { id in analysis.targets.contains(where: { $0.id == id }) ? id : nil }
            ?? analysis.targets.first?.id
        let targets = analysis.targets.map { target in
            var target = target
            target.isDefault = target.id == defaultID
            return target
        }
        return .init(
            projectID: projectID,
            status: targets.isEmpty ? "empty" : "ready",
            defaultTargetID: defaultID,
            targets: targets,
            errorMessage: nil
        )
    }

    private func launchArguments(
        shell: String,
        target: ProjectRunTarget,
        selection: NativeProjectRunSelection,
        toolchains: [String: [ProjectRunToolchainOption]],
        javaHome: String?
    ) -> [String] {
        var tools: [String: String] = [:]
        var directories: [String] = []
        for kind in target.requiredToolchains {
            let selected = selection.selectedToolchains[kind]
            if kind == "java", javaHome != nil { continue }
            guard let path = selected ?? toolchains[kind]?.first?.path,
                  FileManager.default.isExecutableFile(atPath: path) else { continue }
            if path == "/usr/bin/java" { continue }
            tools[kind] = path
            let directory = URL(fileURLWithPath: path).deletingLastPathComponent().path
            if !directories.contains(directory) { directories.append(directory) }
        }
        if let javaHome {
            let bin = URL(fileURLWithPath: javaHome).appendingPathComponent("bin").path
            directories.removeAll { $0 == bin }
            directories.insert(bin, at: 0)
        }
        let name = target.command.prefix { !$0.isWhitespace }
        let kind = name == "python3" ? "python" : String(name)
        let primary = tools[kind]
        let invocation = primary == nil ? target.command : "\"$3\"\(target.command.dropFirst(name.count))"
        // Bind the executables after login profiles have run, including tools launched by wrappers.
        let command = """
        if [[ -n "$1" ]]; then export PATH="$1:$PATH"; fi
        if [[ -n "$2" ]]; then export JAVA_HOME="$2"; fi
        \(invocation)
        """
        return [shell, "-lc", command, shell, directories.joined(separator: ":"), javaHome ?? "", primary ?? ""]
    }

    private func launchJavaHome(selected: String?, automatic: String?, configuredHome: String?) -> String? {
        if selected == nil || selected == "/usr/bin/java", let configuredHome, configuredHome.hasPrefix("/") {
            return configuredHome
        }
        guard let java = selected ?? automatic, java != "/usr/bin/java" else { return nil }
        guard FileManager.default.isExecutableFile(atPath: java) else { return nil }
        let bin = URL(fileURLWithPath: java).resolvingSymlinksInPath().deletingLastPathComponent()
        guard bin.lastPathComponent == "bin", bin.path != "/usr/bin",
              FileManager.default.isExecutableFile(atPath: bin.appendingPathComponent("javac").path) else { return nil }
        return bin.deletingLastPathComponent().path
    }

    private func processTerminated(id: String, exitCode: Int32) {
        guard let instance = processes[id] else { return }
        instance.logBuffer.append("\n[进程已退出，代码 \(exitCode)]\n")
        instance.exitCode = exitCode
        if exitCode != 0, instance.isJava {
            instance.failureSummary = NativeProjectJavaDiagnostics.failureSummary(log: instance.logBuffer.snapshot())
        }
        instance.isRunning = false
        instance.status = exitCode == 0 ? "exited" : "failed"
        notifyStateChanged(projectID: instance.projectID)
        pruneExitedInstances(projectID: instance.projectID)
    }

    private func removeStateChangeSubscriber(_ subscriberID: UUID, projectID: String) {
        stateChangeContinuations[projectID]?.removeValue(forKey: subscriberID)
        if stateChangeContinuations[projectID]?.isEmpty == true {
            stateChangeContinuations.removeValue(forKey: projectID)
        }
    }

    private func notifyStateChanged(projectID: String) {
        guard let continuations = stateChangeContinuations[projectID] else { return }
        for continuation in continuations.values {
            continuation.yield(())
        }
    }

    private func pruneExitedInstances(projectID: String) {
        let exited = processes.values
            .filter { $0.projectID == projectID && !$0.isRunning }
            .sorted { $0.startedAt > $1.startedAt }
        for instance in exited.dropFirst(maximumRetainedExitedInstances) {
            processes.removeValue(forKey: instance.id)
        }
    }

    private func persistPreferences(_ preferences: NativeProjectRunPreferences) throws {
        let data = try JSONEncoder().encode(preferences)
        guard data.count <= Self.maximumPreferencesBytes else {
            throw NativeBoundedFileReadError.fileTooLarge(
                maximumBytes: Self.maximumPreferencesBytes
            )
        }
        try FileManager.default.createDirectory(
            at: preferencesURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: preferencesURL, options: [.atomic])
    }

    private static func loadPreferences(from url: URL) throws -> NativeProjectRunPreferences {
        try JSONDecoder().decode(
            NativeProjectRunPreferences.self,
            from: NativeBoundedFileReader.read(
                url,
                maximumBytes: maximumPreferencesBytes
            )
        )
    }

    private static func signalProcessGroup(_ instance: NativeProjectProcess, signal: Int32) {
        guard instance.hasProcessIdentity,
              chatos_process_matches_start_time(
            instance.processID,
            instance.processStartSeconds,
            instance.processStartMicroseconds
        ) == 1 else { return }
        _ = chatos_signal_process_group(instance.processID, signal)
    }

    private static func scheduleForcedTermination(_ instance: NativeProjectProcess) {
        processWaitQueue.asyncAfter(deadline: .now() + 1) {
            signalProcessGroup(instance, signal: SIGKILL)
        }
    }

    private static func withCStringArray<Result>(
        _ values: [String],
        _ body: ([UnsafeMutablePointer<CChar>?]) throws -> Result
    ) rethrows -> Result {
        let pointers = values.map { strdup($0) }
        defer { pointers.forEach { free($0) } }
        return try body(pointers + [nil])
    }
}

private struct NativeProjectRunPreferences: Codable, Sendable {
    var projects: [String: NativeProjectRunSelection] = [:]
}

private struct NativeProjectRunSelection: Codable, Sendable {
    var defaultTargetID: String?
    var selectedToolchains: [String: String] = [:]
    var customToolchains: [String: ProjectRunCustomToolchain] = [:]
    var environmentVariables: [String: String] = [:]
}

private final class NativeProjectProcess: @unchecked Sendable {
    let id: String
    let projectID: String
    let targetID: String
    let name: String
    let cwd: String
    let processID: pid_t
    let hasProcessIdentity: Bool
    let processStartSeconds: UInt64
    let processStartMicroseconds: UInt64
    let outputPipe: Pipe
    let logBuffer: NativeProjectLogBuffer
    let startedAt: Date
    let isJava: Bool
    let javaHome: String?
    var status = "starting"
    var isRunning = false
    var exitCode: Int32?
    var failureSummary: ProjectRunFailureSummary?

    init(
        id: String,
        projectID: String,
        targetID: String,
        name: String,
        cwd: String,
        processID: pid_t,
        hasProcessIdentity: Bool,
        processStartSeconds: UInt64,
        processStartMicroseconds: UInt64,
        outputPipe: Pipe,
        logBuffer: NativeProjectLogBuffer,
        isJava: Bool,
        javaHome: String?
    ) {
        self.id = id
        self.projectID = projectID
        self.targetID = targetID
        self.name = name
        self.cwd = cwd
        self.processID = processID
        self.hasProcessIdentity = hasProcessIdentity
        self.processStartSeconds = processStartSeconds
        self.processStartMicroseconds = processStartMicroseconds
        self.outputPipe = outputPipe
        self.logBuffer = logBuffer
        self.isJava = isJava
        self.javaHome = javaHome
        self.startedAt = Date()
    }

    var domainModel: ProjectRunInstance {
        .init(
            id: id,
            name: name,
            cwd: cwd,
            status: status,
            isBusy: false,
            isRunning: isRunning,
            log: logBuffer.snapshot(),
            startedAt: startedAt,
            exitCode: exitCode,
            failureSummary: failureSummary
        )
    }
}

private final class NativeProjectLogBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data
    private let maximumBytes = 512 * 1_024

    init(initialText: String) {
        self.data = Data(initialText.utf8)
    }

    func append(_ value: Data) {
        lock.lock()
        data.append(value)
        if data.count > maximumBytes {
            data = Data(data.suffix(maximumBytes))
        }
        lock.unlock()
    }

    func append(_ value: String) {
        append(Data(value.utf8))
    }

    func snapshot() -> String {
        lock.lock()
        let value = String(decoding: data, as: UTF8.self)
        lock.unlock()
        return value
    }
}
