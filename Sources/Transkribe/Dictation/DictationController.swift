import AppKit
import Carbon.HIToolbox
import Observation
import TranskribeCore

/// Speak anywhere: a shortcut opens a small listening pill, Return types what you said into
/// the focused field (or copies it when there's no field), Escape throws it away.
@Observable @MainActor
final class DictationController {
    enum Phase: Equatable {
        case hidden
        case listening
        case transcribing
        case finished(Outcome)
    }

    enum Outcome: Equatable {
        case pasted
        case copied
        case nothingHeard
        case failed(String)
    }

    private(set) var phase: Phase = .hidden
    /// Recent loudness (0...1), newest last, for the waveform.
    private(set) var levels: [Double] = Array(repeating: 0, count: DictationController.historyLength)
    /// Shown briefly below the pill the first few times.
    private(set) var showsHint = false
    /// What's been said so far and won't change.
    private(set) var preview = ""
    /// The newest words, which may still change.
    private(set) var pendingPreview = ""
    private var take: LiveTake?
    /// What the model is doing before it can listen (downloading or loading), if anything.
    private(set) var setup: SpeechPreparation?
    var setupProgress: Double? {
        if case .downloading(let fraction) = setup { return fraction }
        return nil
    }
    var isLoadingModel: Bool {
        if case .loading = setup { return true }
        return false
    }
    /// Any key combination the user records; nil turns the shortcut off.
    var shortcut: KeyCombo? {
        didSet {
            if let shortcut, let data = try? JSONEncoder().encode(shortcut) {
                UserDefaults.standard.set(data, forKey: Self.shortcutKey)
            } else {
                UserDefaults.standard.set(Data(), forKey: Self.shortcutKey)
            }
            installShortcut()
        }
    }

    /// False when another app already owns the chosen shortcut.
    private(set) var shortcutIsAvailable = true

    static let historyLength = 24
    private static let shortcutKey = "dictationKeyCombo"
    private static let usesKey = "dictationUses"
    private static let holdThreshold: TimeInterval = 0.6
    private var startedAt = Date.distantPast
    private static let maximumDuration: Duration = .seconds(600)

    private unowned let model: AppModel
    private let panel = DictationPanelHost()
    private var capture: DictationCapture?
    private var workTask: Task<Void, Never>?
    private var shortcutToken: UInt32?
    private var sessionTokens: [UInt32] = []

    init(model: AppModel) {
        self.model = model
        shortcut = Self.savedShortcut()
    }

    // MARK: - Shortcut

    private static func savedShortcut() -> KeyCombo? {
        guard let data = UserDefaults.standard.data(forKey: shortcutKey) else { return .optionSpace }
        return data.isEmpty ? nil : (try? JSONDecoder().decode(KeyCombo.self, from: data)) ?? .optionSpace
    }

    /// Stops the shortcut firing while a new one is being recorded.
    func suspendShortcut() {
        HotKeys.shared.unregister(shortcutToken)
        shortcutToken = nil
    }

    func installShortcut() {
        HotKeys.shared.unregister(shortcutToken)
        shortcutToken = nil
        guard let shortcut else {
            shortcutIsAvailable = true
            return
        }
        shortcutToken = HotKeys.shared.register(keyCode: shortcut.keyCode, modifiers: shortcut.modifiers,
                                                onRelease: { [weak self] in self?.shortcutReleased() }) { [weak self] in
            self?.toggle()
        }
        shortcutIsAvailable = shortcutToken != nil
    }

    // MARK: - Flow

    /// Tap the shortcut to start and again to finish, or hold it while you talk and let go.
    func toggle() {
        switch phase {
        case .hidden, .finished: start()
        case .listening:
            // A second press right after starting is a bounce, not "I'm done".
            guard Date().timeIntervalSince(startedAt) > 0.4 else { return }
            finish()
        case .transcribing: break
        }
    }

    private func shortcutReleased() {
        // Held for a while: push-to-talk, so letting go means done.
        if phase == .listening, Date().timeIntervalSince(startedAt) > Self.holdThreshold { finish() }
    }

