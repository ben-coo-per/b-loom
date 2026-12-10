@preconcurrency import AVFoundation
import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI

// MARK: - Webcam bubble

/// A round floating window showing the camera. It is an ordinary on-screen
/// window, so the screen recording picks it up without any compositing.
@MainActor
final class CameraBubble {
    private static let diameter: CGFloat = 200
    private static let margin: CGFloat = 24

    private let panel: NSPanel
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "camera")
    private var configured = false

    init() {
        let d = Self.diameter
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: d, height: d),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = .floating
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let view = NSView(frame: NSRect(x: 0, y: 0, width: d, height: d))
        view.wantsLayer = true
        view.layer?.cornerRadius = d / 2
        view.layer?.masksToBounds = true
        view.layer?.backgroundColor = NSColor.black.cgColor
        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        preview.frame = view.bounds
        view.layer?.addSublayer(preview)
        panel.contentView = view

        if let frame = NSScreen.main?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: frame.minX + Self.margin, y: frame.minY + Self.margin))
        }
    }

    func setVisible(_ visible: Bool) {
        guard visible else {
            panel.orderOut(nil)
            let session = session
            queue.async { session.stopRunning() }
            return
        }
        Task {
            guard await AVCaptureDevice.requestAccess(for: .video) else { return }
            configure()
            let session = session
            queue.async { session.startRunning() }
            panel.orderFrontRegardless()
            panel.invalidateShadow()
        }
    }

    private func configure() {
        guard !configured,
            let device = AVCaptureDevice.default(for: .video),
            let input = try? AVCaptureDeviceInput(device: device),
            session.canAddInput(input)
        else { return }
        configured = true
        session.addInput(input)
        // Mirror the picture, as a video call does.
        if let preview = panel.contentView?.layer?.sublayers?.first as? AVCaptureVideoPreviewLayer,
            let connection = preview.connection, connection.isVideoMirroringSupported
        {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = true
        }
    }
}

// MARK: - Control strip

