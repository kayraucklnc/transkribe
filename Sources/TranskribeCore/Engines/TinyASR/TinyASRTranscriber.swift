import Foundation

/// Transcribes with TinyASR in the user's languages: whole files, or live through `makeStream`.
public final class TinyASRTranscriber: SpeechEngine, @unchecked Sendable {
    public let languages: [String]
    let vocabulary: [String]
    private let engine: TinyASREngine
    private let queue = DispatchQueue(label: "transkribe.speech.file", qos: .userInitiated, attributes: .concurrent)

    public init(engine: TinyASREngine, languages: [String], vocabulary: [String]) {
        self.engine = engine
        self.languages = TinyASRFiles.languages(for: languages)
        self.vocabulary = vocabulary
    }

    public func prepare(onProgress: @escaping @Sendable (SpeechPreparation) -> Void) async throws {
        _ = try await engine.prepare(languages: languages, onProgress: onProgress)
    }

    func makeStream(onProgress: @escaping @Sendable (SpeechPreparation) -> Void = { _ in }) async throws -> SpeechStream {
        SpeechStream(kit: try await engine.prepare(languages: languages, onProgress: onProgress), vocabulary: vocabulary)
    }

    public func transcribe(samples: [Float], onSegments: @escaping @Sendable ([RawSegment]) -> Void) async throws -> SpeechOutput {
        let kit = try await engine.prepare(languages: languages)
        return try await run { isCancelled in
            // The start is enough to begin with: every piece is checked again below.
            guard let main = kit.detect(Array(samples.prefix(Int(PCMStore.sampleRate) * 60))).language ?? kit.languages.first else {
                return SpeechOutput(segments: [], language: nil)
            }
            var segments: [RawSegment] = []
            var weights: [String: Int] = [:]
            try self.decode(samples, in: main, kit: kit, isCancelled: isCancelled) { piece in
                var language = main
                var found = piece
                if let start = piece.first?.start, let end = piece.last?.end {
                    let clip = Self.slice(samples, from: start - 0.1, to: end + 0.2)
                    let heard = kit.languages.count > 1 ? kit.detect(clip) : nil
                    if let heard, let other = heard.language, other != main, heard.isSure, heard.speech >= 2 {
                        var redone: [RawSegment] = []
                        try self.decode(clip, in: other, kit: kit, isCancelled: isCancelled) { redone += $0 }
                        if !redone.isEmpty {
                            language = other
                            found = redone.map { TrackTranscriber.shift($0, by: max(0, start - 0.1)) }
                        }
                    }
                }
                segments += found
                weights[language, default: 0] += found.reduce(0) { $0 + $1.text.count }
                onSegments(segments)
            }
            return SpeechOutput(segments: segments, language: LanguageWeights.dominant(weights) ?? main, languageWeights: weights)
        }
    }

    /// For a stretch the first pass came back empty on: the live recognizer hears some of those.
    public func transcribe(samples: [Float], language: String?,
                           onSegments: @escaping @Sendable ([RawSegment]) -> Void) async throws -> SpeechOutput {
        guard let language, languages.contains(language) else { return try await transcribe(samples: samples, onSegments: onSegments) }
        let kit = try await engine.prepare(languages: languages)
        return try await run { isCancelled in
            // The languages around it are a good guess, unless the clip itself clearly says otherwise.
            let heard = kit.languages.count > 1 ? kit.detect(samples) : nil
            let language = heard.flatMap { ($0.isSure && $0.speech >= 1) || $0.speech >= 2 ? $0.language : nil } ?? language
            let stream = SpeechStream(kit: kit, vocabulary: self.vocabulary, language: language)
            try stream.append(samples)
            try stream.finish()
            var segments = stream.committed
            if segments.isEmpty { try self.decode(samples, in: language, kit: kit, isCancelled: isCancelled) { segments += $0 } }
            return SpeechOutput(segments: segments, language: language,
                                languageWeights: [language: segments.reduce(0) { $0 + $1.text.count }])
        }
    }

    /// The full-context recognizer, piece by piece (up to 20 s each).
    private func decode(_ samples: [Float], in language: String, kit: TinyASRKit, isCancelled: () -> Bool,
                        onPiece: ([RawSegment]) throws -> Void) throws {
        let model = try kit.model(for: language)
        var reason = [CChar](repeating: 0, count: 512)
        guard let file = kit.library.newFile(model.pointer, language, 0, &reason, reason.count) else {
            throw TinyASRError.failed(String(cString: reason))
        }
        defer { kit.library.freeFile(file) }
        kit.library.pushFile(file, samples, samples.count)
        kit.library.finishFile(file)
        while let json = kit.library.nextInFile(file) {
            if isCancelled() { throw CancellationError() }
            try onPiece(TinyASRWords.segments(try TinyASRWords.words(String(cString: json)), offset: 0, vocabulary: vocabulary))
        }
    }

    private static func slice(_ samples: [Float], from start: TimeInterval, to end: TimeInterval) -> [Float] {
        let lower = max(0, Int(start * PCMStore.sampleRate)), upper = min(samples.count, Int(end * PCMStore.sampleRate))
        return upper > lower ? Array(samples[lower..<upper]) : []
    }

    /// Decoding blocks its thread for seconds, so it runs outside Swift's own thread pool.
    private func run(_ work: @escaping (_ isCancelled: () -> Bool) throws -> SpeechOutput) async throws -> SpeechOutput {
        let flag = CancelFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { continuation.resume(with: Result { try work { flag.isSet } }) }
            }
        } onCancel: { flag.set() }
    }
}

private final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}
