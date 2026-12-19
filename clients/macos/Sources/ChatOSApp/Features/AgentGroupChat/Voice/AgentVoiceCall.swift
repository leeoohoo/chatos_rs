import AVFoundation
import ChatOSCore
import Foundation

@MainActor
final class AgentVoiceCall: ObservableObject {
    enum Phase { case idle, preparing, listening, preview }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var muted = false
    @Published private(set) var speaking = false
    @Published private(set) var alternatesTurns = false
    @Published private(set) var level: Float = 0
    @Published private(set) var caption = ""
    @Published private(set) var selection: VoiceChoice = .female
    @Published private(set) var hasVoice = false
    @Published private(set) var hasCandidate = false
    @Published private(set) var submitting = false
    @Published var review = ""
    @Published private(set) var progress: Double?
    @Published var error: String?

    private let profile: AgentVoiceProfile
    private weak var chat: AgentDirectChatViewModel?
    private var gate: VoiceReplyGate?
    private var worker: VoiceWorker?
    private var audio: VoiceAudio?
    private var task: Task<Void, Never>?
    private var submission: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var session = UUID()
    private var listeningID: UInt64 = 0
    private var playbackID: UInt64 = 0
    private var queue: [String] = []
    private var projects: Set<String>?
    private var pendingID: UUID?
    private var activeVoice: VoiceChoice = .female
    private var candidate: [Int] = []
    private var processingReference = false
    private var usingClone = false
    private var resumeAfter = ContinuousClock.now

    init(profile: AgentVoiceProfile, chat: AgentDirectChatViewModel? = nil) {
        self.chat = chat
        self.profile = profile
        selection = profile.fallback
    }

    func refreshProfile() {
        do {
            hasVoice = try !profile.load().isEmpty
            selection = profile.selection(hasCustom: hasVoice)
        } catch { self.error = error.localizedDescription }
    }

    func select(_ choice: VoiceChoice) {
        guard phase == .idle, choice != .custom || hasVoice else { return }
        profile.select(choice)
        selection = choice
        error = nil
    }

    private func prepareModels(_ pack: String) async throws {
        let token = session
        progress = 0
        try await VoiceModels.prepare(pack) { [weak self] value in
            guard self?.session == token else { return }
            self?.progress = value
        }
        try Task.checkCancellation()
        guard session == token else { throw CancellationError() }
        progress = nil
    }

    func start() {
        guard phase == .idle, let chat, chat.isHumanDirect, let agent = profile.agent else { return }
        phase = .preparing
        error = nil
        caption = ""
        let token = session
        task = Task { [weak self] in
            let allowed = await AVCaptureDevice.requestAccess(for: .audio)
            guard let self, self.session == token else { return }
            guard allowed else { self.fail(VoiceError.permission); return }
            do {
                let voice = try self.profile.resolved()
                self.activeVoice = voice.choice
                try await self.prepareModels("asr")
                if !voice.codes.isEmpty { try await self.prepareModels("tts") }
                self.gate = VoiceReplyGate(owner: chat.ownerUserID, room: chat.conversationID, agent: agent)
                try self.launch(listen: true, codes: voice.codes)
            } catch {
                if self.session == token { self.fail(error) }
            }
        }
    }

    private func launch(listen: Bool, codes: [Int], reference: Data = Data()) throws {
        let token = session
        usingClone = !codes.isEmpty || !reference.isEmpty
        processingReference = !reference.isEmpty
        let client = VoiceWorker()
        worker = client
        try client.launch(listen: listen, codes: codes, reference: reference) { [weak self] event in
            guard let self, self.session == token else { return }
            self.receive(event, listen: listen)
        }
        deadline = Task { [weak self] in
            try? await Task.sleep(for: .seconds(45))
            guard !Task.isCancelled, self?.session == token else { return }
            self?.fail(VoiceError.disconnected)
        }
    }

    private func startAudio(rate: Double?) throws {
        let token = session
        let device = try VoiceAudio.open(
            captureRate: rate, pauseDuringPlayback: false,
            samples: { [weak self] bytes, level in
                guard let self, self.session == token else { return }
                self.capture(bytes, level)
            }, failed: { [weak self] in
                guard self?.session == token else { return }
                self?.fail(VoiceError.noInput)
            }
        )
        audio = device
        alternatesTurns = rate == 16_000 && !device.echoCancellation
    }

    private func capture(_ data: Data, _ peak: Float) {
        guard !muted, pendingID == nil, !submitting,
              !alternatesTurns || (!speaking && ContinuousClock.now >= resumeAfter) else { return }
        level = min(1, peak * 4)
        if phase == .listening {
            worker?.command("audio", id: listeningID, value: data.base64EncodedString())
        }
    }

    private func receive(_ event: VoiceWorker.Event, listen: Bool) {
        switch event.kind {
        case "codes":
            guard processingReference, let codes = try? JSONDecoder().decode([Int].self, from: Data(event.value.utf8)) else {
                fail(VoiceError.invalidAudio); return
            }
            candidate = codes
        case "ready":
            deadline?.cancel()
            do {
                try startAudio(rate: listen ? 16_000 : nil)
                phase = listen ? .listening : .preview
                if listen {
                    resetInput()
                } else {
                    queue = [Self.previewText]
                    playNext()
                }
            } catch { fail(error) }
        case "onset", "partial", "final":
            guard phase == .listening, !muted, pendingID == nil, !submitting, listeningID == event.id else { return }
            if event.kind == "onset" {
                interrupt()
                projects = chat?.selectedProjectIDs
                caption = ""
            } else {
                caption = event.value
                if event.kind == "final" { accept(event.value) }
            }
        case "pcm":
            guard speaking, event.id == playbackID, let data = Data(base64Encoded: event.value) else { return }
            audio?.play(data)
        case "end":
            guard speaking, event.id == playbackID else { return }
            audio?.play(Data(count: 128)) { [weak self] in self?.finished(event.id) }
        case "failed":
            if event.id == playbackID { fail(VoiceError.disconnected) }
        case "disconnected": fail(processingReference && phase == .preparing ? VoiceError.invalidAudio : VoiceError.disconnected)
        default: break
        }
    }

