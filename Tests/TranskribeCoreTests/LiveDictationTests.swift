import AppKit
import AVFoundation
import Foundation
import Testing
@testable import TranskribeCore

@Suite struct LiveInsertionTests {
    @Test func typesEachSentenceOnce() {
        var insertion = LiveInsertion()
        insertion.hear(LiveTranscript(settled: "One."))
        #expect(insertion.take(canType: true) == "One.")
        insertion.hear(LiveTranscript(settled: "One."))
        #expect(insertion.take(canType: true) == nil)
        insertion.hear(LiveTranscript(settled: "One. Two."))
        #expect(insertion.take(canType: true) == " Two.")
    }

    @Test func holdsTextWhileTheUserIsElsewhere() {
        var insertion = LiveInsertion()
        insertion.hear(LiveTranscript(settled: "One."))
        _ = insertion.take(canType: true)
        insertion.hear(LiveTranscript(settled: "One. Two."))
        #expect(insertion.take(canType: false) == nil)
        #expect(insertion.waiting == "Two.")
        insertion.hear(LiveTranscript(settled: "One. Two. Three."))
        #expect(insertion.take(canType: true) == " Two. Three.")
        #expect(insertion.waiting == "")
    }

    @Test func neverTypesPendingWords() {
        var insertion = LiveInsertion()
        insertion.hear(LiveTranscript(pending: "Maybe"))
        #expect(insertion.take(canType: true) == nil)
        #expect(!insertion.hasTyped)
    }
}

@Suite struct TypedTextTests {
    @Test func chunksFitOneEventAndKeepCharactersWhole() {
        let text = "Şu güzel ğüşiöç İstanbul 👩‍👩‍👧‍👦 cümlesi uzun mu uzun, değil mi?"
        let chunks = TypedText.chunks(text)
        #expect(chunks.allSatisfy { $0.count <= TypedText.unitsPerEvent })
        #expect(chunks.map { String(decoding: $0, as: UTF16.self) }.joined() == text)
        #expect(TypedText.chunks("").isEmpty)
    }

    /// The same events the app posts, handed to a real text view.
    @Test @MainActor func keyEventsProduceTheText() throws {
        let text = "Merhaba, ğüşıöç İğne! Bugün hava çok güzel."
        let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
        for units in TypedText.chunks(text) {
            let event = try #require(CGEvent(keyboardEventSource: CGEventSource(stateID: .privateState), virtualKey: 0, keyDown: true))
            event.flags = []
            event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            view.insertText(try #require(NSEvent(cgEvent: event)?.characters), replacementRange: view.selectedRange())
        }
        #expect(view.string == text)
    }
}

@Suite struct TinyASRFilesTests {
    @Test func downloadsOnlyWhatTheLanguagesNeed() {
        #expect(TinyASRFiles.needed(for: ["tr"]) == [TinyASRFiles.voice, TinyASRFiles.turkish])
        #expect(TinyASRFiles.needed(for: ["en", "ru", "tr"])
            == [TinyASRFiles.voice, TinyASRFiles.detector, TinyASRFiles.english, TinyASRFiles.turkish])
    }

    @Test func knowsWhichLanguagesItCanHear() {
        #expect(TinyASRFiles.languages(for: ["en", "xx", "tr"]) == ["en", "tr"])
        // Nothing chosen yet: the Mac's languages, and English.
        #expect(TinyASRFiles.languages(for: [], preferred: ["tr-TR", "xx-XX", "tr"]) == ["tr", "en"])
    }

    @Test func unpacksGzipAndRefusesDamage() throws {
        // `printf 'merhaba merhaba' | gzip -n`, and the same with a file name in the header.
        let plain = Data("merhaba merhaba".utf8)
        let deflated = try (plain as NSData).decompressedForTest()
        let trailer = Data([0, 0, 0, 0, UInt8(plain.count), 0, 0, 0])
        let header: [UInt8] = [0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 3]
        var named = header
        named[3] = 8
        #expect(TinyASRFiles.gunzip(Data(header) + deflated + trailer) == plain)
        #expect(TinyASRFiles.gunzip(Data(named) + Data("a.tzf\0".utf8) + deflated + trailer) == plain)
        #expect(TinyASRFiles.gunzip(Data("nonsense that is long enough".utf8)) == nil)
        #expect(throws: TinyASRError.damagedDownload("x")) { try TinyASRFiles.unpack(plain, sha256: "0", name: "x") }
    }
}