    func start() {
        // The microphone is already in use by the recording; don't fight over it.
        guard !model.isRecording else { return NSSound.beep() }
        workTask?.cancel()
        levels = Array(repeating: 0, count: Self.historyLength)
        let uses = UserDefaults.standard.integer(forKey: Self.usesKey)
        showsHint = uses < 5
        UserDefaults.standard.set(uses + 1, forKey: Self.usesKey)
        phase = .listening
        preview = ""
        pendingPreview = ""
        let take = LiveTake(vocabulary: model.settings.vocabulary) { [weak self] settled, pending in
            self?.preview = settled
            self?.pendingPreview = pending
        }
        self.take = take
        startedAt = Date()
        panel.show(controller: self)
        claimSessionKeys()

        let capture = DictationCapture()
        self.capture = capture
        workTask = Task {
            do {
                try await RecordingSession.requestPermissions(for: .microphone)
                guard phase == .listening else { return }
                try capture.start(onLevel: { [weak self] rms in
                    let level = DictationLevel.normalized(rms: rms)
                    Task { @MainActor in self?.push(level) }
                }, onSamples: take.listener)
                take.attach(try await prepare())
                try await Task.sleep(for: Self.maximumDuration)
                if phase == .listening { finish() }
            } catch is CancellationError {
            } catch {
                // Finished or cancelled meanwhile: that path reports its own result.
                guard phase == .listening, self.capture === capture else { return }
                capture.stop()
                take.cancel()
                end(.failed(error.localizedDescription))
            }
            if showsHint {
                try? await Task.sleep(for: .seconds(3))
                showsHint = false
            }
        }
    }

    func finish() {
        guard phase == .listening, let take else { return }
        claimEscapeOnly()
        showsHint = false
        phase = .transcribing
        capture?.stop()
        capture = nil
        workTask?.cancel()
        workTask = Task {
            do {
                take.attach(try await prepare())
                end(try await take.finish())
            } catch is CancellationError {
            } catch {
                end(.failed(error.localizedDescription))
            }
        }
    }

    func cancel() {
        take?.cancel()
        releaseSessionKeys()
        capture?.stop()
        capture = nil
        workTask?.cancel()
        hide()
    }

    // MARK: - Helpers

    private func prepare() async throws -> TinyASRKit {
        defer { setup = nil }
        return try await model.speech.prepare(languages: model.engine.languages) { [weak self] state in
            Task { @MainActor in self?.setup = state == .ready ? nil : state }
        }
    }

    private func push(_ level: Double) {
        guard phase == .listening else { return }
        // Rise quickly, fall gently, like a VU meter.
        let previous = levels.last ?? 0
        let smoothed = level > previous ? level : previous * 0.6 + level * 0.4
        levels = Array(levels.dropFirst()) + [smoothed]
    }

    private func end(_ outcome: Outcome) {
        releaseSessionKeys()
        phase = .finished(outcome)
        if case .failed = outcome { NSSound.beep() }
        workTask = Task {
            try? await Task.sleep(for: outcome == .pasted ? .seconds(0.9) : .seconds(1.8))
            guard !Task.isCancelled else { return }
            hide()
        }
    }

    private func hide() {
        phase = .hidden
        panel.hide()
    }

    /// Return and Escape belong to the pill only while it's listening.
    private func claimSessionKeys() {
        releaseSessionKeys()
        let keys: [(Int, () -> Void)] = [
            (kVK_Return, { [weak self] in self?.finish() }),
            (kVK_ANSI_KeypadEnter, { [weak self] in self?.finish() }),
            (kVK_Escape, { [weak self] in self?.cancel() }),
        ]
        sessionTokens = keys.compactMap { HotKeys.shared.register(keyCode: $0.0, modifiers: 0, action: $0.1) }
    }

    /// While the words are being worked out, Esc still cancels.
    private func claimEscapeOnly() {
        releaseSessionKeys()
        if let token = HotKeys.shared.register(keyCode: kVK_Escape, modifiers: 0, action: { [weak self] in self?.cancel() }) {
            sessionTokens = [token]
        }
    }

    private func releaseSessionKeys() {
        sessionTokens.forEach { HotKeys.shared.unregister($0) }
        sessionTokens = []
    }
}