    private func accept(_ input: String) {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let projects else { self.projects = nil; playNext(); return }
        guard chat?.selectedProjectIDs == projects else {
            error = VoiceError.changedProject.localizedDescription
            self.projects = nil
            return
        }
        if ["别说了", "停止朗读", "不要念了"].contains(text) { self.projects = nil; return }
        pendingID = UUID()
        review = text
        level = 0
        resetInput()
        if !VoicePolicy.needsReview(text) { submit() }
    }

    func submit() {
        let text = review.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let id = pendingID, let projects, let chat, let agent = profile.agent, !submitting else { return }
        submitting = true
        error = nil
        let token = session
        submission = Task { [weak self] in
            do {
                let root = try await chat.sendVoice(text, utterance: id, projects: projects, agent: agent)
                guard let self, self.session == token else { return }
                self.gate?.admit(root)
                self.submitting = false
                self.discard()
                self.observe(chat.messages)
            } catch {
                guard self?.session == token else { return }
                self?.submitting = false
                self?.error = error.localizedDescription
            }
        }
    }

    var awaitingConfirmation: Bool { pendingID != nil && !submitting }

    func discard() {
        pendingID = nil
        review = ""
        projects = nil
        resetInput()
        playNext()
    }

    func observe(_ messages: [ProjectAgentMessage]) {
        guard phase == .listening, let replies = gate?.replies(messages) else { return }
        queue.append(contentsOf: replies)
        queue = Array(queue.suffix(4))
        playNext()
    }

    private func playNext() {
        guard !speaking, projects == nil, !queue.isEmpty, audio != nil else { return }
        let text = queue.removeFirst()
        playbackID &+= 1
        let id = playbackID
        speaking = true
        if alternatesTurns {
            resetInput()
            level = 0
        }
        if usingClone {
            worker?.command("speak", id: id, value: text)
        } else {
            audio?.speakSystem(text, choice: activeVoice) { [weak self] in self?.finished(id) }
        }
    }

    private func finished(_ id: UInt64) {
        guard playbackID == id else { return }
        if alternatesTurns { resumeAfter = .now.advanced(by: .milliseconds(260)) }
        speaking = false
        if phase == .preview {
            let keep = processingReference
            end(keepCandidate: keep)
        } else { playNext() }
    }

    func interrupt() {
        playbackID &+= 1
        queue.removeAll()
        if speaking {
            worker?.command("stop")
            audio?.stopPlaying()
            if alternatesTurns { resumeAfter = .now.advanced(by: .milliseconds(260)) }
        }
        speaking = false
    }

    private func resetInput() {
        listeningID &+= 1
        worker?.command("reset", id: listeningID)
    }

    func toggleMute() {
        muted.toggle()
        level = 0
        if pendingID == nil { projects = nil; caption = "" }
        resetInput()
        playNext()
    }

    func finishUtterance() { worker?.command("finish", id: listeningID) }

    static var previewText: String { String(localized: "你好，很高兴和你通话。今天想聊点什么？") }

    func preview(file: URL? = nil) {
        guard phase == .idle else { return }
        error = nil
        phase = .preparing
        let token = session
        task = Task { [weak self] in
            guard let self, self.session == token else { return }
            do {
                if let file {
                    let reference = try await Task.detached { try VoiceAudio.reference(at: file) }.value
                    guard self.session == token else { return }
                    try await self.prepareModels("tts")
                    try self.launch(listen: false, codes: [], reference: reference)
                } else {
                    let voice = try self.profile.resolved()
                    self.activeVoice = voice.choice
                    if voice.codes.isEmpty {
                        self.usingClone = false
                        self.processingReference = false
                        try self.startAudio(rate: nil)
                        self.phase = .preview
                        self.queue = [Self.previewText]
                        self.playNext()
                    } else {
                        try await self.prepareModels("tts")
                        try self.launch(listen: false, codes: voice.codes)
                    }
                }
            } catch {
                if self.session == token { self.fail(error) }
            }
        }
    }

    func saveVoice() {
        do {
            try profile.save(candidate)
            cancelCandidate()
            hasVoice = true
            select(.custom)
        } catch { self.error = error.localizedDescription }
    }

    func cancelCandidate() {
        candidate = []
        hasCandidate = false
    }

    func deleteVoice() {
        do {
            try profile.delete()
            cancelCandidate()
            hasVoice = false
            if selection == .custom { select(profile.fallback) }
        } catch { self.error = error.localizedDescription }
    }

    private func fail(_ error: Error) {
        end()
        self.error = error.localizedDescription
    }

    func end(keepCandidate: Bool = false) {
        session = UUID()
        task?.cancel()
        deadline?.cancel()
        submission?.cancel()
        interrupt()
        worker?.close()
        worker = nil
        audio?.close()
        audio = nil
        gate = nil
        projects = nil
        pendingID = nil
        submitting = false
        progress = nil
        if !keepCandidate { cancelCandidate() } else { hasCandidate = !candidate.isEmpty }
        caption = ""
        review = ""
        muted = false
        alternatesTurns = false
        level = 0
        phase = .idle
    }
}
