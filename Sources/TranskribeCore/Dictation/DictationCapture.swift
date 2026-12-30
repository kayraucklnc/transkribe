import AVFoundation

/// Listens to the microphone and hands on what it hears at 16 kHz.
public final class DictationCapture: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private var isRunning = false

    public init() {}

    public func start(onLevel: @escaping @Sendable (Float) -> Void, onSamples: @escaping @Sendable ([Float]) -> Void) throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw RecordingError.noMicrophone }
        let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate, channels: 1, interleaved: false)!
        let resampler = try Resampler(from: mono)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            guard let downmixed = AudioFileWriter.downmix(buffer, to: mono) else { return }
            onLevel(AudioFileWriter.rms(downmixed))
            guard let converted = try? resampler.convert(downmixed) else { return }
            onSamples(converted)
        }
        engine.prepare()
        try engine.start()
        isRunning = true
    }

    public func stop() {
        guard isRunning else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        isRunning = false
    }
}
