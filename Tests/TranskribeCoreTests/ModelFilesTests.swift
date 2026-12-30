import Foundation
import Testing
@testable import TranskribeCore

@Suite struct ModelFilesTests {
    @Test func onlyWhisperAndParakeetAreRemoved() throws {
        let models = try Fixtures.temporaryDirectory()
        let retired = ["models/argmaxinc/whisperkit-coreml/turbo", "parakeet-ultra", "openai_whisper-large-v3.ready"]
        let kept = ["TinyASR/c2e03f2", "FluidAudio/speaker", "speaker-diarization"]
        for name in retired + kept {
            try FileManager.default.createDirectory(at: models.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        ModelFiles.removeRetired(in: models)
        for name in retired { #expect(!FileManager.default.fileExists(atPath: models.appendingPathComponent(name).path)) }
        for name in kept { #expect(FileManager.default.fileExists(atPath: models.appendingPathComponent(name).path)) }
    }

    @Test func aMissingFolderIsFine() {
        ModelFiles.removeRetired(in: URL(fileURLWithPath: "/nonexistent/\(UUID().uuidString)"))
    }
}
