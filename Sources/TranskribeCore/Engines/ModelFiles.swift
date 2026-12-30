import Foundation

/// The app's own folder of downloaded models.
public enum ModelFiles {
    public static var directory: URL {
        TranscriptStore.supportDirectory.appendingPathComponent("Models", isDirectory: true)
    }

    /// Whisper and Parakeet, which Transkribe used before TinyASR (up to 3 GB).
    static func isRetired(_ name: String) -> Bool {
        ["models", "parakeet-ultra", "Parakeet", "speakerkit.ready"].contains(name) || name.hasPrefix("openai_whisper-")
    }

    /// Deletes models Transkribe no longer uses from `directory`. Anything else there is left alone.
    public static func removeRetired(in directory: URL = ModelFiles.directory) {
        let manager = FileManager.default
        for name in (try? manager.contentsOfDirectory(atPath: directory.path)) ?? [] where isRetired(name) {
            try? manager.removeItem(at: directory.appendingPathComponent(name))
        }
    }
}

/// One download per model at a time, however many engines ask for it.
actor ModelDownloads {
    static let shared = ModelDownloads()
    private var inFlight: [String: Task<URL, Error>] = [:]

    func folder(for key: String, download: @escaping @Sendable () async throws -> URL) async throws -> URL {
        if let task = inFlight[key] { return try await task.value }
        let task = Task { try await download() }
        inFlight[key] = task
        defer { inFlight[key] = nil }
        return try await task.value
    }
}
