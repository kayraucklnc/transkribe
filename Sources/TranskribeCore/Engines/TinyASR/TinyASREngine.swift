import Foundation

/// Gets the speech library and models ready, once, and hands them to each recording, file or dictation.
public actor TinyASREngine {
    private let directory: URL
    private let libraryURL: URL?
    private var kit: (languages: [String], kit: TinyASRKit)?

    public init(modelsDirectory: URL = ModelFiles.directory, libraryURL: URL? = nil) {
        directory = modelsDirectory.appendingPathComponent("TinyASR/\(TinyASRFiles.commit.prefix(7))", isDirectory: true)
        self.libraryURL = libraryURL ?? TinyASRLibrary.bundledURL
    }

    public func prepare(languages: [String],
                        onProgress: @escaping @Sendable (SpeechPreparation) -> Void = { _ in }) async throws -> TinyASRKit {
        if let kit, kit.languages == languages { return kit.kit }
        let library = try TinyASRLibrary(url: libraryURL)
        let directory = directory
        // The key names the languages: another set may need other files.
        _ = try await ModelDownloads.shared.folder(for: "TinyASR|\(languages)") {
            try await TinyASRFiles.fetch(TinyASRFiles.needed(for: languages), into: directory) { onProgress(.downloading($0)) }
            return directory
        }
        onProgress(.loading)
        let fresh = try TinyASRKit(library: library, directory: directory, languages: languages)
        // One language: its model is certain to be needed. Otherwise it loads (in under 0.1 s) once we know which.
        if languages.count == 1 { _ = try fresh.model(for: languages[0]) }
        kit = (languages, fresh)
        onProgress(.ready)
        return fresh
    }
}

/// The loaded library, language detector and models. Models are read-only and shared between takes.
public final class TinyASRKit: @unchecked Sendable {
    final class Model: @unchecked Sendable {
        let pointer: OpaquePointer
        private let library: TinyASRLibrary

        init(library: TinyASRLibrary, model: URL, voice: URL) throws {
            var reason = [CChar](repeating: 0, count: 512)
            guard let pointer = library.load(model.path, voice.path, &reason, reason.count) else {
                throw TinyASRError.failed(String(cString: reason))
            }
            library.setThreads(pointer, 4)
            self.library = library
            self.pointer = pointer
        }

        deinit { library.free(pointer) }
    }

    let library: TinyASRLibrary
    let languages: [String]
    private let directory: URL
    private let detector: OpaquePointer?
    private let lock = NSLock()
    private var models: [String: Model] = [:]

    init(library: TinyASRLibrary, directory: URL, languages: [String]) throws {
        self.library = library
        self.directory = directory
        self.languages = languages
        guard languages.count > 1 else {
            detector = nil
            return
        }
        let bytes = try [UInt8](Data(contentsOf: directory.appendingPathComponent(TinyASRFiles.detector.name)))
        let voice = try [UInt8](Data(contentsOf: directory.appendingPathComponent(TinyASRFiles.voice.name)))
        guard let loaded = library.loadDetector(bytes, bytes.count) else { throw TinyASRError.failed("language detector") }
        guard library.setDetectorVoice(loaded, voice, voice.count) == 0 else {
            library.freeDetector(loaded)
            throw TinyASRError.failed("speech detector")
        }
        detector = loaded
    }

    deinit { if let detector { library.freeDetector(detector) } }

    func model(for language: String) throws -> Model {
        guard let file = TinyASRFiles.model(for: language) else { throw TinyASRError.failed("no model for \(language)") }
        return try lock.withLock {
            if let model = models[file.name] { return model }
            let model = try Model(library: library, model: directory.appendingPathComponent(file.name),
                                  voice: directory.appendingPathComponent(TinyASRFiles.voice.name))
            models[file.name] = model
            return model
        }
    }

    struct Detection: Equatable {
        /// Seconds of speech heard; silence, music and noise don't count.
        var speech: TimeInterval
        var language: String?
        /// 0…1, among the user's languages.
        var confidence: Float
        /// Measured on 167 Turkish, English and Italian clips: every one this sure was right.
        var isSure: Bool { confidence >= 0.8 }
    }

    /// Which of the user's languages is spoken in `samples`.
    func detect(_ samples: [Float]) -> Detection {
        guard let detector, !samples.isEmpty else { return Detection(speech: 0, language: languages.first, confidence: 0) }
        var speech = [Float](repeating: 0, count: samples.count)
        let count = Int(max(0, library.speech(detector, samples, samples.count, &speech)))
        let seconds = Double(count) / PCMStore.sampleRate
        guard count > 0 else { return Detection(speech: 0, language: nil, confidence: 0) }
        var code = [CChar](repeating: 0, count: 32)
        var confidence: Float = 0
        guard library.detect(detector, speech, count, languages.joined(separator: ","), &code, code.count, &confidence) == 1 else {
            return Detection(speech: seconds, language: nil, confidence: 0)
        }
        return Detection(speech: seconds, language: String(cString: code), confidence: confidence)
    }
}
