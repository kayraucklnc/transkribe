import Foundation

/// Speech to text while it's being said. Audio goes in as it arrives; settled sentences and the
/// newest, still changing words can be read at any time.
///
/// The recognizer listens in one language at a time. Every settled sentence is checked, and one
/// clearly said in another of the user's languages is written again in that language, which the
/// stream then stays in. So is speech that isn't settled yet: the wrong language can hear nothing
/// at all in it. That way a conversation can move between Turkish and English.
///
/// Not thread-safe: use it from one queue.
final class SpeechStream {
    private(set) var committed: [RawSegment] = []
    private(set) var pending: [RawSegment] = []
    private(set) var languageWeights: [String: Int] = [:]
    private(set) var language: String?

    private let kit: TinyASRKit
    private let vocabulary: [String]
    private var model: TinyASRKit.Model?
    private var session: OpaquePointer?
    /// Audio that may still be needed: what isn't settled yet. Starts at sample `audioStart`.
    private var audio: [Float] = []
    private var audioStart = 0
    private var sessionStart = 0
    private var nextDetection = 0
    /// Sentences starting before this have had their language checked.
    private var judgedUntil: TimeInterval = 0
    /// The sample at which unsettled speech is next checked for another language.
    private var nextCheck = 0
    /// Another language the last check pointed to without being sure.
    private var suspected: String?
    /// Everything before this sample was written down by `settle`.
    private var settledUntil = 0

    private static let rate = PCMStore.sampleRate
    /// How often to try telling the language while it isn't known.
    private static let detectionStep = Int(rate * 0.4)
    /// Enough speech to tell the language even when unsure (right on 164 of 167 clips).
    private static let enoughSpeech: TimeInterval = 2
    /// A lone "Evet." followed by silence isn't kept waiting longer than this.
    private static let longestWait = Int(rate * 5)

    /// With `language`, listens in that language only.
    init(kit: TinyASRKit, vocabulary: [String], language: String? = nil) {
        self.kit = kit
        self.vocabulary = vocabulary
        fixedLanguage = language
    }

    private let fixedLanguage: String?
    private var choosesLanguage: Bool { fixedLanguage == nil && kit.languages.count > 1 }

    deinit { kit.library.freeSession(session) }

    func append(_ samples: [Float]) throws {
        guard !samples.isEmpty else { return }
        audio += samples
        if session == nil {
            try begin(isLast: false)
        } else {
            _ = try consume(kit.library.push(session, samples, samples.count))
            try checkUnsettled()
        }
    }

    /// Settles the last words. Nothing may be appended after this.
    func finish() throws {
        if session == nil { try begin(isLast: true) }
        guard session != nil else { return }
        // A last sentence in another language opens a new session, which needs finishing too.
        while try consume(kit.library.finish(session)) {}
        pending = []
    }

    // MARK: - Language

    private func begin(isLast: Bool) throws {
        guard choosesLanguage else {
            return try open(fixedLanguage ?? kit.languages.first ?? "en", at: audioStart)
        }
        guard isLast || audio.count >= nextDetection else { return }
        let heard = kit.detect(audio)
        guard let found = heard.language else {
            // Nobody has spoken: keep only the last second, where a first word may be starting.
            drop(before: audioStart + audio.count - Int(Self.rate))
            nextDetection = audio.count + Self.detectionStep
            return
        }
        nextDetection = audio.count + Self.detectionStep
        guard isLast || heard.speech >= Self.enoughSpeech || (heard.speech >= 1 && heard.isSure) || audio.count >= Self.longestWait else { return }
        try open(found, at: audioStart)
    }

    /// Starts listening in `language` from sample `start` on, catching up on what's been heard since.
    private func open(_ language: String, at start: Int) throws {
        let model = try kit.model(for: language)
        var reason = [CChar](repeating: 0, count: 512)
        guard let fresh = kit.library.newSession(model.pointer, language, { ProcessInfo.processInfo.systemUptime }, 0, 0,
                                                 &reason, reason.count) else {
            throw TinyASRError.failed(String(cString: reason))
        }
        kit.library.freeSession(session)
        session = fresh
        self.model = model
        self.language = language
        pending = []
        drop(before: start)
        sessionStart = audioStart
        nextCheck = audioStart + audio.count + Int(Self.rate * 2)
        let heard = audio
        guard !heard.isEmpty else { return }
        _ = try consume(kit.library.push(session, heard, heard.count))
    }

