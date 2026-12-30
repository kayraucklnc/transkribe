import Foundation
import Testing
@testable import TranskribeCore

@Suite struct TranscriptionSettingsTests {
    @Test func settingsRoundTripAndDefaults() throws {
        let defaults = Fixtures.temporaryDefaults()
        #expect(TranscriptionSettings.load(from: defaults) == .default)
        var settings = TranscriptionSettings.default
        settings.languages = ["tr", "it"]
        settings.vocabulary = ["Flying Papers"]
        settings.completedOnboarding = true
        settings.save(to: defaults)
        #expect(TranscriptionSettings.load(from: defaults) == settings)
    }

    /// Settings saved when Transkribe still had Whisper and its qualities.
    @Test func olderSettingsStillLoad() throws {
        let json = #"{"languages":["en","it","tr"],"quality":"best","enhanceWhenIdle":true,"vocabulary":["Kayra"],"completedOnboarding":true}"#
        let settings = try JSONDecoder().decode(TranscriptionSettings.self, from: Data(json.utf8))
        #expect(settings.languages == ["en", "it", "tr"])
        #expect(settings.vocabulary == ["Kayra"])
        #expect(settings.completedOnboarding)
    }

    @Test func everyLanguageOfferedHasAModel() {
        for option in LanguageOption.all { #expect(TinyASRFiles.model(for: option.code) != nil, "\(option.english)") }
    }
}

@Suite struct LanguageWeightsTests {
    @Test func mostSpokenTextWins() {
        #expect(LanguageWeights.dominant(["en": 40, "tr": 2_400]) == "tr")
        #expect(LanguageWeights.dominant(["en": 5, "tr": 5]) == "en")
        #expect(LanguageWeights.dominant(["en": 0]) == nil)
        #expect(LanguageWeights.merge(["tr": 10], ["tr": 5, "en": 3]) == ["tr": 15, "en": 3])
    }
}

@Suite struct GapFinderTests {
    @Test func findsSpeechThatProducedNoText() {
        // Speech 0–4 s (covered) and 6–9 s (no text).
        let speech = [0.0..<4.0, 6.0..<9.0]
        let segments = [RawSegment(start: 0.2, end: 3.8, text: "Merhaba")]
        #expect(GapFinder.uncovered(speech: speech, segments: segments) == [6.0..<9.0])
    }

    @Test func ignoresShortBlips() {
        #expect(GapFinder.uncovered(speech: [0.0..<0.6], segments: []).isEmpty)
    }

    @Test func partlyCoveredSpeechKeepsTheUncoveredPart() {
        let gaps = GapFinder.uncovered(speech: [0.0..<10.0], segments: [RawSegment(start: 0, end: 4, text: "a")])
        #expect(gaps.count == 1)
        #expect(abs((gaps.first?.lowerBound ?? 0) - 4) < 0.2) // a small margin around each line
        #expect(gaps.first?.upperBound == 10)
    }

    @Test func energyDetectorFindsLoudStretches() {
        let rate = 16_000
        var samples = [Float](repeating: 0.001, count: rate * 6)
        for index in (rate * 2)..<(rate * 4) { samples[index] = sin(Float(index) * 0.07) * 0.3 }
        let regions = GapFinder.speechRegions(in: samples)
        #expect(regions.count == 1)
        #expect(abs(regions[0].lowerBound - 2) < 0.15)
        #expect(abs(regions[0].upperBound - 4) < 0.15)
    }
}

@Suite struct VocabularyCorrectorTests {
    let vocabulary = ["Flying Papers", "Kayra", "apostil", "bordrosu"]

    @Test func fixesNearMisses() {
        #expect(VocabularyCorrector.correct("Flaying Papers ile ilgili arıyorum", vocabulary: vocabulary) == "Flying Papers ile ilgili arıyorum")
        #expect(VocabularyCorrector.correct("Bu bir maaş podrosu.", vocabulary: vocabulary) == "Bu bir maaş bordrosu.")
        #expect(VocabularyCorrector.correct("Benim isim Kayra.", vocabulary: vocabulary) == "Benim isim Kayra.")
    }

    @Test func leavesUnrelatedWordsAlone() {
        let text = "Kaydet ve paylaş, apartman ve bordro"
        #expect(VocabularyCorrector.correct(text, vocabulary: vocabulary) == text)
    }

    @Test func correctsWordTimingsToo() {
        let words = [Word(start: 0, end: 1, text: " maaş"), Word(start: 1, end: 2, text: " podrosu.")]
        #expect(VocabularyCorrector.correct(words: words, vocabulary: vocabulary).map(\.text) == [" maaş", " bordrosu."])
    }
}

@Suite struct TinyASRWordsTests {
    private func word(_ text: String, _ start: Double, _ end: Double, join: Bool? = nil) -> TinyASRWords.Word {
        .init(text: text, start: start, end: end, join: join)
    }

    @Test func wordsBecomeSentencesOnTheRecordingsClock() {
        let segments = TinyASRWords.segments([word("Buongiorno", 0, 0.5), word("a", 0.6, 0.7), word("tutti.", 0.7, 1.1),
                                              word("Domani", 1.3, 1.9), word("forse", 3.2, 3.6)], offset: 60, vocabulary: [])
        #expect(segments.map(\.text) == ["Buongiorno a tutti.", "Domani", "forse"]) // sentence end, then a long pause
        #expect(segments[0].words.map(\.text) == [" Buongiorno", " a", " tutti."])
        #expect(segments.map(\.start) == [60, 61.3, 63.2])
        #expect(segments[0].end == 61.1)
    }

    @Test func languagesWithoutSpacesStayTogether() {
        let segments = TinyASRWords.segments([word("你", 0, 0.2), word("好", 0.2, 0.4, join: true), word("。", 0.4, 0.4, join: true)],
                                             offset: 0, vocabulary: [])
        #expect(segments.map(\.text) == ["你好。"])
        let paragraph = ParagraphBuilder.paragraphs(from: segments.map { Segment(start: $0.start, end: $0.end, text: $0.text, words: $0.words) })
        #expect(paragraph.first?.words.map(\.text).joined() == " 你好。")
    }

    @Test func fixesTheUsersOwnNames() {
        let segments = TinyASRWords.segments([word("Merhaba", 0, 0.5), word("Kayrah.", 0.5, 1)], offset: 0, vocabulary: ["Kayra"])
        #expect(segments.first?.text == "Merhaba Kayra.")
        #expect(segments.first?.words.last?.text == " Kayra.")
    }
}
