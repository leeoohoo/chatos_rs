import ChatOSAPI
import ChatOSConnector
import ChatOSCore
import CryptoKit
import SwiftUI

@MainActor
final class DeviceSyncController: ObservableObject {
    enum Action { case inspect, generate, enroll(String), automatic, exchange, revoke(String), disconnect }
    struct Status: Decodable {
        let device: String
        let devices: [String]
        let uploaded, downloaded: Int
        let more: Bool
    }
    private struct Reply: Decodable {
        struct Body: Decodable {
            let code, credential, packet: String?
            let status: Status?
        }
        let type: String
        let result: Body
    }
    @Published private(set) var busy = false
    @Published private(set) var enabled = false
    @Published private(set) var status: Status?
    @Published private(set) var error: String?
    @Published private(set) var owner: String?
    private let vault = KeychainSecretStore(
        service: "com.chatos.memory-sync.v1", vaultService: KeychainSecretStore.chatOSVaultService,
        legacyItemPolicy: .none
    )

    @discardableResult
    func run(_ app: AppModel, _ action: Action) async -> String? {
        guard DeviceMemoryMode.enabled, !busy, let user = app.authenticatedUserID else { return nil }
        if owner != user { owner = user; enabled = false; status = nil; error = nil }
        let namespace = RuntimeConfiguration.apiBaseURL.absoluteString + "\u{0}" + user
        let account = SHA256.hash(data: Data(namespace.utf8)).map { String(format: "%02x", $0) }.joined()
        busy = true
        defer { busy = false }
        do {
            if case .disconnect = action {
                try vault.delete(account: account)
                enabled = false; status = nil; error = nil
                return nil
            }
            var saved = try vault.load(account: account).flatMap { String(data: $0, encoding: .utf8) }
            enabled = saved != nil
            if case .inspect = action { return nil }
            if case .automatic = action, !enabled { return nil }
            guard let host = app.localAgentHost else { throw ChatOSAPIError.invalidResponse }
            func command(_ operation: [String: Any]) async throws -> Reply.Body {
                guard app.authenticatedUserID == user else { throw CancellationError() }
                let data = try JSONSerialization.data(withJSONObject: [
                    "type": "device_transfer", "tenant_id": user, "action": operation,
                ])
                let result = try await host.request(command: data)
                guard app.authenticatedUserID == user else { throw CancellationError() }
                let reply = try JSONDecoder().decode(Reply.self, from: result)
                guard reply.type == "device_transfer" else { throw ChatOSAPIError.invalidResponse }
                return reply.result
            }
            error = nil
            if case .generate = action {
                guard saved == nil else { return nil }
                return try await command(["kind": "generate"]).code
            }
            for page in 0..<8 {
                let operation: [String: Any]
                if case let .enroll(code) = action, page == 0, saved == nil {
                    operation = ["kind": "enroll", "code": code.trimmingCharacters(in: .whitespacesAndNewlines)]
                } else if case let .revoke(device) = action, let saved {
                    operation = ["kind": "revoke", "target": device, "credential": saved]
                } else if let saved {
                    operation = ["kind": "exchange", "credential": saved]
                } else { return nil }
                guard let packet = try await command(operation).packet else { throw ChatOSAPIError.invalidResponse }
                let data = try await app.apiClient.exchangeDeviceMemory(packet: packet)
                let done = try await command(["kind": "apply", "response": try JSONSerialization.jsonObject(with: data)])
                guard let progress = done.status else { throw ChatOSAPIError.invalidResponse }
                if let credential = done.credential {
                    try vault.save(Data(credential.utf8), account: account)
                    saved = credential
                    enabled = true
                }
                status = progress
                if case .revoke = action { break }
                if !progress.more && done.credential == nil { break }
            }
        } catch {
            if app.authenticatedUserID == user {
                self.error = app.localized(
                    "同步未完成。请检查恢复码、设备授权和服务连接。本机数据已保留。",
                    english: "Sync incomplete. Check the recovery code, device access and connection. Local data is safe."
                )
            }
        }
        return nil
    }
}

struct DeviceSyncView: View {
    @EnvironmentObject private var app: AppModel
    @ObservedObject var sync: DeviceSyncController
    @State private var code = ""
    @State private var generated = false
    @State private var confirm: String?

    var body: some View {
        LocalConnectorCard(
            app.localized("加密记忆同步", english: "Encrypted memory sync"),
            subtitle: app.localized("可选。同步对话正文、摘要和记忆修改，模型密钥留在本机。",
                                    english: "Optional. Sync text, summaries and memory edits. Model keys stay on this device."),
            systemImage: "lock.shield"
        ) {
            if sync.owner == app.authenticatedUserID {
                if sync.enabled {
                    HStack {
                        Button(app.localized("立即同步", english: "Sync now")) { Task { await sync.run(app, .exchange) } }
                        Button(app.localized("断开本机", english: "Disconnect")) { confirm = "" }
                        if let status = sync.status {
                            Text(status.more ? app.localized("同步中", english: "Syncing") :
                                app.localized("已同步", english: "Up to date")).foregroundStyle(.secondary)
                        }
                    }
                    if let status = sync.status {
                        ForEach(status.devices, id: \.self) { id in
                            HStack {
                                Text(String(id.prefix(12))).monospaced().textSelection(.enabled)
                                if id == status.device {
                                    Text(app.localized("本机", english: "This device"))
                                } else {
                                    Button(app.localized("撤销", english: "Revoke"), role: .destructive) { confirm = id }
                                }
                            }
                        }
                    }
                } else {
                    Text(app.localized("首次启用请生成并妥善保存恢复码。其他设备用它加入，服务端无法找回。",
                                       english: "Generate and save the recovery code before enabling. Use it to join another device. The server cannot recover it."))
                    if generated { Text(code).font(.body.monospaced()).textSelection(.enabled) }
                    SecureField(app.localized("已有恢复码", english: "Recovery code"), text: $code)
                        .disabled(generated)
                    HStack {
                        Button(generated ? app.localized("取消", english: "Cancel") : app.localized("生成恢复码", english: "Generate code")) {
                            if generated { code = ""; generated = false }
                            else { Task { if let value = await sync.run(app, .generate) { code = value; generated = true } } }
                        }
                        Button(generated ? app.localized("已保存，启用同步", english: "Saved, enable sync") :
                                app.localized("加入同步", english: "Join sync")) {
                            Task {
                                await sync.run(app, .enroll(code))
                                if sync.enabled { code = ""; generated = false }
                            }
                        }.disabled(code.isEmpty)
                    }
                }
                if let message = sync.error { Text(message).foregroundStyle(.orange) }
                if sync.busy { ProgressView().controlSize(.small) }
            }
        }
        .disabled(sync.busy)
        .task { await sync.run(app, .inspect) }
        .confirmationDialog(app.localized("确认断开设备？本机记录会保留，重新加入需要恢复码。", english: "Disconnect device? Local history stays. Rejoining requires your recovery code."),
                            isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }), presenting: confirm) { id in
            Button(app.localized("确认", english: "Confirm"), role: .destructive) {
                Task { await sync.run(app, id.isEmpty ? .disconnect : .revoke(id)) }
            }
        }
    }
}