struct ControlStrip: View {
    @ObservedObject var recorder: Recorder
    let toggle: () -> Void
    let library: () -> Void
    let close: () -> Void
    let share: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            if let status = recorder.status {
                Text(status).font(.system(size: 13, weight: .medium))
            } else if recorder.saved != nil {
                // The recording is already in Downloads; this decides whether
                // it is also uploaded.
                HStack(spacing: 14) {
                    Button("Save locally", action: close)
                    Divider().frame(height: 18)
                    Button("Get share link", action: share)
                }
                .font(.system(size: 13, weight: .medium))
            } else {
            HStack(spacing: 14) {
                Button(action: toggle) {
                    Image(systemName: recorder.isRecording ? "stop.fill" : "record.circle")
                        .font(.system(size: 18, weight: .semibold))
                        .frame(width: 24, height: 24)
                }
                .disabled(recorder.isBusy)
                .help(recorder.isRecording ? "Stop (⇧⌘R)" : "Record (⇧⌘R)")

                Text(recorder.isBusy && !recorder.isRecording && recorder.elapsed > 0 ? "Saving" : time)
                    .font(.system(size: 13, weight: .medium).monospacedDigit())
                    .frame(width: 48, alignment: .leading)

                Divider().frame(height: 18)

                source("video", $recorder.camera, "Camera", locked: false)
                source("mic", $recorder.microphone, "Microphone", locked: recorder.isRecording)
                source("speaker.wave.2", $recorder.systemAudio, "System audio", locked: recorder.isRecording)

                Divider().frame(height: 18)

                Button(action: library) {
                    Image(systemName: "square.stack").font(.system(size: 13))
                        .frame(width: 22, height: 22)
                }
                .disabled(recorder.isRecording || recorder.isBusy)
                .help("Library")

                Button(action: close) {
                    Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
                }
                .disabled(recorder.isBusy)
                .help("Quit")
            }
            }
            if let message = recorder.message {
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(width: 280, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .fixedSize()
    }

    private var time: String {
        let s = Int(recorder.elapsed)
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    private func source(_ icon: String, _ on: Binding<Bool>, _ label: String, locked: Bool) -> some View {
        Button {
            on.wrappedValue.toggle()
        } label: {
            Image(systemName: on.wrappedValue ? "\(icon).fill" : "\(icon).slash")
                .font(.system(size: 13))
                .frame(width: 22, height: 22)
                .opacity(on.wrappedValue ? 1 : 0.45)
        }
        .disabled(locked)
        .help("\(label): \(on.wrappedValue ? "on" : "off")")
    }
}

/// A borderless panel that can still take clicks and keyboard focus.
final class StripPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

// MARK: - App

extension Notification.Name {
    static let hotKeyPressed = Notification.Name("hotKeyPressed")
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let recorder = Recorder()
    private let bubble = CameraBubble()
    private let library = Library()
    private var libraryWindow: NSWindow?
    private var strip: StripPanel!
    private var subscriptions = Set<AnyCancellable>()
    private var hotKey: EventHotKeyRef?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        let appItem = NSMenuItem()
        appItem.submenu = NSMenu()
        appItem.submenu?.addItem(
            withTitle: "Quit b-loom", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(appItem)
        NSApp.mainMenu = menu

        strip = StripPanel(
            contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        strip.isOpaque = false
        strip.backgroundColor = .clear
        strip.level = .floating
        strip.hasShadow = true
        strip.isMovableByWindowBackground = true
        strip.hidesOnDeactivate = false
        strip.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let host = NSHostingView(
            rootView: ControlStrip(
                recorder: recorder, toggle: { [weak self] in self?.toggle() },
                library: { [weak self] in self?.showLibrary() },
                close: { NSApp.terminate(nil) },
                share: { [weak self] in self?.share() }))
        strip.contentView = host
        strip.setContentSize(host.fittingSize)
        if let frame = NSScreen.main?.visibleFrame {
            strip.setFrameOrigin(NSPoint(x: frame.midX - strip.frame.width / 2, y: frame.minY + 24))
        }
        strip.orderFrontRegardless()

        // The strip grows when a message appears.
        recorder.objectWillChange.receive(on: RunLoop.main).sink { [weak self] _ in
            guard let self else { return }
            DispatchQueue.main.async {
                // Keep the strip centred where it is as its width changes.
                let middle = self.strip.frame.midX
                self.strip.setContentSize(host.fittingSize)
                self.strip.setFrameOrigin(
                    NSPoint(x: middle - self.strip.frame.width / 2, y: self.strip.frame.minY))
            }
        }.store(in: &subscriptions)
        recorder.$camera.sink { [weak self] on in self?.bubble.setVisible(on) }.store(in: &subscriptions)

        NotificationCenter.default.addObserver(
            forName: .hotKeyPressed, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.toggle() }
        }
        registerHotKey()
    }

    /// Record, or stop. Stopping saves the file; the strip then asks whether
    /// to keep it local or share it.
    private func toggle() {
        guard !recorder.isBusy, recorder.saved == nil else { return }
        if recorder.isRecording {
            Task {
                _ = await recorder.stop()
                bubble.setVisible(false)
            }
        } else {
            // The library must not appear in the recording.
            libraryWindow?.close()
            Task { await recorder.start(on: strip.screen, excluding: [strip]) }
        }
    }

    /// Uploads the finished recording, copies its link and quits.
    private func share() {
        guard let file = recorder.saved, recorder.status == nil else { return }
        recorder.status = "Uploading"
        recorder.message = nil
        Task {
            do {
                _ = try await library.share(file)
                recorder.status = "Link copied"
                try? await Task.sleep(for: .seconds(1.5))
                NSApp.terminate(nil)
            } catch {
                // The file is still in Downloads; both choices stay on offer.
                recorder.status = nil
                recorder.message = "Upload failed: \(error.localizedDescription)"
            }
        }
    }

    private func showLibrary() {
        if libraryWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 680, height: 440),
                styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
            window.title = "b-loom"
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: LibraryView(library: library))
            window.delegate = self
            window.center()
            libraryWindow = window
        }
        library.startPolling()
        libraryWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard recorder.isRecording else { return .terminateNow }
        Task {
            let saved = await recorder.stop()
            // If the save failed, stay open so the reason can be read.
            NSApp.reply(toApplicationShouldTerminate: saved)
        }
        return .terminateLater
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// ⇧⌘R from any app. Carbon hot keys need no Accessibility permission.
    private func registerHotKey() {
        var spec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, _ in
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: .hotKeyPressed, object: nil)
                }
                return noErr
            }, 1, &spec, nil, nil)
        RegisterEventHotKey(
            UInt32(kVK_ANSI_R), UInt32(cmdKey | shiftKey),
            EventHotKeyID(signature: OSType(0x424C_4F4D), id: 1),  // "BLOM"
            GetApplicationEventTarget(), 0, &hotKey)
    }
}

extension AppDelegate: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        library.stopPolling()
    }
}

@main
enum Main {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }
}
