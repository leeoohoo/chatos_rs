import Foundation
@testable import ChatOSConnector

struct TerminalFixture {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("chatos-terminal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func dispose() {
        for readOnly in [true,false] {
            if let home = try? NativeTerminalSandbox.projectHome(workspace: root.resolvingSymlinksInPath().path, readOnly: readOnly) {
                try? FileManager.default.removeItem(at: home)
            }
        }
        try? FileManager.default.removeItem(at: root)
    }
}

extension NativeJSONValue {
    func string(_ key: String) throws -> String {
        guard case let .object(values) = self, case let .string(value)? = values[key] else {
            throw TerminalTestError.invalidShape
        }
        return value
    }

    func bool(_ key: String) throws -> Bool {
        guard case let .object(values) = self, case let .bool(value)? = values[key] else {
            throw TerminalTestError.invalidShape
        }
        return value
    }

    func number(_ key: String) throws -> Int {
        guard case let .object(values) = self, case let .number(value)? = values[key] else {
            throw TerminalTestError.invalidShape
        }
        return Int(value)
    }

    func array(_ key: String) throws -> [NativeJSONValue] {
        guard case let .object(values) = self, case let .array(value)? = values[key] else {
            throw TerminalTestError.invalidShape
        }
        return value
    }
}

private enum TerminalTestError: Error { case invalidShape }
