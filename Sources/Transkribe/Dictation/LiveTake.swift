import AppKit
import TranskribeCore

/// One dictation take: listens, types each sentence into the app you started in as soon as it's
/// settled, and leaves the words that may still change to the pill.
@MainActor
final class LiveTake {
    private let target: pid_t?
    private let onText: (_ settled: String, _ pending: String) -> Void
    private var insertion = LiveInsertion()
    private var isOver = false
    private var dictation: LiveDictation?

    init(vocabulary: [String], onText: @escaping (_ settled: String, _ pending: String) -> Void) {
        self.onText = onText
        target = NSWorkspace.shared.frontmostApplication?.processIdentifier
        dictation = LiveDictation(vocabulary: vocabulary) { [weak self] transcript in
            Task { @MainActor in self?.hear(transcript) }
        }
    }

    /// Hand this to the microphone; safe to call from the audio thread.
    var listener: @Sendable ([Float]) -> Void {
        { [dictation] in dictation?.append($0) }
    }

    func attach(_ kit: TinyASRKit) { dictation?.attach(kit) }

    func finish() async throws -> DictationController.Outcome {
        defer { isOver = true }
        guard let transcript = try await dictation?.finish(), !isOver else { throw CancellationError() }
        hear(transcript)
        if !insertion.waiting.isEmpty {
            // Nowhere to type, or you've moved to another app: what's left goes on the clipboard.
            TextInserter.copy(insertion.waiting)
            return .copied
        }
        return insertion.hasTyped ? .pasted : .nothingHeard
    }

    /// Stops typing. Sentences already typed stay: they're yours to edit now.
    func cancel() {
        isOver = true
        dictation?.cancel()
    }

    private func hear(_ transcript: LiveTranscript) {
        guard !isOver else { return }
        insertion.hear(transcript)
        if !insertion.waiting.isEmpty, let text = insertion.take(canType: TextInserter.canType(into: target)) {
            TextInserter.type(text)
        }
        onText(transcript.settled, transcript.pending)
    }
}
