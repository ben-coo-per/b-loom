@preconcurrency import AVFoundation

/// Records the microphone to its own file, with voice processing on.
///
/// Voice processing is echo cancellation: it removes from the microphone
/// signal whatever the Mac itself is playing. Without it, system audio is
/// recorded twice when it plays through the speakers: once directly, and
/// again a moment later as the microphone hears it.
final class MicRecorder: @unchecked Sendable {
    let url: URL
    /// True when echo cancellation could not be turned on.
    private(set) var unprocessed = false

    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var file: AVAudioFile?
    private var converter: AVAudioConverter?
    private var firstHostTime: UInt64?

    init(url: URL) { self.url = url }

    /// Host-clock time, in seconds, of the first sample written.
    var startTime: Double? {
        lock.lock()
        defer { lock.unlock() }
        return firstHostTime.map { AVAudioTime.seconds(forHostTime: $0) }
    }

    func start() throws {
        do {
            try begin(voiceProcessing: true)
        } catch {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
            unprocessed = true
            try begin(voiceProcessing: false)
        }
    }

    private func begin(voiceProcessing: Bool) throws {
        let input = engine.inputNode
        try input.setVoiceProcessingEnabled(voiceProcessing)
        if voiceProcessing {
            // Voice processing lowers other apps' volume by default, as a
            // call would. Keep that to the minimum.
            input.voiceProcessingOtherAudioDuckingConfiguration = .init(
                enableAdvancedDucking: false, duckingLevel: .min)
        }
        let inFormat = input.outputFormat(forBus: 0)
        guard inFormat.sampleRate > 0, inFormat.channelCount > 0,
            let outFormat = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1),
            let converter = AVAudioConverter(from: inFormat, to: outFormat)
        else { throw NSError(domain: "Bloom", code: 1, userInfo: [NSLocalizedDescriptionKey: "No microphone input."]) }
        if inFormat.channelCount > 1 {
            converter.channelMap = [0]  // the processed voice is on the first channel
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 128_000,
        ]
        let file = try AVAudioFile(
            forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)

        lock.lock()
        self.file = file
        self.converter = converter
        firstHostTime = nil
        lock.unlock()

        input.installTap(onBus: 0, bufferSize: 4096, format: inFormat) { [weak self] buffer, time in
            self?.write(buffer, at: time)
        }
        engine.prepare()
        try engine.start()
    }

    private func write(_ buffer: AVAudioPCMBuffer, at time: AVAudioTime) {
        lock.lock()
        defer { lock.unlock() }
        guard let file, let converter else { return }
        let ratio = converter.outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity) else { return }
        var fed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if fed {
                status.pointee = .noDataNow
                return nil
            }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, out.frameLength > 0 else { return }
        if firstHostTime == nil, time.isHostTimeValid {
            firstHostTime = time.hostTime
        }
        try? file.write(from: out)
    }

    /// Stops and finalises the file.
    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        lock.lock()
        file = nil  // closing the file writes its index
        converter = nil
        lock.unlock()
    }
}
