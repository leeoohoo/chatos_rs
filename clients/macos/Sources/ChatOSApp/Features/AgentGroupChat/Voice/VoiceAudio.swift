import AVFoundation
import Foundation

/// Conversion state is private to one input tap. No file I/O, authorization,
/// resampling work on the main actor, or synchronous IPC from the tap.
private final class MicrophoneTap: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let deliver: @MainActor @Sendable (Data, Float) -> Void
    private let failed: @MainActor @Sendable () -> Void
    private let slots = DispatchSemaphore(value: 12)
    private let queue = DispatchQueue(label: "ChatOS.Voice.Capture", qos: .userInitiated)

    init(format: AVAudioFormat, rate: Double,
         deliver: @escaping @MainActor @Sendable (Data, Float) -> Void,
         failed: @escaping @MainActor @Sendable () -> Void) throws {
        guard format.sampleRate > 0, format.channelCount > 0,
              let target = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let converter = AVAudioConverter(from: format, to: target) else { throw VoiceError.noInput }
        self.converter = converter
        self.deliver = deliver
        self.failed = failed
    }

    private struct Owned: @unchecked Sendable { let buffer: AVAudioPCMBuffer }

    func receive(_ input: AVAudioPCMBuffer) {
        guard input.frameLength > 0 else { return }
        guard let channels = input.floatChannelData,
              let copy = AVAudioPCMBuffer(pcmFormat: input.format, frameCapacity: input.frameLength),
              let dest = copy.floatChannelData,
              slots.wait(timeout: .now()) == .success else {
            DispatchQueue.main.async { self.failed() }
            return
        }
        copy.frameLength = input.frameLength
        for channel in 0..<Int(input.format.channelCount) {
            dest[channel].update(from: channels[channel], count: Int(input.frameLength))
        }
        let owned = Owned(buffer: copy)
        queue.async {
            do {
                let samples = try Self.convert(owned.buffer, with: self.converter)
                let peak = samples.reduce(Float.zero) { max($0, abs($1)) }
                let bytes = samples.withUnsafeBytes { Data($0) }
                DispatchQueue.main.async {
                    self.slots.signal()
                    self.deliver(bytes, peak)
                }
            } catch {
                self.slots.signal()
                DispatchQueue.main.async { self.failed() }
            }
        }
    }

    private final class Input: @unchecked Sendable {
        var buffer: AVAudioPCMBuffer?
        init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
    }

    static func convert(_ buffer: AVAudioPCMBuffer, with converter: AVAudioConverter) throws -> [Float] {
        let format = converter.outputFormat
        let size = Double(buffer.frameLength) * format.sampleRate / buffer.format.sampleRate
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(ceil(size)) + 128) else {
            throw VoiceError.invalidAudio
        }
        let input = Input(buffer)
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, status in
            guard let next = input.buffer else { status.pointee = .noDataNow; return nil }
            input.buffer = nil
            status.pointee = .haveData
            return next
        }
        guard error == nil, status != .error, let samples = out.floatChannelData else { throw VoiceError.invalidAudio }
        return Array(UnsafeBufferPointer(start: samples[0], count: Int(out.frameLength)))
    }
}

/// Render system speech through the same player as cloned speech so the
/// voice-processing unit has a playback reference for echo cancellation.
final class SystemSpeechRenderer: @unchecked Sendable {
    private var converter: AVAudioConverter?
    private let lock = NSLock()
    private let deliver: @MainActor @Sendable (Data?) -> Void

    init(deliver: @escaping @MainActor @Sendable (Data?) -> Void) {
        self.deliver = deliver
    }

