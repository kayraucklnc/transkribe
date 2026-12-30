import Foundation

/// What a speech engine is doing before it can listen.
public enum SpeechPreparation: Sendable, Equatable {
    case downloading(Double)
    case loading
    case ready
}

public struct SpeechOutput: Sendable {
    public var segments: [RawSegment]
    public var language: String?
    /// Characters of text per language, to pick the language of a long recording.
    public var languageWeights: [String: Int]

    public init(segments: [RawSegment], language: String?, languageWeights: [String: Int] = [:]) {
        self.segments = segments
        self.language = language
        self.languageWeights = languageWeights
    }
}

/// Something that turns 16 kHz mono audio into timed text.
public protocol SpeechEngine: AnyObject, Sendable {
    /// Downloads (first time only) and loads whatever the engine needs.
    func prepare(onProgress: @escaping @Sendable (SpeechPreparation) -> Void) async throws
    func transcribe(samples: [Float], onSegments: @escaping @Sendable ([RawSegment]) -> Void) async throws -> SpeechOutput
    /// Same, in a language already known from the audio around it. Short clips (a retried gap)
    /// are too short to tell Turkish from English reliably.
    func transcribe(samples: [Float], language: String?,
                    onSegments: @escaping @Sendable ([RawSegment]) -> Void) async throws -> SpeechOutput
}

public extension SpeechEngine {
    func transcribe(samples: [Float], language: String?,
                    onSegments: @escaping @Sendable ([RawSegment]) -> Void) async throws -> SpeechOutput {
        try await transcribe(samples: samples, onSegments: onSegments)
    }
}

/// How much was said in each language.
public enum LanguageWeights {
    /// The language with the most transcribed text.
    public static func dominant(_ weights: [String: Int]) -> String? {
        weights.filter { !$0.key.isEmpty && $0.value > 0 }
            .max { $0.value < $1.value || ($0.value == $1.value && $0.key > $1.key) }?.key
    }

    public static func merge(_ a: [String: Int], _ b: [String: Int]) -> [String: Int] {
        a.merging(b, uniquingKeysWith: +)
    }
}
