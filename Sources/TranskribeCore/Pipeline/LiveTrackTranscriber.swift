import Foundation

/// Transcribes a recording while it's being made: words appear within a second of being said and
/// settle sentence by sentence, with who said them.
public final class LiveTrackTranscriber: @unchecked Sendable {
    private let source: AudioSource
    private let engine: TinyASRTranscriber
    private let speakers: LiveSpeakers?
    private let queue = DispatchQueue(label: "transkribe.speech.live", qos: .userInitiated)

    /// Audio given to the recognizer at once while catching up, so text keeps appearing meanwhile.
    private static let longestStep: TimeInterval = 2
    private static let poll: Duration = .milliseconds(150)

    /// `isRoom`: people around one microphone, or an audio file; not the far side of a call.
    public init(source: AudioSource, engine: TinyASRTranscriber, diarizer: DiarizationEngine?, voices: VoiceprintEngine?,
                isRoom: Bool = true) {
        self.source = source
        self.engine = engine
        speakers = diarizer.map { LiveSpeakers(source: source, diarizer: $0, voices: voices, isRoom: isRoom) }
    }

    /// Runs until the source is complete and every word is in. `onProgress` is awaited, so slow
    /// listeners get fewer updates instead of a growing queue of them.
    public func run(onPreparation: @escaping @Sendable (SpeechPreparation) -> Void = { _ in },
                    onProgress: @escaping @Sendable (LiveTrackProgress) async -> Void) async throws -> TrackTranscriber.Result {
        let following = Task { [speakers] in try await speakers?.run() }
        return try await withTaskCancellationHandler {
            let stream = try await engine.makeStream(onProgress: onPreparation)
            let box = StreamBox(stream)
            var heard: TimeInterval = 0
            var last: (words: StreamBox.State, turns: [SpeakerTurn])?
            while true {
                try Task.checkCancellation()
                let complete = source.isComplete
                let available = try await source.availableDuration()
                let end = min(available, heard + Self.longestStep)
                if end - heard > 0.05 {
                    let samples = try await source.read(from: heard, to: end)
                    try await perform { try box.stream.append(samples) }
                    heard = end
                } else if complete {
                    break
                } else {
                    try await Task.sleep(for: Self.poll)
                }
                let state = await box.state(on: queue), turns = speakers?.turns ?? []
                if last?.words != state || last?.turns != turns {
                    last = (state, turns)
                    await onProgress(progress(state, turns: turns, heard: heard, available: available))
                }
            }
            try await perform { try box.stream.finish() }
            var state = await box.state(on: queue)
            await onProgress(progress(state, turns: speakers?.turns ?? [], heard: heard, available: heard))
            state.committed = try await fillGaps(state, duration: heard)
            // Speakers are extra: without them the text still stands.
            do { try await following.value } catch is CancellationError { throw CancellationError() } catch {}
            return TrackTranscriber.Result(segments: state.committed, turns: speakers?.turns ?? [], rawTurns: speakers?.rawTurns ?? [],
                                           language: LanguageWeights.dominant(state.weights), languageWeights: state.weights)
        } onCancel: { following.cancel() }
    }

    private func progress(_ state: StreamBox.State, turns: [SpeakerTurn], heard: TimeInterval, available: TimeInterval) -> LiveTrackProgress {
        LiveTrackProgress(committed: state.committed, pending: state.pending, committedUntil: state.committed.last?.end ?? 0,
                          availableDuration: available, turns: turns, language: LanguageWeights.dominant(state.weights))
    }

    /// Goes back once over speech that got no text.
    private func fillGaps(_ state: StreamBox.State, duration: TimeInterval) async throws -> [RawSegment] {
        var segments = state.committed
        let step: TimeInterval = 300
        for start in stride(from: 0, to: duration, by: step) {
            try Task.checkCancellation()
            let end = min(duration, start + step)
            let samples = try await source.read(from: start, to: end)
            let near = segments.filter { $0.end > start && $0.start < end }.map { TrackTranscriber.shift($0, by: -start) }
            let filled = try await GapFiller.fill(near, samples: samples, language: LanguageWeights.dominant(state.weights), engine: engine)
            segments += filled.map { TrackTranscriber.shift($0, by: start) }
        }
        return segments.sorted { $0.start < $1.start }
    }

    private func perform(_ work: @escaping @Sendable () throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { continuation.resume(with: Result { try work() }) }
        }
    }
}

/// Lets the stream, which lives on one queue, be passed along with the work that uses it.
private final class StreamBox: @unchecked Sendable {
    struct State: Equatable, Sendable {
        var committed: [RawSegment]
        var pending: [RawSegment]
        var weights: [String: Int]
    }

    let stream: SpeechStream
    init(_ stream: SpeechStream) { self.stream = stream }

    func state(on queue: DispatchQueue) async -> State {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: State(committed: self.stream.committed, pending: self.stream.pending,
                                                     weights: self.stream.languageWeights))
            }
        }
    }
}