    func receive(_ buffer: AVAudioBuffer) {
        lock.lock()
        defer { lock.unlock() }
        // macOS voices use either an empty buffer or a one-frame
        // sentinel to end write(_:toBufferCallback:).
        guard let pcm = buffer as? AVAudioPCMBuffer, pcm.frameLength > 1 else {
            DispatchQueue.main.async { self.deliver(nil) }
            return
        }
        if converter == nil, let dst = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1) {
            converter = AVAudioConverter(from: pcm.format, to: dst)
        }
        guard let converter, let samples = try? MicrophoneTap.convert(pcm, with: converter) else {
            DispatchQueue.main.async { self.deliver(nil) }
            return
        }
        let bytes = samples.withUnsafeBytes { Data($0) }
        DispatchQueue.main.async { self.deliver(bytes) }
    }
}

@MainActor
final class VoiceAudio {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let speech = AVSpeechSynthesizer()
    private var generation = UUID()
    private(set) var echoCancellation = false
    private var tapped = false
    private var changeObserver: NSObjectProtocol?
    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!

    nonisolated static func reference(at url: URL) throws -> Data {
        let attributes = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard attributes.isRegularFile == true, (attributes.fileSize ?? Int.max) <= 24 * 1024 * 1024 else {
            throw VoiceError.invalidAudio
        }
        let file = try AVAudioFile(forReading: url)
        let src = file.processingFormat
        guard (8_000...192_000).contains(src.sampleRate), (1...2).contains(src.channelCount),
              (3...15).contains(Double(file.length) / src.sampleRate),
              let pcm = AVAudioPCMBuffer(pcmFormat: src, frameCapacity: AVAudioFrameCount(file.length)),
              let dst = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1),
              let converter = AVAudioConverter(from: src, to: dst) else { throw VoiceError.invalidAudio }
        try file.read(into: pcm)
        let samples = try MicrophoneTap.convert(pcm, with: converter)
        return samples.withUnsafeBytes { Data($0) }
    }

    static func open(
        captureRate: Double?, pauseDuringPlayback: Bool,
        samples: @escaping @MainActor @Sendable (Data, Float) -> Void,
        failed: @escaping @MainActor @Sendable () -> Void,
        startEngine: (AVAudioEngine) throws -> Void = { try $0.start() }
    ) throws -> VoiceAudio {
        func attempt(voiceProcessing: Bool) throws -> VoiceAudio {
            let device = VoiceAudio()
            do {
                try device.prepare(captureRate: captureRate, voiceProcessing: voiceProcessing,
                                   samples: samples, failed: failed)
                try startEngine(device.engine)
                device.changeObserver = NotificationCenter.default.addObserver(
                    forName: .AVAudioEngineConfigurationChange, object: device.engine, queue: .main
                ) { _ in Task { @MainActor in failed() } }
                return device
            } catch {
                device.close()
                throw error
            }
        }

        // A failed VoiceProcessingIO unit can leave the graph unusable. Retry on a fresh
        // engine with turn-taking, including failures that surface only at engine.start().
        if captureRate == 16_000, !pauseDuringPlayback, let device = try? attempt(voiceProcessing: true) {
            return device
        }
        return try attempt(voiceProcessing: false)
    }

    static func duplexFormat(for input: AVAudioFormat) throws -> AVAudioFormat {
        guard input.sampleRate.isFinite, input.sampleRate > 0, input.channelCount > 0,
              let mono = AVAudioFormat(standardFormatWithSampleRate: input.sampleRate, channels: 1)
        else { throw VoiceError.noInput }
        return mono
    }

    private func prepare(captureRate: Double?, voiceProcessing: Bool,
                         samples: @escaping @MainActor @Sendable (Data, Float) -> Void,
                         failed: @escaping @MainActor @Sendable () -> Void) throws {
        engine.attach(player)
        if let captureRate {
            let node = engine.inputNode
            let src: AVAudioFormat
            if voiceProcessing {
                try node.setVoiceProcessingEnabled(true)
                guard node.isVoiceProcessingEnabled else { throw VoiceError.noInput }
                // VoiceProcessingIO requires identical client formats. The mic can expose
                // aggregate channels at 48 kHz while the speakers default to 44.1 kHz.
                src = try Self.duplexFormat(for: node.outputFormat(forBus: 0))
                engine.connect(engine.mainMixerNode, to: engine.outputNode, format: src)
            } else {
                src = node.outputFormat(forBus: 0)
            }
            guard !src.isInterleaved, src.commonFormat == .pcmFormatFloat32 else { throw VoiceError.noInput }
            let tap = try MicrophoneTap(format: src, rate: captureRate, deliver: samples, failed: failed)
            node.installTap(onBus: 0, bufferSize: 1024, format: src, block: Self.callback(tap))
            tapped = true
        }
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.prepare()
        if voiceProcessing {
            guard engine.inputNode.outputFormat(forBus: 0) == engine.outputNode.inputFormat(forBus: 0)
            else { throw VoiceError.noInput }
            echoCancellation = true
        }
    }

    nonisolated private static func callback(_ tap: MicrophoneTap) -> AVAudioNodeTapBlock {
        { input, _ in tap.receive(input) }
    }

    private var pausedForInput = false

    func pauseForInput() {
        pausedForInput = true
        if player.isPlaying { player.pause() }
    }

    func resumeAfterInput() {
        guard pausedForInput else { return }
        pausedForInput = false
        if engine.isRunning && !player.isPlaying { player.play() }
    }

    func play(_ data: Data, finished: (@MainActor @Sendable () -> Void)? = nil) {
        guard engine.isRunning, data.count > 0, data.count.isMultiple(of: 4),
              let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(data.count / 4)),
              let samples = pcm.floatChannelData else { return }
        pcm.frameLength = pcm.frameCapacity
        data.copyBytes(to: UnsafeMutableRawBufferPointer(start: samples[0], count: data.count))
        player.scheduleBuffer(pcm, completionCallbackType: .dataPlayedBack,
                              completionHandler: finished.map(Self.completion))
        if !pausedForInput && !player.isPlaying { player.play() }
    }

    nonisolated private static func completion(
        _ finished: @escaping @MainActor @Sendable () -> Void
    ) -> @Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void {
        { _ in DispatchQueue.main.async { finished() } }
    }

    static func utterance(_ text: String, choice: VoiceChoice) -> AVSpeechUtterance {
        let line = AVSpeechUtterance(string: text)
        let voices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language == "zh-CN" }
        let male = choice == .male
        // The built-in Eloquence voices report an unspecified gender on macOS.
        let names = male ? ["Reed", "Eddy", "Rocko"] : ["Tingting", "Flo", "Shelley"]
        let preferred = voices.filter { $0.gender == (male ? .male : .female) }
            .max { $0.quality.rawValue < $1.quality.rawValue }
        let builtIn = names.lazy.compactMap { name in voices.first { $0.name == name } }.first
        line.voice = preferred ?? builtIn ?? AVSpeechSynthesisVoice(language: "zh-CN")
        if male && preferred == nil && builtIn == nil { line.pitchMultiplier = 0.78 }
        return line
    }

    func renderSystem(_ text: String, choice: VoiceChoice, output: @escaping @MainActor @Sendable (Data?) -> Void) {
        let token = UUID()
        generation = token
        let utterance = Self.utterance(text, choice: choice)
        let renderer = SystemSpeechRenderer { [weak self] bytes in
            guard let self, self.generation == token else { return }
            if bytes == nil { self.generation = UUID() }
            output(bytes)
        }
        speech.write(utterance, toBufferCallback: renderer.receive)
    }

    func stopPlaying() {
        pausedForInput = false
        generation = UUID()
        speech.stopSpeaking(at: .immediate)
        player.stop()
    }

    func close() {
        if let changeObserver { NotificationCenter.default.removeObserver(changeObserver) }
        changeObserver = nil
        if tapped {
            engine.inputNode.removeTap(onBus: 0)
            tapped = false
        }
        stopPlaying()
        engine.stop()
    }
}