private extension NSData {
    func decompressedForTest() throws -> Data { try compressed(using: .zlib) as Data }
}

/// Real audio through the real library, in microphone-sized pieces. Downloads about 100 MB once:
///   scripts/build-tinyasr.sh && TRANSKRIBE_LIVE_DICTATION=1 swift test --filter LiveDictationEngineTests
@Suite(.enabled(if: ProcessInfo.processInfo.environment["TRANSKRIBE_LIVE_DICTATION"] != nil), .serialized)
struct LiveDictationEngineTests {
    private static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private static let engine = TinyASREngine(modelsDirectory: root.appendingPathComponent("build/test-models"),
                                              libraryURL: root.appendingPathComponent("build/tinyasr/libtinyasr.dylib"))

    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [LiveTranscript] = []
        func add(_ transcript: LiveTranscript) { lock.withLock { entries.append(transcript) } }
        var all: [LiveTranscript] { lock.withLock { entries } }
    }

    private func spoken(_ text: String, voice: String) async throws -> [Float] {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: file) }
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-v", voice, "--data-format=LEF32@16000", "-o", file.path, text]
        try say.run()
        say.waitUntilExit()
        let audio = try AVAudioFileSamples.read(file)
        return audio + [Float](repeating: 0, count: 8_000)
    }

    @Test(arguments: [
        ("Yelda", "Merhaba, bugün hava çok güzel. [[slnc 1200]] Yarın akşam arkadaşlarımla sinemaya gideceğim.", ["hava", "sinemaya"]),
        ("Samantha", "The weather is very nice today. [[slnc 1200]] Tomorrow evening I will go to the cinema with my friends.", ["weather", "cinema"]),
        ("Alice", "Oggi il tempo è molto bello. [[slnc 1200]] Domani sera vado al cinema con i miei amici.", ["tempo", "cinema"]),
    ])
    func wordsArriveWhileTalking(voice: String, text: String, expected: [String]) async throws {
        let kit = try await Self.engine.prepare(languages: ["en", "it", "tr"])
        let samples = try await spoken(text, voice: voice)
        let log = Log()
        let dictation = LiveDictation { log.add($0) }
        // Audio before the models are ready must not be lost.
        dictation.append(Array(samples.prefix(4_800)))
        dictation.attach(kit)
        var settledAt: Double?, shownAt: Double?
        // At the pace of a real microphone.
        for start in stride(from: 4_800, to: samples.count, by: 1_600) {
            dictation.append(Array(samples[start..<min(start + 1_600, samples.count)]))
            try await Task.sleep(for: .milliseconds(100))
            let seconds = Double(start) / 16_000
            if shownAt == nil, log.all.contains(where: { !$0.pending.isEmpty }) { shownAt = seconds }
            if settledAt == nil, log.all.contains(where: { !$0.settled.isEmpty }) { settledAt = seconds }
        }
        let began = Date()
        let final = try await dictation.finish()
        print("LIVE \(voice): \(final.settled) | shown at \(shownAt ?? -1) s, settled at \(settledAt ?? -1) s of \(Double(samples.count) / 16_000) s, finish \(Date().timeIntervalSince(began)) s")
        for word in expected { #expect(final.settled.lowercased().contains(word)) }
        #expect(final.pending.isEmpty)
        #expect(shownAt != nil)
        #expect(settledAt != nil, "the first sentence should settle before the end")
        // Settled text only ever grows.
        for (earlier, later) in zip(log.all, log.all.dropFirst()) { #expect(later.settled.hasPrefix(earlier.settled)) }
    }

    @Test func silenceIsNothing() async throws {
        let dictation = LiveDictation { _ in }
        dictation.attach(try await Self.engine.prepare(languages: ["en", "it", "tr"]))
        dictation.append([Float](repeating: 0, count: 48_000))
        #expect(try await dictation.finish().settled.isEmpty)
    }

    @Test func aMissingLibrarySaysSo() async {
        let engine = TinyASREngine(modelsDirectory: Self.root.appendingPathComponent("build/test-models"), libraryURL: URL(fileURLWithPath: "/nope.dylib"))
        await #expect(throws: TinyASRError.missingLibrary) { try await engine.prepare(languages: ["tr"]) }
    }
}

private enum AVAudioFileSamples {
    static func read(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: buffer)
        return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
    }
}
