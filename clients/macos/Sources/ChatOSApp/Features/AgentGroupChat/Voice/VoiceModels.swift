import ChatOSCore
import CryptoKit
import Foundation

enum VoiceError: LocalizedError {
    case unavailable, permission, invalidAudio, assets, changedProject, disconnected, noInput

    var errorDescription: String? {
        switch self {
        case .unavailable: String(localized: "语音组件不可用，请使用完整的 ChatOS 应用包。")
        case .permission: String(localized: "请在系统设置的隐私与安全性中允许 ChatOS 使用麦克风。")
        case .invalidAudio: String(localized: "请选择 3 至 15 秒清晰、音量适中的单人录音。")
        case .assets: String(localized: "语音准备失败，请检查网络后重试。")
        case .changedProject: String(localized: "所选项目已更改，请确认后重新说一次。")
        case .disconnected: String(localized: "语音连接中断，请重试。")
        case .noInput: String(localized: "没有可用的音频设备，或设备不支持回声消除。")
        }
    }
}

enum VoiceModels {
    struct Asset: Decodable, Sendable {
        let name: String
        let pack: String
        let sha256: String
        let bytes: Int64
        let url: URL

        func complete(at file: URL) -> Bool {
            guard let info = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]) else { return false }
            return info.isRegularFile == true && info.isSymbolicLink != true && info.fileSize == Int(bytes)
        }

        func verified(at file: URL) throws -> Bool {
            guard complete(at: file) else { return false }
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            var digest = SHA256()
            while let block = try handle.read(upToCount: 1_048_576), !block.isEmpty {
                try Task.checkCancellation()
                digest.update(data: block)
            }
            return digest.finalize().map { String(format: "%02x", $0) }.joined() == sha256
        }
    }

    static let directory = URL.applicationSupportDirectory.appending(path: "ChatOSSwift/VoiceModels/v1", directoryHint: .isDirectory)
    static let files: [Asset] = {
        guard let url = Bundle.main.url(forResource: "VoiceModels", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([Asset].self, from: data)) ?? []
    }()

    static let offlinePack: URL? = {
        let folder = Bundle.main.bundleURL.deletingLastPathComponent().appending(path: "VoiceModels", directoryHint: .isDirectory)
        guard !files.isEmpty, files.allSatisfy({ $0.complete(at: folder.appending(path: $0.name)) }) else { return nil }
        return folder
    }()

    static func prepare(_ pack: String, progress: @MainActor @Sendable (Double) -> Void) async throws {
        let selected = files.filter { $0.pack == pack }
        try await install(selected, in: directory, from: offlinePack, progress: progress)
    }

    static func install(_ selected: [Asset], in directory: URL, from folder: URL?,
                        progress: @MainActor @Sendable (Double) -> Void) async throws {
        guard !selected.isEmpty else { throw VoiceError.unavailable }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 3600
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let total = selected.reduce(Int64(0)) { $0 + $1.bytes }
        var completed: Int64 = 0
        for asset in selected.sorted(by: { $0.bytes < $1.bytes }) {
            try Task.checkCancellation()
            let target = directory.appending(path: asset.name)
            if try !asset.verified(at: target) {
                let temp = directory.appending(path: UUID().uuidString)
                defer { try? fm.removeItem(at: temp) }
                if let folder {
                    let source = folder.appending(path: asset.name)
                    guard asset.complete(at: source) else { throw VoiceError.assets }
                    try fm.copyItem(at: source, to: temp)
                } else {
                    let (download, response) = try await session.download(from: asset.url)
                    defer { try? fm.removeItem(at: download) }
                    guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw VoiceError.assets }
                    try fm.moveItem(at: download, to: temp)
                }
                guard try asset.verified(at: temp) else { throw VoiceError.assets }
                try Task.checkCancellation()
                if fm.fileExists(atPath: target.path) {
                    _ = try fm.replaceItemAt(target, withItemAt: temp)
                } else {
                    try fm.moveItem(at: temp, to: target)
                }
            }
            completed += asset.bytes
            await progress(Double(completed) / Double(total))
        }
    }
}

enum VoiceChoice: String {
    case followDefault, female, male, custom
}

/// Only the codec prompt is persisted. It can encode recognizable speech,
/// so it is stored in the same local protected vault as other private data.
struct AgentVoiceProfile {
    let account: String
    let owner: String
    let agent: String?
    private let vault = KeychainSecretStore(service: "com.chatos.voice.v1", vaultService: KeychainSecretStore.chatOSVaultService)

    init(owner: String, agent: String? = nil) {
        self.owner = owner
        self.agent = agent
        let profile = RuntimeConfiguration.deployment.identifier
        // Keep existing per-agent keys. The account default has a separate two-field key.
        let input = ([profile, owner] + (agent.map { [$0] } ?? [])).map { "\($0.utf8.count):\($0)" }.joined()
        account = Data(SHA256.hash(data: Data(input.utf8))).base64EncodedString()
    }

    var fallback: VoiceChoice { agent == nil ? .female : .followDefault }
    private var choiceKey: String { "chatos.voice.choice." + account }

    func select(_ choice: VoiceChoice, defaults: UserDefaults = .standard) {
        defaults.set(choice.rawValue, forKey: choiceKey)
    }

    func selection(hasCustom: Bool, defaults: UserDefaults = .standard) -> VoiceChoice {
        guard let raw = defaults.string(forKey: choiceKey), let choice = VoiceChoice(rawValue: raw) else {
            return hasCustom ? .custom : fallback
        }
        if choice == .custom && !hasCustom { return fallback }
        if choice == .followDefault && agent == nil { return .female }
        return choice
    }

    func resolved(defaults: UserDefaults = .standard) throws -> (choice: VoiceChoice, codes: [Int]) {
        let stored = defaults.string(forKey: choiceKey)
        let codes = (stored == nil || stored == VoiceChoice.custom.rawValue) ? try load() : []
        let choice = selection(hasCustom: !codes.isEmpty, defaults: defaults)
        if choice == .followDefault { return try AgentVoiceProfile(owner: owner).resolved(defaults: defaults) }
        return (choice, choice == .custom ? codes : [])
    }

    func load() throws -> [Int] {
        guard let data = try vault.load(account: account, migrateLegacy: false) else { return [] }
        return try JSONDecoder().decode([Int].self, from: data)
    }

    func save(_ codes: [Int]) throws {
        guard (512...3200).contains(codes.count), codes.count.isMultiple(of: 16),
              codes.allSatisfy({ (0...1023).contains($0) }) else { throw VoiceError.invalidAudio }
        try vault.save(JSONEncoder().encode(codes), account: account)
    }

    func delete() throws { try vault.delete(account: account) }
}
