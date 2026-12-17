import ChatOSCore
import Darwin
import Foundation

extension NativeSSHConnectionTester {
    static func validate(_ draft: RemoteConnectionDraft) throws {
        guard draft.host.nonEmptySSHField != nil else {
            throw NativeRemoteConnectionError("请输入远端主机地址。")
        }
        guard draft.username.nonEmptySSHField != nil else {
            throw NativeRemoteConnectionError("请输入登录用户名。")
        }
        guard (1...65_535).contains(draft.port) else {
            throw NativeRemoteConnectionError("SSH 端口必须在 1 到 65535 之间。")
        }
        switch draft.authenticationType {
        case .password where draft.password?.nonEmptySSHField == nil:
            throw NativeRemoteConnectionError("本机没有保存这条连接的登录密码，请重新编辑并保存。")
        case .privateKey where draft.privateKeyPath?.nonEmptySSHField == nil:
            throw NativeRemoteConnectionError("本机没有保存这条连接的私钥路径，请重新编辑并保存。")
        case .privateKeyCertificate where draft.privateKeyPath?.nonEmptySSHField == nil:
            throw NativeRemoteConnectionError("本机没有保存这条连接的私钥路径，请重新编辑并保存。")
        case .privateKeyCertificate where draft.certificatePath?.nonEmptySSHField == nil:
            throw NativeRemoteConnectionError("本机没有保存这条连接的 SSH 证书路径，请重新编辑并保存。")
        default:
            break
        }
        if let privateKeyPath = draft.privateKeyPath?.nonEmptySSHField,
           !FileManager.default.isReadableFile(atPath: privateKeyPath) {
            throw NativeRemoteConnectionError("无法读取私钥文件：\(privateKeyPath)")
        }
        if let certificatePath = draft.certificatePath?.nonEmptySSHField,
           !FileManager.default.isReadableFile(atPath: certificatePath) {
            throw NativeRemoteConnectionError("无法读取 SSH 证书文件：\(certificatePath)")
        }
    }

    static func readBoundedText(from url: URL, maxBytes: Int) -> String {
        guard maxBytes > 0,
              let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        do {
            let size = try handle.seekToEnd()
            let retainedBytes = UInt64(maxBytes)
            try handle.seek(toOffset: size > retainedBytes ? size - retainedBytes : 0)
            let data = try handle.read(upToCount: maxBytes) ?? Data()
            return String(decoding: data, as: UTF8.self)
        } catch {
            return ""
        }
    }

    static func diagnosticShowsAuthenticatedTarget(
        _ diagnosticLog: String,
        draft: RemoteConnectionDraft
    ) -> Bool {
        guard let host = draft.host.nonEmptySSHField?.lowercased() else { return false }
        let portSuffix = ":\(draft.port))"
        return diagnosticLog
            .split(whereSeparator: \Character.isNewline)
            .map { $0.lowercased() }
            .contains { line in
                line.contains("authenticated to \(host) ")
                    && line.contains(portSuffix)
            }
    }

    static func sshConfig(
        for draft: RemoteConnectionDraft,
        knownHostsPath: String,
        controlPath: String? = nil,
        targetConnectTimeoutSeconds: Int = 10
    ) throws -> String {
        var blocks: [String] = []
        var target = commonHostBlock(
            alias: "chatos-target",
            host: draft.host,
            port: draft.port,
            username: draft.username,
            policy: draft.hostKeyPolicy,
            knownHostsPath: knownHostsPath,
            connectTimeoutSeconds: targetConnectTimeoutSeconds
        )
        target.append(contentsOf: authenticationLines(
            type: draft.authenticationType,
            privateKeyPath: draft.privateKeyPath,
            certificatePath: draft.certificatePath
        ))
        if let controlPath = controlPath?.nonEmptySSHField {
            target.append("  ControlMaster auto")
            target.append("  ControlPersist 120")
            target.append("  ControlPath \(sshConfigValue(controlPath))")
        }
        if draft.jumpEnabled {
            guard let jumpHost = draft.jumpHost?.nonEmptySSHField,
                  let jumpUsername = draft.jumpUsername?.nonEmptySSHField else {
                throw NativeRemoteConnectionError("跳板机地址和用户名不能为空。")
            }
            target.append("  ProxyJump chatos-jump")
            var jump = commonHostBlock(
                alias: "chatos-jump",
                host: jumpHost,
                port: draft.jumpPort ?? 22,
                username: jumpUsername,
                policy: draft.hostKeyPolicy,
                knownHostsPath: knownHostsPath,
                connectTimeoutSeconds: 10
            )
            let jumpType: RemoteAuthenticationType = draft.jumpPrivateKeyPath?.nonEmptySSHField == nil
                ? .password
                : (draft.jumpCertificatePath?.nonEmptySSHField == nil
                    ? .privateKey
                    : .privateKeyCertificate)
            jump.append(contentsOf: authenticationLines(
                type: jumpType,
                privateKeyPath: draft.jumpPrivateKeyPath,
                certificatePath: draft.jumpCertificatePath
            ))
            blocks.append(jump.joined(separator: "\n"))
        }
        blocks.append(target.joined(separator: "\n"))
        return blocks.joined(separator: "\n\n") + "\n"
    }

