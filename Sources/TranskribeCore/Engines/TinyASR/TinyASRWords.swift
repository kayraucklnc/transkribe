import Foundation

/// The recognizer's JSON, and turning its words into timed segments.
enum TinyASRWords {
    struct Word: Decodable, Equatable {
        var text: String
        var start: TimeInterval
        var end: TimeInterval
        /// Written without a space before it (Chinese, Japanese).
        var join: Bool?
    }

    struct Event: Decodable {
        var type: String
        var words: [Word]?
        var open: [Word]?
        var tail: [Word]?
    }

    static func events(_ json: String) throws -> [Event] {
        try JSONDecoder().decode([Event].self, from: Data(json.utf8))
    }

    static func words(_ json: String) throws -> [Word] {
        try JSONDecoder().decode([Word].self, from: Data(json.utf8))
    }

    /// Sentences with word times, `offset` seconds later than the recognizer's clock.
    static func segments(_ words: [Word], offset: TimeInterval, vocabulary: [String]) -> [RawSegment] {
        var segments: [RawSegment] = []
        var current: [TranskribeCore.Word] = []
        func flush() {
            guard let first = current.first, let last = current.last else { return }
            let timed = VocabularyCorrector.correct(words: current, vocabulary: vocabulary)
            let text = timed.map(\.text).joined().trimmingCharacters(in: .whitespaces)
            segments.append(RawSegment(start: first.start, end: last.end,
                                       text: VocabularyCorrector.correct(text, vocabulary: vocabulary), words: timed))
            current = []
        }
        for word in words where !word.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let start = word.start + offset, end = max(word.start, word.end) + offset
            if let last = current.last, start - last.end > pause { flush() }
            current.append(TranskribeCore.Word(start: start, end: end, text: (word.join == true ? "" : " ") + word.text))
            if let mark = word.text.last, ".?!…。？！".contains(mark) { flush() }
        }
        flush()
        return segments
    }

    /// A pause this long starts a new segment even mid-sentence.
    static let pause: TimeInterval = 0.8
}
