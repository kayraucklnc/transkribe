import Foundation

/// The parts of TinyASR's C API that Transkribe uses. The library ships inside the app
/// (scripts/build-tinyasr.sh) and is opened at run time, so building Transkribe doesn't need Rust.
struct TinyASRLibrary: @unchecked Sendable {
    typealias Text = UnsafePointer<CChar>
    typealias Buffer = UnsafeMutablePointer<CChar>

    let load: @convention(c) (Text, Text, Buffer, Int) -> OpaquePointer?
    let free: @convention(c) (OpaquePointer?) -> Void
    let setThreads: @convention(c) (OpaquePointer?, UInt32) -> Void
    let newSession: @convention(c) (OpaquePointer?, Text, (@convention(c) () -> Double)?, UInt32, Int32, Buffer, Int) -> OpaquePointer?
    let push: @convention(c) (OpaquePointer?, UnsafePointer<Float>?, Int) -> Text?
    let finish: @convention(c) (OpaquePointer?) -> Text?
    let freeSession: @convention(c) (OpaquePointer?) -> Void
    let newFile: @convention(c) (OpaquePointer?, Text, UInt32, Buffer, Int) -> OpaquePointer?
    let pushFile: @convention(c) (OpaquePointer?, UnsafePointer<Float>?, Int) -> Void
    let finishFile: @convention(c) (OpaquePointer?) -> Void
    let nextInFile: @convention(c) (OpaquePointer?) -> Text?
    let freeFile: @convention(c) (OpaquePointer?) -> Void
    let loadDetector: @convention(c) (UnsafePointer<UInt8>?, Int) -> OpaquePointer?
    let freeDetector: @convention(c) (OpaquePointer?) -> Void
    let setDetectorVoice: @convention(c) (OpaquePointer?, UnsafePointer<UInt8>?, Int) -> Int32
    let speech: @convention(c) (OpaquePointer?, UnsafePointer<Float>?, Int, UnsafeMutablePointer<Float>?) -> Int64
    let detect: @convention(c) (OpaquePointer?, UnsafePointer<Float>?, Int, Text, Buffer, Int, UnsafeMutablePointer<Float>?) -> Int32

    static var bundledURL: URL? {
        Bundle.main.privateFrameworksURL?.appendingPathComponent("libtinyasr.dylib")
    }

    init(url: URL?) throws {
        guard let url, let handle = dlopen(url.path, RTLD_NOW | RTLD_LOCAL) else { throw TinyASRError.missingLibrary }
        func symbol<T>(_ name: String, as type: T.Type) throws -> T {
            guard let address = dlsym(handle, name) else { throw TinyASRError.missingLibrary }
            return unsafeBitCast(address, to: type)
        }
        load = try symbol("tinyasr_load_file", as: type(of: load))
        free = try symbol("tinyasr_free", as: type(of: free))
        setThreads = try symbol("tinyasr_set_threads", as: type(of: setThreads))
        newSession = try symbol("tinyasr_session_new", as: type(of: newSession))
        push = try symbol("tinyasr_session_push", as: type(of: push))
        finish = try symbol("tinyasr_session_finish", as: type(of: finish))
        freeSession = try symbol("tinyasr_session_free", as: type(of: freeSession))
        newFile = try symbol("tinyasr_file_new", as: type(of: newFile))
        pushFile = try symbol("tinyasr_file_push", as: type(of: pushFile))
        finishFile = try symbol("tinyasr_file_finish", as: type(of: finishFile))
        nextInFile = try symbol("tinyasr_file_next", as: type(of: nextInFile))
        freeFile = try symbol("tinyasr_file_free", as: type(of: freeFile))
        loadDetector = try symbol("tinylid_load", as: type(of: loadDetector))
        freeDetector = try symbol("tinylid_free", as: type(of: freeDetector))
        setDetectorVoice = try symbol("tinylid_set_vad", as: type(of: setDetectorVoice))
        speech = try symbol("tinylid_speech", as: type(of: speech))
        detect = try symbol("tinylid_detect", as: type(of: detect))
    }
}

public enum TinyASRError: LocalizedError, Equatable {
    case missingLibrary
    case damagedDownload(String)
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .missingLibrary: "The speech engine is missing from this build."
        case .damagedDownload: "The speech model didn't download correctly. Check your internet connection and try again."
        case .failed(let reason): "The speech engine couldn't start: \(reason)"
        }
    }
}