    private static func commonHostBlock(
        alias: String,
        host: String,
        port: Int,
        username: String,
        policy: RemoteHostKeyPolicy,
        knownHostsPath: String,
        connectTimeoutSeconds: Int
    ) -> [String] {
        [
            "Host \(alias)",
            "  HostName \(sshConfigValue(host))",
            "  Port \(port)",
            "  User \(sshConfigValue(username))",
            "  ConnectTimeout \(max(connectTimeoutSeconds, 1))",
            "  ConnectionAttempts 1",
            "  ServerAliveInterval 5",
            "  ServerAliveCountMax 1",
            "  StrictHostKeyChecking \(policy == .strict ? "yes" : "accept-new")",
            "  UserKnownHostsFile \(sshConfigValue(knownHostsPath))",
            "  GlobalKnownHostsFile /dev/null",
            "  BatchMode no",
            "  RequestTTY no",
            "  LogLevel ERROR",
        ]
    }

    /// Returns the persistent host-key store owned exclusively by ChatOS. OpenSSH must never
    /// fall back to ~/.ssh/known_hosts: doing so couples unrelated sessions to user SSH state
    /// and lets connection tests modify files outside ChatOS storage.
    static func privateKnownHostsFile(rootDirectory: URL? = nil) throws -> URL {
        let directory: URL
        if let rootDirectory {
            directory = rootDirectory
        } else {
            let support = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first ?? FileManager.default.homeDirectoryForCurrentUser
            directory = support
                .appendingPathComponent("ChatOSSwift", isDirectory: true)
                .appendingPathComponent("NativeConnector", isDirectory: true)
                .appendingPathComponent("SSH", isDirectory: true)
        }

        let fileManager = FileManager.default
        try fileManager.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        var directoryStatus = stat()
        guard lstat(directory.path, &directoryStatus) == 0,
              (directoryStatus.st_mode & S_IFMT) == S_IFDIR,
              directoryStatus.st_uid == getuid() else {
            throw NativeRemoteConnectionError("ChatOS SSH 主机密钥目录的类型或归属不安全。")
        }
        try fileManager.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: directory.path
        )

        let knownHostsURL = directory.appendingPathComponent("known_hosts", isDirectory: false)
        let descriptor = open(
            knownHostsURL.path,
            O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC | O_NOFOLLOW,
            S_IRUSR | S_IWUSR
        )
        guard descriptor >= 0 else {
            throw NativeRemoteConnectionError(
                "无法创建 ChatOS SSH 主机密钥文件：\(String(cString: strerror(errno)))"
            )
        }
        defer { _ = close(descriptor) }
        var fileStatus = stat()
        guard fstat(descriptor, &fileStatus) == 0,
              (fileStatus.st_mode & S_IFMT) == S_IFREG,
              fileStatus.st_uid == getuid(),
              fileStatus.st_nlink == 1 else {
            throw NativeRemoteConnectionError("ChatOS SSH 主机密钥文件的类型或归属不安全。")
        }
        guard fchmod(descriptor, S_IRUSR | S_IWUSR) == 0 else {
            throw NativeRemoteConnectionError(
                "无法保护 ChatOS SSH 主机密钥文件：\(String(cString: strerror(errno)))"
            )
        }
        return knownHostsURL
    }

    private static func authenticationLines(
        type: RemoteAuthenticationType,
        privateKeyPath: String?,
        certificatePath: String?
    ) -> [String] {
        switch type {
        case .password:
            return [
                "  PubkeyAuthentication no",
                "  PasswordAuthentication yes",
                "  KbdInteractiveAuthentication yes",
                "  PreferredAuthentications keyboard-interactive,password",
            ]
        case .privateKey, .privateKeyCertificate:
            var lines = [
                "  PubkeyAuthentication yes",
                "  PasswordAuthentication no",
                "  KbdInteractiveAuthentication yes",
                "  PreferredAuthentications publickey,keyboard-interactive",
                "  IdentitiesOnly yes",
            ]
            if let privateKeyPath = privateKeyPath?.nonEmptySSHField {
                lines.append("  IdentityFile \(sshConfigValue(privateKeyPath))")
            }
            if type == .privateKeyCertificate,
               let certificatePath = certificatePath?.nonEmptySSHField {
                lines.append("  CertificateFile \(sshConfigValue(certificatePath))")
            }
            return lines
        }
    }

    private static func sshConfigValue(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}
