import AppKit
import SwiftUI

/// One uploaded clip, as `b-loom ls --json` reports it.
struct Clip: Identifiable, Decodable, Equatable {
    let id: String
    let title: String
    let date: Date
    let expires: Date?
    let link: String
    let thumb: String
}

/// The library is a front end to the `b-loom` command, which owns the upload
/// log and the R2 credentials. The app itself holds neither.
@MainActor
final class Library: ObservableObject {
    @Published private(set) var clips: [Clip] = []
    @Published private(set) var uploading: [String] = []
    @Published var error: String?

    private var polling: Task<Void, Never>?

    private nonisolated static let tool: URL? = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["\(home)/.local/bin/b-loom", "/usr/local/bin/b-loom", "/opt/homebrew/bin/b-loom"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }()

    private nonisolated static func run(_ arguments: [String]) async throws -> String {
        guard let tool else {
            throw NSError(
                domain: "Bloom", code: 3,
                userInfo: [NSLocalizedDescriptionKey: "The b-loom command is not installed in ~/.local/bin."])
        }
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                let process = Process()
                let out = Pipe()
                let err = Pipe()
                process.executableURL = tool
                process.arguments = arguments
                process.standardOutput = out
                process.standardError = err
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                let output = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                let problem = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                process.waitUntilExit()
                if process.terminationStatus == 0 {
                    continuation.resume(returning: output)
                } else {
                    let text = problem.trimmingCharacters(in: .whitespacesAndNewlines)
                    continuation.resume(
                        throwing: NSError(
                            domain: "Bloom", code: Int(process.terminationStatus),
                            userInfo: [NSLocalizedDescriptionKey: text.isEmpty ? "b-loom failed." : text]))
                }
            }
        }
    }

    func refresh() async {
        do {
            let json = try await Self.run(["ls", "--json"])
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .secondsSince1970
            let latest = try decoder.decode([Clip].self, from: Data(json.utf8))
            if latest != clips { clips = latest }
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Refreshes every few seconds while the window is open, so new uploads
    /// appear on their own.
    func startPolling() {
        polling?.cancel()
        polling = Task {
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    func stopPolling() {
        polling?.cancel()
        polling = nil
    }

    private func perform(_ arguments: [String]) {
        Task {
            do {
                _ = try await Self.run(arguments)
                error = nil
            } catch {
                self.error = error.localizedDescription
            }
            await refresh()
        }
    }

    func delete(_ clip: Clip) { perform(["rm", clip.id]) }
    func keepForever(_ clip: Clip) { perform(["expire", clip.id, "never"]) }
    func expireIn30Days(_ clip: Clip) { perform(["expire", clip.id, "30d"]) }

    func copyLink(_ clip: Clip) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(clip.link, forType: .string)
    }

    func open(_ clip: Clip) {
        if let url = URL(string: clip.link) { NSWorkspace.shared.open(url) }
    }

    /// Uploads a file and puts its link on the clipboard.
    func share(_ file: URL) async throws -> String {
        let link = try await Self.run([file.path]).trimmingCharacters(in: .whitespacesAndNewlines)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(link, forType: .string)
        return link
    }

    /// Uploads a file dropped on the window and copies its link.
    func upload(_ file: URL) {
        let name = file.lastPathComponent
        uploading.append(name)
        Task {
            do {
                _ = try await share(file)
                error = nil
            } catch {
                self.error = error.localizedDescription
            }
            if let index = uploading.firstIndex(of: name) { uploading.remove(at: index) }
            await refresh()
        }
    }
}

struct LibraryView: View {
    @ObservedObject var library: Library
    @State private var deleting: Clip?

    var body: some View {
        VStack(spacing: 0) {
            if library.clips.isEmpty && library.uploading.isEmpty {
                Text("No clips")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(library.uploading, id: \.self) { name in
                        HStack(spacing: 12) {
                            ProgressView().controlSize(.small).frame(width: 96, height: 54)
                            Text(name).fontWeight(.medium)
                            Spacer()
                            Text("Uploading").foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                    }
                    ForEach(library.clips.reversed()) { clip in
                        row(clip).padding(.vertical, 4)
                    }
                }
            }
            if let error = library.error {
                Text(error)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
            }
        }
        .frame(minWidth: 620, minHeight: 360)
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            for provider in providers {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in library.upload(url) }
                }
            }
            return true
        }
        .confirmationDialog(
            "Delete “\(deleting?.title ?? "")”?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            presenting: deleting
        ) { clip in
            Button("Delete", role: .destructive) { library.delete(clip) }
        } message: { _ in
            Text("It is removed from R2 and its link stops working. The file on this Mac is kept.")
        }
    }

    private func row(_ clip: Clip) -> some View {
        HStack(spacing: 12) {
            Group {
                if let image = NSImage(contentsOfFile: clip.thumb) {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                } else {
                    Rectangle().fill(.quaternary)
                }
            }
            .frame(width: 96, height: 54)
            .clipShape(RoundedRectangle(cornerRadius: 4))

            VStack(alignment: .leading, spacing: 3) {
                Text(clip.title).fontWeight(.medium).lineLimit(1)
                Text("\(clip.date.formatted(date: .abbreviated, time: .shortened)) · \(expiry(clip))")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            Spacer()

            action("doc.on.doc", "Copy link") { library.copyLink(clip) }
            action("arrow.up.right.square", "Open in browser") { library.open(clip) }
            if clip.expires == nil {
                action("clock", "Expire in 30 days") { library.expireIn30Days(clip) }
            } else {
                action("infinity", "Keep forever") { library.keepForever(clip) }
            }
            action("trash", "Delete") { deleting = clip }
        }
    }

    private func action(_ icon: String, _ label: String, _ run: @escaping () -> Void) -> some View {
        Button(action: run) {
            Image(systemName: icon).frame(width: 22, height: 22)
        }
        .buttonStyle(.borderless)
        .help(label)
        .accessibilityLabel(label)
    }

    private func expiry(_ clip: Clip) -> String {
        guard let expires = clip.expires else { return "never expires" }
        let days = Int((expires.timeIntervalSinceNow / 86_400).rounded(.up))
        switch days {
        case ...0: return "expires today"
        case 1: return "expires in 1 day"
        default: return "expires in \(days) days"
        }
    }
}
