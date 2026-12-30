import Foundation
import Testing
@testable import TranskribeCore

@Suite struct AudioDeletionTests {
    @Test func deletesEveryRecordingAndKeepsEverythingWritten() throws {
        let store = TranscriptStore(rootDirectory: try Fixtures.temporaryDirectory())
        var transcript = Fixtures.transcript(tracks: [AudioTrack(fileName: "microphone.m4a", source: .microphone),
                                                      AudioTrack(fileName: "system.m4a", source: .system)])
        try store.save(transcript)
        let folder = store.directory(for: transcript)
        let audio = ["microphone.m4a", "system.m4a", "microphone.live.pcm", "microphone.progress.json"]
        for name in audio + ["graph.json"] { try Data(repeating: 1, count: 10).write(to: folder.appendingPathComponent(name)) }
        #expect(store.audioSize(of: transcript) == 40)

        try store.deleteAudio(of: transcript)
        transcript.audioDeletedAt = Date(timeIntervalSince1970: 1_800_000_000)
        try store.save(transcript)

        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == ["graph.json", "transcript.json"])
        #expect(store.audioSize(of: transcript) == 0)
        let loaded = try #require(try store.loadAll().first)
        #expect(!loaded.hasAudio)
        #expect(loaded.segments == transcript.segments)
        #expect(loaded.tracks.count == 2) // still tells the microphone from the call
        #expect(try store.recoverInterruptedRecordings().isEmpty)
    }

    /// Conversations saved before audio could be deleted, with the old quality fields.
    @Test func olderConversationsStillHaveTheirAudio() throws {
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Fixtures.transcript())) as! [String: Any]
        json["quality"] = "best"
        json["upgradeQuality"] = "best"
        let decoded = try JSONDecoder().decode(Transcript.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(decoded.hasAudio)
    }
}
