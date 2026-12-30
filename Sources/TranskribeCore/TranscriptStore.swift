import Foundation

/// Persists each transcript in its own folder: `<root>/<id>/transcript.json` plus its audio tracks.
public struct TranscriptStore: Sendable {
    public let rootDirectory: URL
    private static let fileName = "transcript.json"

    public init(rootDirectory: URL) {
        self.rootDirectory = rootDirectory
    }

    /// Where the app keeps its data. Set `TRANSKRIBE_HOME` to use another folder (demos, testing).
    public static var supportDirectory: URL {
        if let custom = ProcessInfo.processInfo.environment["TRANSKRIBE_HOME"], !custom.isEmpty {
            return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("Transkribe", isDirectory: true)
    }

    public static var defaultRoot: URL {
        supportDirectory.appendingPathComponent("Library", isDirectory: true)
    }

    public func directory(for transcript: Transcript) -> URL {
        rootDirectory.appendingPathComponent(transcript.id.uuidString, isDirectory: true)
    }

    public func audioURL(for transcript: Transcript, track: AudioTrack) -> URL {
        directory(for: transcript).appendingPathComponent(track.fileName)
    }

    /// Creates the transcript's folder and returns it so callers can write audio into it.
    @discardableResult
    public func prepareDirectory(for transcript: Transcript) throws -> URL {
        let directory = directory(for: transcript)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    public func save(_ transcript: Transcript) throws {
        let directory = try prepareDirectory(for: transcript)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(transcript).write(to: directory.appendingPathComponent(Self.fileName), options: .atomic)
    }

    /// Loads every readable transcript, newest first. Unreadable folders are skipped.
    /// Anything that was mid-transcription when the app quit comes back as `.pending`.
    public func loadAll() throws -> [Transcript] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: rootDirectory.path) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        return try fm.contentsOfDirectory(at: rootDirectory, includingPropertiesForKeys: nil)
            .compactMap { folder -> Transcript? in
                let file = folder.appendingPathComponent(Self.fileName)
                guard let data = try? Data(contentsOf: file),
                      var transcript = try? decoder.decode(Transcript.self, from: data) else { return nil }
                if transcript.status == .transcribing { transcript.status = .pending }
                return transcript
            }
            .sorted { $0.createdAt > $1.createdAt }
    }

    /// Recordings interrupted by a quit or crash leave audio without a `transcript.json`.
    /// Turns those folders back into pending transcripts so nothing is lost.
    public func recoverInterruptedRecordings() throws -> [Transcript] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: rootDirectory.path) else { return [] }
        let candidates: [(file: String, source: TrackSource)] = [
            (RecordingSession.microphoneFile, .microphone),
            (RecordingSession.systemFile, .system),
        ]
        var recovered: [Transcript] = []
        for folder in try fm.contentsOfDirectory(at: rootDirectory, includingPropertiesForKeys: [.creationDateKey]) {
            guard let id = UUID(uuidString: folder.lastPathComponent),
                  !fm.fileExists(atPath: folder.appendingPathComponent(Self.fileName).path) else { continue }
            let tracks = candidates
                .filter { fm.fileExists(atPath: folder.appendingPathComponent($0.file).path) }
                .map { AudioTrack(fileName: $0.file, source: $0.source) }
            guard !tracks.isEmpty else { continue }
            let created = (try? folder.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
            let transcript = Transcript(id: id, title: TitleGenerator.recordingTitle(at: created), createdAt: created, tracks: tracks)
            try save(transcript)
            recovered.append(transcript)
        }
        return recovered
    }

    // MARK: - Checkpoints

    private func checkpointURL(for transcript: Transcript, track: AudioTrack) -> URL {
        directory(for: transcript).appendingPathComponent((track.fileName as NSString).deletingPathExtension + ".progress.json")
    }

    /// Saves how far a long transcription got, so it can resume after a quit or crash.
    public func saveCheckpoint(_ checkpoint: TrackCheckpoint, for transcript: Transcript, track: AudioTrack) throws {
        try JSONEncoder().encode(checkpoint).write(to: checkpointURL(for: transcript, track: track), options: .atomic)
    }

    public func loadCheckpoint(for transcript: Transcript, track: AudioTrack) -> TrackCheckpoint? {
        guard let data = try? Data(contentsOf: checkpointURL(for: transcript, track: track)) else { return nil }
        return try? JSONDecoder().decode(TrackCheckpoint.self, from: data)
    }

    /// Removes checkpoints and live recording copies once a transcript is finished.
    public func clearCheckpoints(for transcript: Transcript) {
        let fm = FileManager.default
        let folder = directory(for: transcript)
        let leftovers = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in leftovers where name.hasSuffix(".progress.json") || name.hasSuffix(".live.pcm") {
            try? fm.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    // MARK: - Audio

    /// Everything in a conversation's folder that isn't text: its tracks and any working copies.
    private func audioFiles(of transcript: Transcript) throws -> [URL] {
        let folder = directory(for: transcript)
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])
            .filter { $0.pathExtension.lowercased() != "json" || $0.lastPathComponent.hasSuffix(".progress.json") }
    }

    /// Bytes the conversation's audio takes on disk.
    public func audioSize(of transcript: Transcript) -> Int64 {
        ((try? audioFiles(of: transcript)) ?? []).reduce(0) {
            $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
    }

    /// Removes the audio for good. The transcript, summary and everything else written stays.
    public func deleteAudio(of transcript: Transcript) throws {
        for file in try audioFiles(of: transcript) { try FileManager.default.removeItem(at: file) }
    }

    public func delete(_ transcript: Transcript) throws {
        let directory = directory(for: transcript)
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        try FileManager.default.removeItem(at: directory)
    }
}
