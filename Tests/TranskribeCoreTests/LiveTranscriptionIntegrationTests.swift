import Foundation
import Testing
@testable import TranskribeCore

/// Real-model checks for batched transcription. Opt-in like the other integration tests.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["TRANSKRIBE_INTEGRATION"] == "1"), .serialized)
struct LiveTranscriptionIntegrationTests {
    /// Distinct sentences, each with one keyword that should appear exactly once in the result.
    static let lines: [(keyword: String, sentence: String)] = [
        ("apples", "We picked fresh apples at the farm on Saturday morning."),
        ("bicycle", "My brother finally repaired his old bicycle last week."),
        ("candles", "The restaurant lit tall candles on every single table."),
        ("dolphins", "Off the coast we watched a group of dolphins jumping."),
        ("elevator", "The elevator in our office broke down again today."),
        ("forest", "They built a small cabin at the edge of the forest."),
        ("guitar", "She practices the guitar for an hour every evening."),
        ("harbor", "Fishing boats were returning to the harbor at sunset."),
        ("island", "Next summer we want to rent a house on a quiet island."),
        ("jacket", "Don't forget your warm jacket, it will be cold tonight."),
        ("kettle", "Put the kettle on and we can talk about the budget."),
        ("lantern", "Grandpa still keeps an old oil lantern in the garage."),
        ("mountain", "The hike to the top of the mountain took six hours."),
        ("notebook", "I wrote every idea from the meeting in my notebook."),
        ("oranges", "The market sells the sweetest oranges in the city."),
        ("piano", "Their daughter played the piano at the school concert."),
        ("river", "A narrow wooden bridge crosses the river near town."),
        ("satellite", "The new weather satellite launches early next month."),
        ("tomatoes", "We grow tomatoes and peppers on the small balcony."),
        ("umbrella", "Someone left a bright yellow umbrella on the train."),
    ]

    /// About 90 seconds of speech from two alternating voices.
    private func speech() async throws -> [Float] {
        var samples: [Float] = []
        for (index, line) in Self.lines.enumerated() {
            let url = try Fixtures.temporaryDirectory().appendingPathComponent("s\(index).aiff")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            process.arguments = ["-v", index.isMultiple(of: 2) ? "Samantha" : "Daniel", "-o", url.path, line.sentence]
            try process.run()
            process.waitUntilExit()
            samples += try await AudioDecoder.decode(url: url)
            samples += [Float](repeating: 0, count: 6_000)
        }
        return samples
    }

    private func occurrences(in segments: [RawSegment]) -> [String: Int] {
        let text = TranscriptSearch.normalize(segments.map(\.text).joined(separator: " "))
        return Dictionary(uniqueKeysWithValues: Self.lines.map { line in
            (line.keyword, text.components(separatedBy: line.keyword).count - 1)
        })
    }

    /// Plays `samples` into a live recording at `speed` times real time and follows it.
    private func follow(_ samples: [Float], speed: Double = 1, voices: Bool = true)
        async throws -> (result: TrackTranscriber.Result, updates: [(at: TimeInterval, progress: LiveTrackProgress)]) {
        let url = try Fixtures.temporaryDirectory().appendingPathComponent("live.pcm")
        let writer = try PCMStore.Writer(url: url)
        let source = LiveAudioSource(url: url)
        let fed = Counter()
        // The models are ready before people start talking, as in the app.
        try await TranscriptionIntegrationTests.engine.prepare { _ in }
        let feeder = Task {
            let piece = 1_600, began = Date()
            for start in stride(from: 0, to: samples.count, by: piece) {
                try writer.append(Array(samples[start..<min(samples.count, start + piece)]))
                fed.set(Double(start + piece) / 16_000)
                let due = began.addingTimeInterval(Double(start + piece) / 16_000 / speed)
                if due.timeIntervalSinceNow > 0 { try await Task.sleep(for: .seconds(due.timeIntervalSinceNow)) }
            }
            source.markComplete()
        }
        let transcriber = LiveTrackTranscriber(source: source, engine: TranscriptionIntegrationTests.engine,
                                               diarizer: TranscriptionIntegrationTests.diarizer, voices: voices ? VoiceprintEngine() : nil)
        let log = UpdateLog()
        let result = try await transcriber.run { log.add(fed.value, $0) }
        try await feeder.value
        return (result, log.all)
    }

    /// How long after a word was said it first showed up, at the 50th and 90th percentile.
    private func delays(_ updates: [(at: TimeInterval, progress: LiveTrackProgress)]) -> (median: Double, p90: Double) {
        var reached = 0.0
        var delays: [Double] = []
        for update in updates {
            for word in (update.progress.committed + update.progress.pending).flatMap(\.words) where word.end > reached + 0.01 {
                delays.append(max(0, update.at - word.end))
                reached = word.end
            }
        }
        delays.sort()
        return delays.isEmpty ? (0, 0) : (delays[delays.count / 2], delays[delays.count * 9 / 10])
    }

    @Test func everySentenceOnceWhileCatchingUp() async throws {
        let (result, updates) = try await follow(try await speech(), speed: 8)
        let counts = occurrences(in: result.segments)
        print("LIVE COUNTS", counts.filter { $0.value != 1 }, "updates", updates.count)
        #expect(counts.values.allSatisfy { $0 == 1 }, "every sentence exactly once: \(counts.filter { $0.value != 1 })")
        #expect(zip(result.segments, result.segments.dropFirst()).allSatisfy { $0.start <= $1.start })
        #expect(Set(result.turns.map(\.speaker)).count == 2)
        for (earlier, later) in zip(updates, updates.dropFirst()) {
            #expect(later.progress.committed.count >= earlier.progress.committed.count, "settled text never goes away")
        }
    }

