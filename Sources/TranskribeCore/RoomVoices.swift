import Foundation

/// Tells apart the people around one microphone by how they sound, and nothing else.
///
/// The speaker model (`DiarizationEngine`) can hear two people sharing a laptop mic as one long
/// turn, and regrouping its turns can't undo that. So the voice is sampled every 0.75 s: where what
/// was said before and after a moment sounds different, someone else started talking. The stretches
/// between those moments are grouped by voice, and every sample then goes to the voice it's closest to.
///
/// Voices through one microphone share its sound and the room's, so they are more alike than
/// voices on a call; stretches are compared as averages of several samples, which keeps the
/// difference clear. Measured on two people at one MacBook: 0.9 for the same person, also in
/// another recording, and 0.36 to 0.54 for the two of them.
public enum RoomVoices {
    public static let windowLength: TimeInterval = 1.5
    public static let hop: TimeInterval = 0.75

    /// One look at the voice.
    public struct Sample: Sendable {
        public var start: TimeInterval
        /// Normalized.
        public var voiceprint: [Float]

        public init(start: TimeInterval, voiceprint: [Float]) {
            self.start = start
            self.voiceprint = voiceprint
        }

        var center: TimeInterval { start + RoomVoices.windowLength / 2 }
    }

    /// Below this, the voice before and after a moment is a different one.
    static let changeSimilarity: Float = 0.6
    /// Voices at least this alike are one person, given plenty of speech.
    static let samePerson: Float = 0.68

    /// The same for averages of only `a` and `b` samples, which are still noisy and look less alike
    /// than the voices are. Two samples of one person match at about 0.48.
    static func threshold(_ a: Int, _ b: Int) -> Float {
        func clarity(_ count: Int) -> Float {
            let independent = max(1, Float(count) / 1.5) // neighbors overlap by half
            return (0.48 / (0.48 + 0.52 / independent)).squareRoot()
        }
        return samePerson * clarity(a) * clarity(b)
    }

    /// What changing voice between two neighboring samples costs, against how alike they are (0…1).
    static let switchCost: Float = 0.3
    /// Samples on each side of a moment that are compared.
    static let side = 3

    /// The voice (0, 1, 2…) of each sample. With `count`, that many voices, if there are enough samples.
    public static func voices(of samples: [Sample], count: Int? = nil) -> [Int] {
        guard !samples.isEmpty else { return [] }
        let stretches = stretches(of: samples)
        // The first and last sample of a stretch often hold a bit of the other person.
        let cores = stretches.map { $0.count >= 4 ? $0.dropFirst().dropLast() : $0 }
        let groups = group(cores.map { sum(samples, $0) }, sizes: cores.map(\.count), count: count)
        let sizes = groups.map { $0.reduce(0) { $0 + stretches[$1].count } }
        // A cough or a laugh isn't a person. In a long recording it takes a bit more to count as one.
        let minimum = count == nil ? min(10, max(4, samples.count / 50)) : 1
        var kept = groups.indices.filter { sizes[$0] >= minimum }
        if kept.isEmpty { kept = [sizes.indices.max { sizes[$0] < sizes[$1] }!] }
        let people = kept.map { index in
            Voiceprint.normalized(groups[index].reduce([Float](repeating: 0, count: samples[0].voiceprint.count)) {
                add($0, sum(samples, cores[$1]))
            })
        }
        return VoiceSeparator.path(evidence: samples.map { sample in people.map { Voiceprint.similarity(sample.voiceprint, $0) } },
                                   switchCost: { _ in switchCost })
    }

    /// Who spoke when, numbered 1, 2, 3… by first appearance. `quietest` finds the best moment to
    /// cut between two times: people change over in a pause.
    public static func turns(of samples: [Sample], count: Int? = nil,
                             quietest: (TimeInterval, TimeInterval) -> TimeInterval) -> [SpeakerTurn] {
        let voices = voices(of: samples, count: count)
        var turns: [SpeakerTurn] = []
        for (sample, voice) in zip(samples, voices) {
            let end = sample.start + windowLength
            guard let last = turns.last, sample.start <= last.end + 0.01 else {
                turns.append(SpeakerTurn(start: sample.start, end: end, speaker: voice))
                continue
            }
            if last.speaker == voice {
                turns[turns.count - 1].end = end
            } else {
                // Between the middles of the two samples, give or take.
                let middle = sample.center - hop / 2
                let cut = min(end, max(last.start, quietest(middle - 0.45, middle + 0.45)))
                turns[turns.count - 1].end = cut
                turns.append(SpeakerTurn(start: cut, end: end, speaker: voice))
            }
        }
        return DiarizationEngine.renumbered(turns.filter { $0.end > $0.start })
    }

    // MARK: - Helpers

    /// Runs of samples between changes of voice.
    static func stretches(of samples: [Sample]) -> [Range<Int>] {
        var similarity = [Float](repeating: 1, count: samples.count)
        for index in samples.indices.dropFirst() {
            // Windows overlap: the one straddling this moment belongs to neither side.
            let before = (max(0, index - side - 1)..<index)
                .filter { samples[$0].start + windowLength <= samples[index].start + 0.8 }.suffix(side)
            let after = index..<min(samples.count, index + side)
            guard let first = before.first, let last = before.last else { continue }
            similarity[index] = Voiceprint.similarity(Voiceprint.normalized(sum(samples, first..<(last + 1))),
                                                      Voiceprint.normalized(sum(samples, after)))
        }
        var cuts = [0]
        for index in samples.indices.dropFirst() where similarity[index] < changeSimilarity {
            let near = similarity[max(1, index - 2)..<min(samples.count, index + 3)]
            if similarity[index] == near.min() { cuts.append(index) }
        }
        return zip(cuts, cuts.dropFirst() + [samples.count]).map { $0..<$1 }
    }

