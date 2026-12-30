import CryptoKit
import Foundation

/// The files Transkribe downloads once: a small model per language group, a speech detector and a
/// language detector.
public enum TinyASRFiles {
    /// Must match COMMIT in scripts/build-tinyasr.sh: models and library belong together.
    static let commit = "c2e03f26442ab2e4b9e14c3919a85eede2f86d84"

    struct File: Hashable, Sendable {
        let name: String
        /// Compressed size in bytes, for progress.
        let size: Int
        /// Of the compressed download.
        let sha256: String

        var remote: URL {
            URL(string: "https://raw.githubusercontent.com/dkaraush/tinyasr/\(TinyASRFiles.commit)/models/\(name).gz")!
        }
    }

    static let voice = File(name: "silero_vad.onnx", size: 1_936_861,
                            sha256: "4f4fd094f7d05a852d037c5c190c91fd2c0b87047f4f788da63ad7322e7fbc13")
    static let detector = File(name: "tinylid.bin", size: 3_878_012,
                               sha256: "3c5a84e8ef21c8245f07a9fe1f3ea2c0bf1366b2a2db7ecc26668d491ecf8e79")
    static let turkish = File(name: "tr-az.tzf", size: 31_313_514,
                              sha256: "84120b4649fa4d0d44888ef149d03cac9e4cdfd895d3dd17739f07cc63c85f67")
    /// On 647 English clips this one made fewer mistakes than the Italian/Spanish model (9.2% vs 10.8% of words).
    static let english = File(name: "en-ru-uk.tzf", size: 33_400_935,
                              sha256: "5215d4e6c90b9c119f1267862d83833ba5b6ea9c28c5df4ebefe4265e26f2f53")
    static let italian = File(name: "en-es-it-pt.tzf", size: 32_201_841,
                              sha256: "7f2dcfcf16abd076769291aff538afa48ae08697c1ec69b90c7b9896f28b2e20")

    static let french = File(name: "fr-de.tzf", size: 32_274_593,
                             sha256: "bad824503ae2250abab9004e36e863746e540209e01200a2294314e185a6b226")
    static let dutch = File(name: "nl-sv-no-da-is-af.tzf", size: 38_278_216,
                            sha256: "f3953e13b986071c11fc333ae6d9ca973fc0a67e9364fb5203e4ac7082e8d234")
    static let arabic = File(name: "ar.tzf", size: 31_288_207,
                             sha256: "5fe1ead077de58c3ad899b9ca8f25bf64797872ca8f8a380d41a8ed927e8cbb4")
    static let japanese = File(name: "ja.tzf", size: 38_764_152,
                               sha256: "a45ae9ceefd835f445129186d305162ee40a2c7603b2c8bd762e4a51cbb303d7")
    static let chinese = File(name: "zh.tzf", size: 37_248_441,
                              sha256: "5c381dab6ed388ac485c957835e3fe0d67edaebf00c98163b0666dabab478eea")
    static let korean = File(name: "ko.tzf", size: 37_771_646,
                             sha256: "90628502ceb88b0d06f7d47a0d01f2a2c5be7ff5df940050c8a58837396a24f0")

    private static let models: [String: File] = [
        "tr": turkish, "en": english, "ru": english, "it": italian, "es": italian, "pt": italian,
        "fr": french, "de": french, "nl": dutch, "ar": arabic, "ja": japanese, "zh": chinese, "ko": korean,
    ]

    static func model(for language: String) -> File? { models[language] }

    /// The languages to listen for: the user's, or before they've chosen any, the Mac's own and English.
    public static func languages(for spoken: [String], preferred: [String] = Locale.preferredLanguages) -> [String] {
        let known = spoken.filter { models[$0] != nil }
        guard known.isEmpty else { return known }
        var seen = Set<String>()
        return (preferred.map { String($0.prefix { $0 != "-" }) } + ["en"])
            .filter { models[$0] != nil && seen.insert($0).inserted }
    }

    static func needed(for languages: [String]) -> [File] {
        var files = [voice]
        if languages.count > 1 { files.append(detector) }
        for file in languages.compactMap(model) where !files.contains(file) { files.append(file) }
        return files
    }

    /// Downloads what's missing into `directory` and returns once everything is there.
    static func fetch(_ files: [File], into directory: URL, onProgress: @escaping @Sendable (Double) -> Void) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let missing = files.filter { !FileManager.default.fileExists(atPath: directory.appendingPathComponent($0.name).path) }
        let total = Double(missing.reduce(0) { $0 + $1.size })
        var done = 0.0
        for file in missing {
            let before = done
            onProgress(before / total)
            let watcher = DownloadProgress { onProgress((before + $0 * Double(file.size)) / total) }
            let (temporary, response) = try await URLSession.shared.download(from: file.remote, delegate: watcher)
            defer { try? FileManager.default.removeItem(at: temporary) }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            try unpack(Data(contentsOf: temporary), sha256: file.sha256, name: file.name)
                .write(to: directory.appendingPathComponent(file.name), options: .atomic)
            done += Double(file.size)
        }
    }

    static func unpack(_ data: Data, sha256: String, name: String) throws -> Data {
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == sha256, let unpacked = gunzip(data) else { throw TinyASRError.damagedDownload(name) }
        return unpacked
    }

    /// Foundation inflates the raw stream; the gzip header and trailer around it are ours to skip.
    static func gunzip(_ data: Data) -> Data? {
        let bytes = [UInt8](data)
        guard bytes.count > 18, bytes[0] == 0x1f, bytes[1] == 0x8b, bytes[2] == 8 else { return nil }
        let flags = bytes[3]
        var start = 10
        if flags & 4 != 0 { start += 2 + Int(bytes[10]) + Int(bytes[11]) << 8 }
        for flag: UInt8 in [8, 16] where flags & flag != 0 { // file name, comment
            guard start < bytes.count, let end = bytes[start...].firstIndex(of: 0) else { return nil }
            start = end + 1
        }
        if flags & 2 != 0 { start += 2 }
        guard start < bytes.count - 8,
              let inflated = try? (Data(bytes[start..<(bytes.count - 8)]) as NSData).decompressed(using: .zlib) else { return nil }
        let expected = bytes.suffix(4).reversed().reduce(0) { $0 << 8 | Int($1) }
        return inflated.length == expected ? inflated as Data : nil
    }
}

private final class DownloadProgress: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let onProgress: @Sendable (Double) -> Void
    private var observation: NSKeyValueObservation?

    init(_ onProgress: @escaping @Sendable (Double) -> Void) { self.onProgress = onProgress }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        observation = task.progress.observe(\.fractionCompleted) { [onProgress] progress, _ in onProgress(progress.fractionCompleted) }
    }
}
