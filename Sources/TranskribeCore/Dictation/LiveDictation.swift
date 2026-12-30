import Foundation

/// One dictation take: audio goes in as it's heard, words come out while you're still talking.
/// Audio heard before the models are ready is kept and caught up on.
public final class LiveDictation: @unchecked Sendable {
    private let queue = DispatchQueue(label: "transkribe.dictation", qos: .userInteractive)
    private let vocabulary: [String]
    private let onUpdate: @Sendable (LiveTranscript) -> Void
    // Everything below is only touched on `queue`.
    private var stream: SpeechStream?
    private var backlog: [Float] = []
    private var transcript = LiveTranscript()
    private var failure: Error?
    private var isOver = false

    public init(vocabulary: [String] = [], onUpdate: @escaping @Sendable (LiveTranscript) -> Void) {
        self.vocabulary = vocabulary
        self.onUpdate = onUpdate
    }

    public func append(_ samples: [Float]) {
        queue.async { self.hear(samples) }
    }

    /// Call once the models are ready.
    public func attach(_ kit: TinyASRKit) {
        queue.async {
            guard self.stream == nil else { return }
            self.stream = SpeechStream(kit: kit, vocabulary: self.vocabulary)
            let heard = self.backlog
            self.backlog = []
            self.hear(heard)
        }
    }

    /// Settles the last words. `attach` must have been called.
    public func finish() async throws -> LiveTranscript {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try self.end() }) }
        }
    }

    /// Nothing more is reported after this.
    public func cancel() {
        queue.async { self.isOver = true }
    }

    private func hear(_ samples: [Float]) {
        guard !isOver, failure == nil else { return }
        guard let stream else {
            backlog += samples
            return
        }
        do {
            try stream.append(samples)
            report(stream)
        } catch {
            failure = error
        }
    }

    private func end() throws -> LiveTranscript {
        guard !isOver else { throw CancellationError() }
        if let failure { throw failure }
        guard let stream else { throw TinyASRError.failed("not ready") }
        try stream.finish()
        report(stream)
        isOver = true
        return transcript
    }

    private func report(_ stream: SpeechStream) {
        let now = LiveTranscript(settled: stream.committed.map(\.text).joined(separator: " "),
                                 pending: stream.pending.map(\.text).joined(separator: " "))
        guard now != transcript else { return }
        transcript = now
        onUpdate(now)
    }
}