    /// Three people around one microphone, in three languages, at the speed people talk.
    @Test func aRoomFullOfPeopleInRealTime() async throws {
        let lines: [(speaker: String, text: String)] = [
            ("Yelda", "Merhaba arkadaşlar, bugün yeni projeyi konuşacağız. Önce takvime bakalım."),
            ("Daniel", "Good morning everyone. The mobile release is planned for the second week of March."),
            ("Yelda", "Tamam, peki tasarım ne zaman hazır olur? Müşteri bizden cevap bekliyor."),
            ("Alice", "Buongiorno a tutti. Il nuovo progetto è quasi pronto e domani lo presentiamo al cliente."),
            ("Daniel", "Great, then we can start testing on Monday and send the report on Friday."),
            ("Alice", "Perfetto, allora ci vediamo lunedì mattina. Io preparo i documenti per la riunione."),
            ("Yelda", "Harika, o zaman pazartesi günü tekrar görüşelim. Herkese teşekkür ederim."),
        ]
        var samples: [Float] = []
        var spans: [(speaker: String, start: Double, end: Double)] = []
        for line in lines {
            let url = try Fixtures.temporaryDirectory().appendingPathComponent("line.aiff")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            process.arguments = ["-v", line.speaker, "-o", url.path, line.text]
            try process.run()
            process.waitUntilExit()
            let start = Double(samples.count) / 16_000
            samples += try await AudioDecoder.decode(url: url)
            spans.append((line.speaker, start, Double(samples.count) / 16_000))
            samples += [Float](repeating: 0, count: 9_600)
        }
        let (result, updates) = try await follow(samples)
        let labeled = SpeakerAssigner.assign(result.segments, turns: result.turns)
        for segment in labeled { print(String(format: "ROOM %5.1f–%5.1f [%d] %@", segment.start, segment.end, segment.speaker ?? -1, segment.text)) }
        let delay = delays(updates)
        print(String(format: "ROOM word delay: median %.2f s, 90%% %.2f s, %d updates", delay.median, delay.p90, updates.count))
        #expect(delay.median < 1.5)
        let text = TranscriptSearch.normalize(result.segments.map(\.text).joined(separator: " "))
        for word in ["takvime", "mobile release", "musteri", "progetto", "testing", "goruselim"] { #expect(text.contains(word), "\(word)") }
        // Each voice keeps one number, and nobody shares it.
        var numbers: [String: Set<Int>] = [:]
        for segment in labeled {
            let middle = (segment.start + segment.end) / 2
            guard let span = spans.first(where: { $0.start <= middle && middle <= $0.end + 0.3 }), let speaker = segment.speaker else { continue }
            numbers[span.speaker, default: []].insert(speaker)
        }
        #expect(numbers.values.allSatisfy { $0.count == 1 }, "\(numbers)")
        #expect(Set(numbers.values.flatMap { $0 }).count == 3, "\(numbers)")
    }

    /// Prints what the live pipeline makes of any audio file:
    /// TRANSKRIBE_INTEGRATION=1 TRANSKRIBE_LIVE_FILE=call.wav swift test --filter followsAFile
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TRANSKRIBE_LIVE_FILE"] != nil))
    func followsAFile() async throws {
        let samples = try await AudioDecoder.decode(url: URL(fileURLWithPath: ProcessInfo.processInfo.environment["TRANSKRIBE_LIVE_FILE"]!))
        let speed = Double(ProcessInfo.processInfo.environment["TRANSKRIBE_LIVE_SPEED"] ?? "1") ?? 1
        let (result, updates) = try await follow(samples, speed: speed)
        for segment in SpeakerAssigner.assign(result.segments, turns: result.turns) {
            print(String(format: "FILE\t%.2f\t%.2f\t%d\t%@", segment.start, segment.end, segment.speaker ?? -1, segment.text))
        }
        let delay = delays(updates)
        print(String(format: "FILE word delay: median %.2f s, 90%% %.2f s", delay.median, delay.p90))
    }

    @Test func longFilesAreProcessedInWindows() async throws {
        let samples = try await speech()
        let url = try Fixtures.temporaryDirectory().appendingPathComponent("long.pcm")
        try PCMStore.Writer(url: url).append(samples)
        let source = LiveAudioSource(url: url)
        source.markComplete()

        let small = WindowPlanner(minimumWindow: 30, maximumWindow: 40, tailGuard: 5)
        let transcriber = TrackTranscriber(source: source, engine: TranscriptionIntegrationTests.engine,
                                           diarization: nil, planner: small)
        let result = try await transcriber.run { _ in }
        let counts = occurrences(in: result.segments)
        #expect(counts.values.allSatisfy { $0 == 1 }, "\(counts.filter { $0.value != 1 })")
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: TimeInterval = 0
    var value: TimeInterval { lock.withLock { stored } }
    func set(_ new: TimeInterval) { lock.withLock { stored = new } }
}

private final class UpdateLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(at: TimeInterval, progress: LiveTrackProgress)] = []
    func add(_ at: TimeInterval, _ progress: LiveTrackProgress) { lock.withLock { entries.append((at, progress)) } }
    var all: [(at: TimeInterval, progress: LiveTrackProgress)] { lock.withLock { entries } }
}
