@preconcurrency import AVFoundation
import AppKit
import ScreenCaptureKit

/// Records one display with system audio, and the microphone alongside it,
/// to "b-loom <date>.mp4" in Downloads.
@MainActor
final class Recorder: NSObject, ObservableObject {
    static let folder = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Downloads", isDirectory: true)

    @Published private(set) var isRecording = false
    @Published private(set) var isBusy = false  // starting or saving
    @Published private(set) var elapsed: TimeInterval = 0
    @Published var message: String?
    /// The finished recording, set once it is in Downloads. While it is set
    /// the strip asks what to do with it.
    @Published private(set) var saved: URL?
    /// "Uploading" or "Link copied" once a share link was asked for.
    @Published var status: String?

    @Published var camera: Bool { didSet { UserDefaults.standard.set(camera, forKey: "camera") } }
    @Published var microphone: Bool { didSet { UserDefaults.standard.set(microphone, forKey: "microphone") } }
    @Published var systemAudio: Bool { didSet { UserDefaults.standard.set(systemAudio, forKey: "systemAudio") } }

    private var stream: SCStream?
    private var output: SCRecordingOutput?
    private var mic: MicRecorder?
    private var screenURL: URL?
    private var startedAt: Date?
    private var screenStartTime: Double?  // host clock, seconds
    private var timer: Timer?
    private var finished = false

    override init() {
        let defaults = UserDefaults.standard
        defaults.register(defaults: ["camera": true, "microphone": true, "systemAudio": true])
        camera = defaults.bool(forKey: "camera")
        microphone = defaults.bool(forKey: "microphone")
        systemAudio = defaults.bool(forKey: "systemAudio")
        super.init()
    }

    /// A hidden working file. The agent only looks at "b-loom ….mp4", so
    /// nothing is uploaded until the recording is complete and renamed.
    private static func scratch(_ ext: String) -> URL {
        folder.appendingPathComponent(".b-loom-\(UUID().uuidString).\(ext)")
    }

    /// Starts recording the display that `screen` is, leaving `windows` (the
    /// control strip) out of the picture.
    func start(on screen: NSScreen?, excluding windows: [NSWindow]) async {
        guard !isRecording, !isBusy else { return }
        isBusy = true
        message = nil
        defer { isBusy = false }

        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess()
            message = "Allow b-loom under Screen & System Audio Recording in System Settings, then open it again."
            return
        }
        if microphone, await !AVCaptureDevice.requestAccess(for: .audio) {
            message = "Microphone access is off for b-loom. Allow it in System Settings, or turn the microphone off here."
            return
        }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let screenID = (screen ?? NSScreen.main)?
                .deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
            guard let display = content.displays.first(where: { $0.displayID == screenID }) ?? content.displays.first
            else {
                message = "No display to record."
                return
            }
            let ids = Set(windows.map { CGWindowID($0.windowNumber) })
            let filter = SCContentFilter(
                display: display, excludingWindows: content.windows.filter { ids.contains($0.windowID) })

            let config = SCStreamConfiguration()
            let scale = CGFloat(filter.pointPixelScale)
            config.width = Int(filter.contentRect.width * scale)
            config.height = Int(filter.contentRect.height * scale)
            config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
            config.showsCursor = true
            config.capturesAudio = systemAudio
            config.excludesCurrentProcessAudio = true
            config.sampleRate = 48_000
            config.channelCount = 2
            // The microphone is recorded separately (see MicRecorder), not by
            // the stream, so that it can be echo-cancelled.
            config.captureMicrophone = false

            let screenURL = Self.scratch("mp4")
            let recording = SCRecordingOutputConfiguration()
            recording.outputURL = screenURL
            recording.outputFileType = .mp4
            recording.videoCodecType = .h264

            var mic: MicRecorder?
            if microphone {
                let recorder = MicRecorder(url: Self.scratch("m4a"))
                try recorder.start()
                mic = recorder
            }

            let stream = SCStream(filter: filter, configuration: config, delegate: self)
            let output = SCRecordingOutput(configuration: recording, delegate: self)
            do {
                try stream.addRecordingOutput(output)
                try await stream.startCapture()
            } catch {
                mic?.stop()
                if let mic { try? FileManager.default.removeItem(at: mic.url) }
                throw error
            }

