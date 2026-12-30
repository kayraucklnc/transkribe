import Foundation

/// Who is speaking, while a recording runs. Every few seconds the voices so far are told apart by
/// how they sound: `RoomVoices` for people around one microphone, `VoiceSeparator` for a call.
final class LiveSpeakers: @unchecked Sendable {
    private let source: AudioSource
    private let diarizer: DiarizationEngine
    private let voices: VoiceprintEngine?
    private let room: RoomListener?
    private let cache = VoiceprintCache()
    private let lock = NSLock()
    private var current: [SpeakerTurn] = []
    private var raw: [SpeakerTurn] = []

    /// New speech between two looks at the voices.
    private static let minimumStep: TimeInterval = 2

    init(source: AudioSource, diarizer: DiarizationEngine, voices: VoiceprintEngine?, isRoom: Bool) {
        room = isRoom ? voices.map(RoomListener.init) : nil
        self.source = source
        self.diarizer = diarizer
        self.voices = voices
    }

    /// The best answer so far.
    var turns: [SpeakerTurn] { lock.withLock { current } }
    /// The speaker model's own turns, for the final pass over the whole recording.
    var rawTurns: [SpeakerTurn] { lock.withLock { raw } }

    /// Follows the recording until it ends. Text never waits for this.
    func run() async throws {
        let stream = try await diarizer.makeStream()
        var heard: TimeInterval = 0
        var separated: [SpeakerTurn] = []
        var separatedUntil: TimeInterval = 0
        var nextLook = Self.minimumStep
        while true {
            try Task.checkCancellation()
            let complete = source.isComplete
            let available = try await source.availableDuration()
            guard available - heard > (complete ? 0.01 : 0.4) else {
                if complete { break }
                try await Task.sleep(for: .milliseconds(200))
                continue
            }
            let end = min(available, heard + 30)
            let audio = try await source.read(from: heard, to: end)
            try stream.append(audio)
            // Without the voice model the speaker model's own turns still stand.
            try? await room?.append(audio)
            heard = end
            let found = stream.rawTurns(includingTentative: true)
            if let voices, heard >= nextLook, !found.isEmpty {
                let began = Date()
                let source = source
                let fresh: [SpeakerTurn]? = if let room { room.turns(speech: found) } else {
                    try? await voices.separateVoices(turns: found, isGrowing: true, cache: cache,
                                                     read: { try await source.read(from: $0, to: $1) })
                }
                if let fresh, !fresh.isEmpty {
                    // Numbered from 1 even when there were no voiceprints to go by: 0 means "Me".
                    separated = SpeakerContinuity.align(DiarizationEngine.renumbered(fresh), to: separated)
                    separatedUntil = heard
                }
                // Longer recordings take longer to look through: never more than a tenth of the time.
                nextLook = heard + max(Self.minimumStep, Date().timeIntervalSince(began) * 10)
            }
            let turns = separated.isEmpty ? DiarizationEngine.renumbered(DiarizationEngine.select(found, speakerCount: nil))
                : SpeakerContinuity.extend(separated, until: separatedUntil, with: found)
            lock.withLock { (current, raw) = (turns, found) }
        }
        try stream.finish()
        let all = stream.rawTurns()
        let last = room?.turns(speech: all) ?? []
        lock.withLock {
            raw = all
            if !last.isEmpty { current = SpeakerContinuity.align(last, to: separated) }
        }
    }
}

/// Keeps speaker numbers steady while the voices are told apart again and again.
public enum SpeakerContinuity {
    /// `new`, with each voice numbered like the earlier voice it shares the most time with.
    /// Voices heard for the first time get the next free numbers.
    public static func align(_ new: [SpeakerTurn], to old: [SpeakerTurn]) -> [SpeakerTurn] {
        guard !old.isEmpty else { return new }
        var shared: [(new: Int, old: Int, seconds: TimeInterval)] = []
        for (speaker, turns) in Dictionary(grouping: new, by: \.speaker) {
            for (earlier, before) in Dictionary(grouping: old, by: \.speaker) {
                let seconds = overlap(turns, before)
                if seconds > 0 { shared.append((speaker, earlier, seconds)) }
            }
        }
        shared.sort { ($1.seconds, $0.old, $0.new) < ($0.seconds, $1.old, $1.new) }
        var numbers: [Int: Int] = [:]
        var taken = Set<Int>()
        for pair in shared where numbers[pair.new] == nil && !taken.contains(pair.old) {
            numbers[pair.new] = pair.old
            taken.insert(pair.old)
        }
        var next = (old.map(\.speaker) + [0]).max()! + 1
        for turn in new.sorted(by: { $0.start < $1.start }) where numbers[turn.speaker] == nil {
            numbers[turn.speaker] = next
            next += 1
        }
        return new.map { SpeakerTurn(start: $0.start, end: $0.end, speaker: numbers[$0.speaker]!) }
    }

    /// `turns` were worked out up to `until`; what the speaker model (`raw`) heard since is added,
    /// each of its slots speaking as the voice it held last.
    static func extend(_ turns: [SpeakerTurn], until: TimeInterval, with raw: [SpeakerTurn]) -> [SpeakerTurn] {
        let later = raw.filter { $0.end > until + 0.05 }
        guard !later.isEmpty else { return turns }
        var result = turns
        for turn in later {
            let before = raw.filter { $0.speaker == turn.speaker && $0.start < until }
            let held = before.sorted { $0.start > $1.start }.lazy.compactMap { slot in
                turns.map { ($0.speaker, min($0.end, slot.end) - max($0.start, slot.start)) }.filter { $0.1 > 0 }
                    .max { $0.1 < $1.1 }?.0
            }.first
            // A slot never heard before is probably someone new, but its voice hasn't been compared yet.
            guard let speaker = held ?? turns.max(by: { $0.end < $1.end })?.speaker else { continue }
            result.append(SpeakerTurn(start: max(turn.start, until), end: turn.end, speaker: speaker))
        }
        return result
    }

    private static func overlap(_ a: [SpeakerTurn], _ b: [SpeakerTurn]) -> TimeInterval {
        let a = a.sorted { $0.start < $1.start }, b = b.sorted { $0.start < $1.start }
        var total: TimeInterval = 0, i = 0, j = 0
        while i < a.count, j < b.count {
            total += max(0, min(a[i].end, b[j].end) - max(a[i].start, b[j].start))
            if a[i].end < b[j].end { i += 1 } else { j += 1 }
        }
        return total
    }
}
