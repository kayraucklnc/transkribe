import Foundation

/// Transcribes stretches again where the audio has speech but no text came out, so a sentence the
/// recognizer skipped isn't lost.
enum GapFiller {
    /// Returns only what was found, in the time of `samples`.
    static func fill(_ segments: [RawSegment], samples: [Float], language: String?, engine: any SpeechEngine) async throws -> [RawSegment] {
        let rate = AudioDecoder.sampleRate
        // Nearby holes are redone together, so a stretch the recognizer dropped gets its context back.
        let gaps = GapFinder.retrySpans(GapFinder.uncovered(speech: GapFinder.speechRegions(in: samples), segments: segments))
        // Enough tries for the whole window: a 10-minute window of a file has holes near its end too.
        let tries = max(8, Int(Double(samples.count) / rate / 20))
        var found: [RawSegment] = []
        for gap in gaps.prefix(tries) {
            try Task.checkCancellation()
            let start = max(0, gap.lowerBound - 0.3), end = min(Double(samples.count) / rate, gap.upperBound + 0.3)
            let clip = Array(samples[Int(start * rate)..<min(samples.count, Int(end * rate))])
            // In the window's language: a few seconds alone are easily taken for another one.
            guard let redo = try? await engine.transcribe(samples: clip, language: language, onSegments: { _ in }) else { continue }
            found += GapFinder.cleaned(redo.segments, duration: end - start)
                .map { TrackTranscriber.shift($0, by: start) }
                .filter { $0.text.split(whereSeparator: \.isWhitespace).count >= 2 }
                .filter { candidate in !(segments + found).contains { $0.start < candidate.end && candidate.start < $0.end } }
        }
        return found
    }
}
