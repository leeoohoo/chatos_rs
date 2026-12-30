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
    @Published private(set) var initialMemoryCount = 0
    @Published private(set) var selection: VoiceChoice = .female
    @Published private(set) var hasVoice = false
    @Published private(set) var hasCandidate = false
    @Published private(set) var thinking = false
    @Published private(set) var summarizing = false
    @Published private(set) var canRetrySummary = false
    @Published var review = ""
    @Published private(set) var progress: Double?
    @Published var error: String?

    private let profile: AgentVoiceProfile
    private weak var chat: AgentDirectChatViewModel?
    private var conversation: VoiceConversation?
    private var pendingSummary: VoiceConversation?
    private var callProjects: Set<String> = []
    private var worker: VoiceWorker?
    private var audio: VoiceAudio?
    private var task: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var session = UUID()
    private var listeningID: UInt64 = 0
    private var playbackID: UInt64 = 0
    private var queue: [String] = []
    private var nextText: String?
    private var renderedID: UInt64?
    private var prefetchID: UInt64?
    private var prepared = Data()
    private var projects: Set<String>?
    private var pendingID: UUID?
    private var continuation: Task<Void, Never>?
    private var fragment = ""
    private var explicitFinish = false
    private var previousCaption = ""
    private var interruptedAssistant = false
    private var activeVoice: VoiceChoice = .female
    private var candidate: [Int] = []
    private var processingReference = false
    private var usingClone = false
    private var unplayedText: String?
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
        guard phase == .idle, pendingSummary == nil, let chat, chat.isHumanDirect, let agent = profile.agent else { return }
        callProjects = chat.selectedProjectIDs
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
                let voiceSession = try await chat.openVoiceSession(agent: agent, projects: self.callProjects)
                guard self.session == token, self.callProjects == chat.selectedProjectIDs else {
                    await voiceSession.close()
                    throw VoiceError.changedProject
                }
                self.initialMemoryCount = voiceSession.initialMemoryCount
                self.conversation = VoiceConversation(
                    session: voiceSession, owner: chat.ownerUserID, room: chat.conversationID, agent: agent,
                    mode: UserDefaults.standard.bool(forKey: "chatos.voice.legacy") ? .legacy : .live,
                    prepare: { [weak self] text in self?.prepareNext(text) },
                    schedule: { chat.scheduleVoiceTask() }
                ) { [weak self] event in
                    guard let self, self.session == token else { return }
                    self.receiveReply(event)
                }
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
        guard !muted, pendingID == nil,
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
            guard phase == .listening, !muted, pendingID == nil, listeningID == event.id else { return }
            if event.kind == "onset" {
                continuation?.cancel()
                continuation = nil
                if projects == nil {
                    previousCaption = caption
                    interruptedAssistant = speaking || thinking
                    projects = chat?.selectedProjectIDs
                    conversation?.beginInput()
                    if speaking { audio?.pauseForInput() }
                }
                caption = fragment
            } else {
                caption = VoiceTurnPolicy.join(fragment, event.value)
                if event.kind == "final" { accept(caption) }
            }
        case "pcm":
            if usingClone, let data = Data(base64Encoded: event.value) { rendered(data, id: event.id) }
        case "end":
            if usingClone { rendered(nil, id: event.id) }
        case "failed":
            if usingClone { recoverSynthesis(id: event.id) }
        case "disconnected": fail(processingReference && phase == .preparing ? VoiceError.invalidAudio : VoiceError.disconnected)
        default: break
        }
    }

    enum SynthesisRecovery: Equatable {
        case discardPrefetch, renderSystem(String), partialPlayback

        static func resolve(failed id: UInt64, playing: UInt64, prefetch: UInt64?, unplayed: String?) -> Self? {
            if id == prefetch { return .discardPrefetch }
            guard id == playing else { return nil }
            if let unplayed { return .renderSystem(unplayed) }
            return .partialPlayback
        }
    }

    /// A failed utterance leaves the worker's recognizer and pipe alive.
    /// Never replay a sentence once some of it may have reached the listener.
    private func recoverSynthesis(id: UInt64) {
        guard speaking, let action = SynthesisRecovery.resolve(failed: id, playing: playbackID,
            prefetch: prefetchID, unplayed: unplayedText) else { return }
        guard phase == .listening else { fail(VoiceError.invalidAudio); return }
        usingClone = false
        activeVoice = .female
        error = String(localized: "自定义音色合成失败，本次通话已切换到系统音色。")
        switch action {
        case .discardPrefetch:
            // The previous sentence is still playing. Leave its completion
            // callback intact, and synthesize the next one only if still needed.
            prefetchID = nil
            prepared = Data()
        case .renderSystem(let text):
            render(text, id: id)
        case .partialPlayback:
            audio?.stopPlaying()
            finished(id, completed: false)
        }
    }

    private func accept(_ input: String) {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let immediate = explicitFinish
        explicitFinish = false
        guard let projects, projects == callProjects, chat?.selectedProjectIDs == projects else {
            error = VoiceError.changedProject.localizedDescription
            discard()
            return
        }
        if text.isEmpty || (interruptedAssistant && VoiceTurnPolicy.isBackchannel(text)) {
            caption = previousCaption
            discard()
            return
        }
        if VoiceTurnPolicy.stopPlayback(text) { interrupt(); discard(); return }
        interrupt(invalidateActions: true)
        if !immediate, VoiceTurnPolicy.needsContinuation(text) {
            fragment = text
            continuation = Task { [weak self] in
                try? await Task.sleep(for: VoiceTurnPolicy.continuationDelay)
                guard !Task.isCancelled, let self else { return }
                self.commitFragment()
            }
            return
        }
        fragment = ""
        pendingID = UUID()
        review = text
        level = 0
        resetInput()
        if !VoicePolicy.needsReview(text) { submit() }
    }

    func submit() {
        let text = review.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let id = pendingID, let conversation else { return }
        guard projects == callProjects, chat?.selectedProjectIDs == callProjects else {
            error = VoiceError.changedProject.localizedDescription
            return
        }
        error = nil
        caption = text
        clearInput()
        conversation.submit(text, id: id)
    }

    var awaitingConfirmation: Bool { pendingID != nil }

    private func clearInput() {
        continuation?.cancel()
        continuation = nil
        fragment = ""
        explicitFinish = false
        interruptedAssistant = false
        pendingID = nil
        review = ""
        projects = nil
        resetInput()
    }

    func discard() {
        clearInput()
        audio?.resumeAfterInput()
        conversation?.endInput()
        playNext()
    }

    private func receiveReply(_ event: VoiceConversation.Event) {
        switch event {
        case let .speech(text):
            queue.append(text)
            playNext()
        case let .caption(text):
            if projects == nil { caption = text }
        case let .thinking(value): thinking = value
        case let .error(message): error = message
        }
    }

    private func playNext() {
        guard !speaking, projects == nil, !queue.isEmpty, audio != nil else { return }
        let text = queue.removeFirst()
        unplayedText = text
        if prefetchID != nil, nextText != text { discardLookahead() }
        playbackID &+= 1
        let id = playbackID
        speaking = true
        if alternatesTurns {
            resetInput()
            level = 0
        }
        nextText = nil
        if id == prefetchID {
            prefetchID = nil
            if !prepared.isEmpty {
                unplayedText = nil
                audio?.play(prepared)
            }
            prepared = Data()
            if renderedID == id { rendered(nil, id: id) }
        } else {
            render(text, id: id)
        }
    }

    // The clone worker supersedes its previous id on speak. Start exactly
    // one lookahead only after end, while the device still plays that id.
    private func prepareNext(_ text: String) {
        nextText = text
        guard speaking, projects == nil, renderedID == playbackID, prefetchID == nil else { return }
        let id = playbackID &+ 1
        prefetchID = id
        render(text, id: id)
    }

    private func render(_ text: String, id: UInt64) {
        if usingClone {
            worker?.command("speak", id: id, value: text)
        } else {
            audio?.renderSystem(text, choice: activeVoice) { [weak self] data in self?.rendered(data, id: id) }
        }
    }

    private func rendered(_ bytes: Data?, id: UInt64) {
        guard speaking else { return }
        if id == prefetchID {
            if let bytes { prepared.append(bytes) } else { renderedID = id }
            return
        }
        guard id == playbackID else { return }
        if let bytes {
            unplayedText = nil
            audio?.play(bytes)
        } else {
            renderedID = id
            audio?.play(Data(count: 128)) { [weak self] in self?.finished(id) }
            if let nextText { prepareNext(nextText) }
        }
    }

    private func finished(_ id: UInt64, completed: Bool = true) {
        guard speaking, playbackID == id else { return }
        unplayedText = nil
        if alternatesTurns { resumeAfter = .now.advanced(by: .milliseconds(260)) }
        speaking = false
        if phase == .preview {
            let keep = processingReference
            end(keepCandidate: keep)
        } else {
            conversation?.didPlay(completed: completed)
            playNext()
            // The dialogue may have kept the next sentence as an unheard
            // draft. Retire the prefetch ID before another sentence can use it.
            if !speaking { discardLookahead() }
        }
    }

    private func discardLookahead() {
        nextText = nil
        guard let id = prefetchID else { return }
        playbackID = id &+ 1
        prefetchID = nil
        prepared = Data()
        if renderedID != id {
            if usingClone { worker?.command("stop") }
            else { audio?.stopPlaying() }
        }
        renderedID = nil
    }

    func interrupt() { interrupt(invalidateActions: false) }

    private func interrupt(invalidateActions: Bool) {
        conversation?.interrupt(invalidateActions: invalidateActions)
        playbackID &+= 2
        unplayedText = nil
        nextText = nil
        prefetchID = nil
        renderedID = nil
        prepared = Data()
        queue.removeAll()
        if speaking || interruptedAssistant {
            if speaking { worker?.command("stop") }
            audio?.stopPlaying()
            interruptedAssistant = false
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
        if pendingID == nil {
            caption = ""
            discard()
        } else { resetInput() }
    }

    private func commitFragment() {
        continuation?.cancel()
        continuation = nil
        explicitFinish = true
        accept(fragment)
    }

    func finishUtterance() {
        if continuation != nil { commitFragment(); return }
        explicitFinish = projects != nil
        worker?.command("finish", id: listeningID)
    }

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
        let ending = conversation
        conversation = nil
        ending?.interrupt()
        interrupt()
        worker?.close()
        worker = nil
        audio?.close()
        audio = nil
        clearInput()
        previousCaption = ""
        thinking = false
        progress = nil
        if !keepCandidate { cancelCandidate() } else { hasCandidate = !candidate.isEmpty }
        caption = ""
        initialMemoryCount = 0
        review = ""
        muted = false
        alternatesTurns = false
        level = 0
        phase = .idle
        if let ending {
            if ending.hasTurns {
                pendingSummary = ending
                saveSummary()
            } else {
                Task { try? await ending.finish() }
            }
        }
    }

    func discardSummary() {
        guard canRetrySummary else { return }
        pendingSummary = nil
        canRetrySummary = false
        error = nil
    }

    func saveSummary() {
        guard !summarizing, let pendingSummary else { return }
        summarizing = true
        if canRetrySummary { error = nil }
        canRetrySummary = false
        // Keep the save alive if the panel goes away during hang-up.
        Task { [weak self, chat] in
            do {
                try await pendingSummary.finish()
                self?.pendingSummary = nil
                await chat?.load()
            } catch {
                self?.canRetrySummary = true
                if await pendingSummary.hasSavedSummary {
                    self?.error = String(localized: "通话摘要已保存，记忆同步失败。可重试或在下次对话时自动同步。")
                    await chat?.load()
                } else {
                    self?.error = String(localized: "未能保存通话摘要，请重试。")
                }
            }
            self?.summarizing = false
        }
    }
}