            self.stream = stream
            self.output = output
            self.mic = mic
            self.screenURL = screenURL
            finished = false
            screenStartTime = nil
            startedAt = Date()
            elapsed = 0
            isRecording = true
            if mic?.unprocessed == true {
                message = "Echo cancellation is unavailable, so system sound may be heard twice. Headphones avoid this."
            }
            timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, let startedAt = self.startedAt else { return }
                    self.elapsed = Date().timeIntervalSince(startedAt)
                }
            }
        } catch {
            message = "Could not start recording: \(error.localizedDescription)"
        }
    }

    /// Stops, waits for the files to be finalised, joins them and moves the
    /// result into place under its real name. Returns true if a recording
    /// was saved.
    @discardableResult
    func stop() async -> Bool {
        guard isRecording else { return false }
        isRecording = false
        isBusy = true
        defer { isBusy = false }
        timer?.invalidate()
        timer = nil

        try? await stream?.stopCapture()
        // The recording output finishes writing shortly after the stream stops.
        for _ in 0..<100 where !finished {
            try? await Task.sleep(for: .milliseconds(100))
        }
        mic?.stop()
        stream = nil
        output = nil
        return await save()
    }

    private func save() async -> Bool {
        let fm = FileManager.default
        let mic = self.mic
        self.mic = nil
        defer { if let mic { try? fm.removeItem(at: mic.url) } }
        guard let screen = screenURL else { return false }
        screenURL = nil

        let size = (try? fm.attributesOfItem(atPath: screen.path)[.size] as? Int) ?? 0
        guard size > 0 else {
            try? fm.removeItem(at: screen)
            message = "Nothing was recorded."
            return false
        }

        // Add the microphone as a second audio track. The uploader mixes the
        // tracks into one.
        var result = screen
        if let mic, let micStart = mic.startTime {
            let joined = Self.scratch("mp4")
            do {
                // How long the microphone had been running when the screen
                // recording began; that much is cut from its start.
                let lead = (screenStartTime ?? micStart) - micStart
                try await Self.join(screen: screen, mic: mic.url, micLead: lead, to: joined)
                try? fm.removeItem(at: screen)
                result = joined
            } catch {
                try? fm.removeItem(at: joined)
                message = "The microphone could not be added: \(error.localizedDescription)"
            }
        }

        let name = DateFormatter()
        name.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let final = Self.folder.appendingPathComponent("b-loom \(name.string(from: startedAt ?? Date())).mp4")
        do {
            try fm.moveItem(at: result, to: final)
            saved = final
            return true
        } catch {
            message = "Could not save the recording: \(error.localizedDescription)"
            return false
        }
    }

    /// Copies the screen recording's tracks and the microphone into one mp4,
    /// without re-encoding anything.
    private static func join(screen: URL, mic: URL, micLead: Double, to out: URL) async throws {
        let composition = AVMutableComposition()
        let screenAsset = AVURLAsset(url: screen)
        let duration = try await screenAsset.load(.duration)
        for track in try await screenAsset.load(.tracks)
        where track.mediaType == .video || track.mediaType == .audio {
            let range = try await track.load(.timeRange)
            let copy = composition.addMutableTrack(
                withMediaType: track.mediaType, preferredTrackID: kCMPersistentTrackID_Invalid)
            try copy?.insertTimeRange(range, of: track, at: range.start)
        }

        let micAsset = AVURLAsset(url: mic)
        if let track = try await micAsset.loadTracks(withMediaType: .audio).first {
            let micDuration = try await micAsset.load(.duration)
            let skip = CMTime(seconds: max(0, micLead), preferredTimescale: 48_000)
            let delay = CMTime(seconds: max(0, -micLead), preferredTimescale: 48_000)
            let length = CMTimeMinimum(micDuration - skip, duration - delay)
            if length > .zero {
                let copy = composition.addMutableTrack(
                    withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
                try copy?.insertTimeRange(CMTimeRange(start: skip, duration: length), of: track, at: delay)
            }
        }

        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough)
        else {
            throw NSError(domain: "Bloom", code: 2, userInfo: [NSLocalizedDescriptionKey: "Export is unavailable."])
        }
        try await export.export(to: out, as: .mp4)
    }

    /// The stream ended on its own (display unplugged, permission revoked,
    /// "Stop Sharing" in the menu bar): keep what was recorded.
    private func interrupted(_ reason: String) {
        guard isRecording else { return }
        Task {
            await stop()
            message = message ?? "Recording stopped: \(reason)"
        }
    }
}

extension Recorder: SCStreamDelegate, SCRecordingOutputDelegate {
    nonisolated func recordingOutputDidStartRecording(_ recordingOutput: SCRecordingOutput) {
        let now = AVAudioTime.seconds(forHostTime: mach_absolute_time())
        Task { @MainActor in self.screenStartTime = now }
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in
            self.finished = true
            self.interrupted(error.localizedDescription)
        }
    }

    nonisolated func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        Task { @MainActor in self.finished = true }
    }

    nonisolated func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        Task { @MainActor in
            self.finished = true
            self.interrupted(error.localizedDescription)
        }
    }
}