    /// Joins the two most alike groups until none are alike enough, or `count` are left.
    /// Returns the members of each group.
    static func group(_ sums: [[Float]], sizes: [Int], count: Int?) -> [[Int]] {
        var members = sums.indices.map { [$0] }
        var sums = sums, sizes = sizes
        var directions = sums.map(Voiceprint.normalized)
        var active = Array(sums.indices)
        let n = sums.count
        var alike = [Float](repeating: -1, count: n * n)
        for (position, a) in active.enumerated() {
            for b in active[(position + 1)...] { alike[a * n + b] = Voiceprint.similarity(directions[a], directions[b]) }
        }
        while active.count > max(1, count ?? 1) {
            // How far each pair is above what one person would need.
            var best: (a: Int, b: Int, margin: Float) = (0, 0, -.infinity)
            for (position, a) in active.enumerated() {
                for b in active[(position + 1)...] {
                    let margin = alike[a * n + b] - threshold(sizes[a], sizes[b])
                    if margin > best.margin { best = (a, b, margin) }
                }
            }
            if count == nil, best.margin < 0 { break }
            members[best.a] += members[best.b]
            sums[best.a] = add(sums[best.a], sums[best.b])
            sizes[best.a] += sizes[best.b]
            directions[best.a] = Voiceprint.normalized(sums[best.a])
            active.removeAll { $0 == best.b }
            for other in active where other != best.a {
                alike[min(best.a, other) * n + max(best.a, other)] = Voiceprint.similarity(directions[best.a], directions[other])
            }
        }
        return active.map { members[$0] }
    }

    private static func sum(_ samples: [Sample], _ range: Range<Int>) -> [Float] {
        range.dropFirst().reduce(samples[range.lowerBound].voiceprint) { add($0, samples[$1].voiceprint) }
    }

    private static func add(_ a: [Float], _ b: [Float]) -> [Float] { zip(a, b).map(+) }
}

/// Listens to one track for `RoomVoices`, a piece at a time, so a running recording is never
/// listened to twice.
public final class RoomListener: @unchecked Sendable {
    private let engine: VoiceprintEngine
    // Used from one task at a time.
    private var samples: [(sample: RoomVoices.Sample, loudness: Float)] = []
    /// Loudness of every 20 ms, to find pauses.
    private var envelope: [Float] = []
    private var tail: [Float] = []
    private var tailStart = 0

    private static let rate = PCMStore.sampleRate
    private static let frame = Int(rate * 0.02)

    public init(engine: VoiceprintEngine) { self.engine = engine }

    /// The next audio, right after what came before.
    public func append(_ audio: [Float]) async throws {
        tail += audio
        let window = Int(RoomVoices.windowLength * Self.rate), hop = Int(RoomVoices.hop * Self.rate)
        var used = 0
        while tail.count - used >= window {
            try Task.checkCancellation()
            let clip = Array(tail[used..<(used + window)])
            if let print = try await engine.voiceprint(of: clip) {
                samples.append((RoomVoices.Sample(start: Double(tailStart + used) / Self.rate, voiceprint: Voiceprint.normalized(print)),
                                Self.loudness(clip[...])))
            }
            for start in stride(from: used, to: used + hop, by: Self.frame) {
                envelope.append(Self.loudness(tail[start..<(start + Self.frame)]))
            }
            used += hop
        }
        tail.removeFirst(used)
        tailStart += used
    }

    /// Who spoke when, so far. `speech` is when the speaker model heard anyone.
    public func turns(speech: [SpeakerTurn], count: Int? = nil) -> [SpeakerTurn] {
        let spoken = speech.sorted { $0.start < $1.start }
        let floor = envelope.sorted().dropFirst(envelope.count / 10).first ?? 0
        let voiced = samples.filter { entry in
            let start = entry.sample.start, end = start + RoomVoices.windowLength
            // Overlapping turns count once.
            var covered = 0.0, reached = start
            for turn in spoken where turn.end > reached && turn.start < end {
                covered += min(end, turn.end) - max(reached, turn.start)
                reached = min(end, turn.end)
            }
            return covered >= RoomVoices.windowLength * 0.6 || entry.loudness > max(0.02, floor * 6)
        }.map(\.sample)
        return RoomVoices.turns(of: voiced, count: count) { from, to in
            let first = max(0, Int(from / 0.02)), last = min(self.envelope.count - 1, Int(to / 0.02))
            guard last - first > 10 else { return (from + to) / 2 }
            // The quietest 100 ms.
            let best = (first...(last - 5)).min { self.envelope[$0..<($0 + 5)].reduce(0, +) < self.envelope[$1..<($1 + 5)].reduce(0, +) }!
            return (Double(best) + 2.5) * 0.02
        }
    }

    private static func loudness(_ audio: ArraySlice<Float>) -> Float {
        (audio.reduce(0) { $0 + $1 * $1 } / Float(max(1, audio.count))).squareRoot()
    }
}