    /// Someone may have started speaking another language: don't wait for the sentence to settle.
    private func checkUnsettled() throws {
        let heardUntil = audioStart + audio.count
        guard choosesLanguage, heardUntil >= nextCheck else { return }
        nextCheck = heardUntil + Int(Self.rate)
        var start = max(audioStart, Int((committed.last?.end ?? 0) * Self.rate))
        let unsettled = Array(audio[(start - audioStart)...])
        let heard = kit.detect(unsettled)
        // Unsure is good enough when the current language makes nothing of what's being said.
        let isLost = pending.isEmpty && heard.speech >= Self.enoughSpeech + 1
        guard heard.speech >= Self.enoughSpeech, let other = heard.language, other != language else {
            suspected = nil
            return
        }
        // So is the same answer twice in a row, a second apart.
        guard heard.isSure || isLost || suspected == other else {
            suspected = other
            return
        }
        suspected = nil
        // The first of it may be the end of what was said before, in the language it was said in.
        let phrases = GapFinder.speechRegions(in: unsettled)
        for (phrase, next) in zip(phrases, phrases.dropFirst()) {
            let clip = unsettled[Int(phrase.lowerBound * Self.rate)..<Int(phrase.upperBound * Self.rate)]
            guard kit.detect(Array(clip)).language == language else { break }
            let end = start + Int((phrase.upperBound + next.lowerBound) / 2 * Self.rate)
            // From the phrase itself, so the tail of the word before it isn't heard twice.
            try settle(from: start + max(0, Int((phrase.lowerBound - 0.2) * Self.rate)), to: end)
        }
        start = max(start, settledUntil)
        judgedUntil = Double(heardUntil) / Self.rate
        try open(other, at: start)
    }

    /// Writes a stretch down for good in the current language, apart from the running session.
    private func settle(from start: Int, to end: Int) throws {
        guard let language, end > start, start >= audioStart, end <= audioStart + audio.count else { return }
        let part = SpeechStream(kit: kit, vocabulary: vocabulary, language: language)
        try part.append(Array(audio[(start - audioStart)..<(end - audioStart)]))
        try part.finish()
        let segments = part.committed.map { TrackTranscriber.shift($0, by: Double(start) / Self.rate) }
        committed += segments
        languageWeights[language, default: 0] += segments.reduce(0) { $0 + $1.text.count }
        settledUntil = end
    }

    private func drop(before sample: Int) {
        let count = min(audio.count, max(0, sample - audioStart))
        guard count > 0 else { return }
        audio.removeFirst(count)
        audioStart += count
    }

    // MARK: - Results

    /// Takes in the recognizer's events. True if they led to a new session in another language.
    private func consume(_ json: UnsafePointer<CChar>?) throws -> Bool {
        guard let json else { return false }
        // The text belongs to the library until its next call; String copies it.
        let events = try TinyASRWords.events(String(cString: json))
        let offset = Double(sessionStart) / Self.rate
        for event in events {
            switch event.type {
            case "commit":
                guard let words = event.words, let first = words.first, let last = words.last else { continue }
                let start = first.start + offset, end = last.end + offset
                if let other = otherLanguage(from: start, to: end) {
                    // Everything after this came from listening in the wrong language too.
                    let previousEnd = committed.last?.end ?? 0
                    try open(other, at: Int(max(previousEnd, start - 0.3) * Self.rate))
                    return true
                }
                let segments = TinyASRWords.segments(words, offset: offset, vocabulary: vocabulary)
                committed += segments
                languageWeights[language ?? "", default: 0] += segments.reduce(0) { $0 + $1.text.count }
                drop(before: Int((end - 1) * Self.rate))
            case "partial":
                pending = TinyASRWords.segments((event.open ?? []) + (event.tail ?? []), offset: offset, vocabulary: vocabulary)
            default:
                break
            }
        }
        return false
    }

    /// The language of a settled sentence, if it's clearly not the one being listened in.
    private func otherLanguage(from start: TimeInterval, to end: TimeInterval) -> String? {
        guard choosesLanguage, start >= judgedUntil else { return nil }
        judgedUntil = end
        let lower = max(0, Int((start - 0.1) * Self.rate) - audioStart)
        let upper = min(audio.count, Int((end + 0.2) * Self.rate) - audioStart)
        guard upper > lower else { return nil }
        let heard = kit.detect(Array(audio[lower..<upper]))
        guard heard.speech >= 1, heard.isSure, heard.language != language else { return nil }
        return heard.language
    }
}
