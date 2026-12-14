import ChatOSCore
import Foundation

enum NativeProjectJavaDiagnostics {
    // Project Lombok changelog: https://projectlombok.org/changelog
    private static let firstLombokPatch: [Int: Int] = [
        16: 20, 17: 22, 18: 24, 19: 26, 20: 28, 21: 30,
        22: 32, 23: 36, 24: 38, 25: 40, 26: 46,
    ]

    static func preflight(
        target: ProjectRunTarget,
        reactor: ProjectRunTarget?,
        javaHome: String?,
        installedJDKs: [ProjectRunToolchainOption],
        failure: ProjectRunFailureSummary?
    ) -> (issue: ProjectRunValidationIssue?, repair: ProjectRunJavaRepair?) {
        let currentVersion = javaHome.flatMap(javaVersion)
        let major = currentVersion.flatMap(javaMajor)
        let lombok = target.mavenLombokVersion
        let patch = lombok.flatMap(lombokPatch)
        let message: String
        var hint: String
        let rebuildOnly: Bool

        if let major, let minimum = target.minimumJavaMajor, major < minimum {
            message = "项目需要 JDK \(minimum) 或更高版本，当前使用 JDK \(major)"
            hint = "请选择满足项目编译要求的 JDK。"
            rebuildOnly = false
        } else if let major, let lombok, let patch, let minimum = firstLombokPatch[major], patch < minimum {
            message = "JDK \(major) 与项目声明的 Lombok \(lombok) 不兼容"
            hint = "使用 JDK \(major) 至少需要 Lombok 1.18.\(minimum)。"
            rebuildOnly = false
        } else if major == nil, let lombok, patch != nil {
            message = "无法确认当前 JDK 与 Lombok \(lombok) 的兼容性"
            hint = "在 JDK / Java 下拉框选择具体版本并保存，即可校验。"
            rebuildOnly = false
        } else if failure == .javaClassVersion, let reactor, reactor.id != target.id {
            message = "上次启动遇到了 Java 类文件版本不匹配"
            hint = "可用当前 JDK 重新构建项目内的 Maven 依赖。"
            rebuildOnly = true
        } else {
            return (nil, nil)
        }

        let destination = reactor ?? target
        var repair: ProjectRunJavaRepair?
        if rebuildOnly, let javaHome, let currentVersion {
            let executable = URL(fileURLWithPath: javaHome).appendingPathComponent("bin/java").path
            if FileManager.default.isExecutableFile(atPath: executable) {
                repair = .init(currentTargetID: target.id, target: destination, javaPath: executable, javaVersion: currentVersion)
            }
        } else if !rebuildOnly {
            let candidates = installedJDKs.compactMap { option -> (option: ProjectRunToolchainOption, major: Int)? in
                guard !option.isDefault, let major = option.version.flatMap(javaMajor),
                      major >= (destination.minimumJavaMajor ?? 8),
                      FileManager.default.isExecutableFile(atPath: option.path) else { return nil }
                if let patch {
                    // Offer only Java releases whose Lombok compatibility is known.
                    guard let required = firstLombokPatch[major] ?? (major == 8 || major == 11 ? 18 : nil),
                          patch >= required else { return nil }
                } else if lombok != nil {
                    return nil
                }
                return (option, major)
            }
            if let best = candidates.sorted(by: { $0.major > $1.major }).first, let version = best.option.version {
                repair = .init(currentTargetID: target.id, target: destination, javaPath: best.option.path, javaVersion: version)
            } else if major != nil {
                hint += " 本机未找到满足已知编译要求的 JDK。"
            }
        }
        return (.init(kind: "warning", message: message, targetID: target.id, targetLabel: target.label, path: target.manifestPath, hint: hint), repair)
    }

    static func failureSummary(log: String) -> ProjectRunFailureSummary? {
        if log.contains("NoSuchFieldError"), log.contains("JCTree$JCImport"), log.contains("qualid") {
            return .javaAnnotationProcessor
        }
        if log.contains("UnsupportedClassVersionError") || log.contains("class file has wrong version")
            || log.contains("类文件具有错误的版本") {
            return .javaClassVersion
        }
        return nil
    }

    private static func lombokPatch(_ version: String) -> Int? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "1", parts[1] == "18" else { return nil }
        return Int(parts[2])
    }

    private static func javaVersion(_ home: String) -> String? {
        let release = URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent("release")
        guard let data = try? NativeBoundedFileReader.read(release, maximumBytes: 32 * 1_024),
              let line = String(data: data, encoding: .utf8)?.split(whereSeparator: \.isNewline)
                .first(where: { $0.hasPrefix("JAVA_VERSION=") }) else { return nil }
        return line.dropFirst("JAVA_VERSION=".count).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
    }

    private static func javaMajor(_ version: String) -> Int? {
        let major = version.hasPrefix("1.") ? version.dropFirst(2) : version[...]
        return Int(major.prefix { $0.isASCII && $0.isNumber })
    }
}
