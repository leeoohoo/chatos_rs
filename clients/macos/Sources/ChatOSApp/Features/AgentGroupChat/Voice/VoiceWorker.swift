import Darwin
import Foundation

/// A pipe belongs to exactly one call or voice preview. Deallocated clients cannot
/// receive events from another PID or deliver audio after the panel closes.
@MainActor
final class VoiceWorker {
    struct Event: Decodable, Sendable {
        let nonce: String
        let kind: String
        let id: UInt64
        let value: String
    }

    private struct Start: Encodable {
        let version = 1
        let nonce: String
        let directory: String
        let listen: Bool
        let codes: [Int]
        let reference: Data
    }

    private struct Command: Encodable {
        let kind: String
        let id: UInt64
        let value: String
    }

    private let executable: URL?
    private let models: URL

    init() {
        executable = Bundle.main.url(forAuxiliaryExecutable: "chatos_voice_worker")
        models = VoiceModels.directory
    }

    #if DEBUG
    init(testExecutable: URL, models: URL) {
        self.executable = testExecutable
        self.models = models
    }
    #endif

    private let nonce = UUID().uuidString
    private let process = Process()
    private let input = Pipe()
    private let writer = DispatchQueue(label: "ChatOS.Voice.Input", qos: .userInitiated)
    private var handler: ((Event) -> Void)?
    private var pending = 0

    func launch(listen: Bool, codes: [Int], reference: Data = Data(), handler: @escaping (Event) -> Void) throws {
        guard let binary = executable else {
            throw VoiceError.unavailable
        }
        let output = Pipe()
        process.executableURL = binary
        process.arguments = [String(ProcessInfo.processInfo.processIdentifier)]
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.environment = ["LANG": "en_US.UTF-8"]
        self.handler = handler
        try process.run()
        let readHandle = output.fileHandleForReading
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var buffer = Data()
            do {
                // FileHandle.read(upToCount:) can wait for the whole buffer on
                // macOS. The worker waits for a command after a short ready line.
                var bytes = [UInt8](repeating: 0, count: 64 * 1024)
                while true {
                    let count = bytes.withUnsafeMutableBytes {
                        Darwin.read(readHandle.fileDescriptor, $0.baseAddress, $0.count)
                    }
                    if count < 0 && errno == EINTR { continue }
                    guard count > 0 else { break }
                    buffer.append(contentsOf: bytes.prefix(count))
                    while let newline = buffer.firstIndex(of: 10) {
                        let event = try JSONDecoder().decode(Event.self, from: buffer[..<newline])
                        buffer.removeSubrange(...newline)
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.nonce == event.nonce else { return }
                            self.handler?(event)
                        }
                    }
                    if buffer.count > 262_144 { break }
                }
            } catch {}
            DispatchQueue.main.async { [weak self] in self?.failed() }
        }
        send(try JSONEncoder().encode(Start(
            nonce: nonce, directory: models.path, listen: listen, codes: codes, reference: reference
        )))
    }

    func command(_ kind: String, id: UInt64 = 0, value: String = "") {
        guard let bytes = try? JSONEncoder().encode(Command(kind: kind, id: id, value: value)) else { return }
        send(bytes)
    }

    private func send(_ bytes: Data) {
        guard handler != nil else { return }
        // If inference falls behind, a missing syllable can reverse an instruction.
        // End the call instead of silently dropping input frames.
        guard pending < 48 else { failed(); return }
        pending += 1
        let handle = input.fileHandleForWriting
        writer.async { [weak self] in
            do {
                try handle.write(contentsOf: bytes + Data([10]))
                DispatchQueue.main.async { [weak self] in self?.pending -= 1 }
            } catch {
                DispatchQueue.main.async { [weak self] in self?.failed() }
            }
        }
    }

    private func failed() {
        handler?(Event(nonce: nonce, kind: "disconnected", id: 0, value: ""))
    }

    func close() {
        handler = nil
        if process.isRunning { process.terminate() }
        let handle = input.fileHandleForWriting
        writer.async { try? handle.close() }
    }

    deinit {
        if process.isRunning { process.terminate() }
    }
}
