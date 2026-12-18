import AppKit
import AVFoundation
import SwiftUI

/// Browse, search, copy, replay audio, retry recognition, re-paste, and delete past transcripts.
@MainActor
public final class HistoryWindowController: NSObject, NSWindowDelegate {
    public typealias RetryHandler = (TranscriptEntry, @escaping @MainActor @Sendable (Result<TranscriptEntry, Error>) -> Void) -> Void

    private let store: HistoryStore
    private let paste: (String) -> Void
    private let retry: RetryHandler?
    private let playback = RecordingPlayback()
    private var window: NSWindow?

    /// `paste` inserts text into the app that was active before the history window.
    public init(store: HistoryStore, paste: @escaping (String) -> Void, retry: RetryHandler? = nil) {
        self.store = store
        self.paste = paste
        self.retry = retry
        super.init()
    }

    public func show() {
        if window == nil { window = makeWindow() }
        window?.center()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    public func windowWillClose(_ notification: Notification) {
        playback.stop()
    }

    private func pasteIntoPreviousApp(_ text: String) {
        playback.stop()
        window?.close()
        // Hiding AFK hands focus back to the previously active app before pasting.
        NSApp.hide(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [paste] in paste(text) }
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 560),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "AFK History"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 480, height: 320)
        window.contentView = NSHostingView(rootView: HistoryView(
            store: store,
            playback: playback,
            paste: { [weak self] in self?.pasteIntoPreviousApp($0) },
            retry: retry
        ))
        window.delegate = self
        return window
    }
}

@MainActor
private final class RecordingPlayback: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published var playingID: UUID?
    private var player: AVAudioPlayer?

    func toggle(entryID: UUID, url: URL) {
        if playingID == entryID {
            stop()
            return
        }
        stop()
        do {
            let p = try AVAudioPlayer(contentsOf: url)
            p.delegate = self
            p.play()
            player = p
            playingID = entryID
        } catch {
            stop()
        }
    }

    func stop() {
        player?.stop()
        player = nil
        playingID = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.stop() }
    }
}

private struct HistoryView: View {
    @ObservedObject var store: HistoryStore
    @ObservedObject var playback: RecordingPlayback
    let paste: (String) -> Void
    let retry: HistoryWindowController.RetryHandler?

    @State private var query = ""
    @State private var selection = Set<UUID>()
    @State private var confirmClear = false
    @State private var statusMessage: String?
    @State private var retryingID: UUID?

    private var filtered: [TranscriptEntry] { store.search(query) }

    /// Selected entries in chronological order (oldest first), for copying several at once.
    private var selectedEntries: [TranscriptEntry] {
        store.entries.filter { selection.contains($0.id) }.reversed()
    }

    private var singleSelected: TranscriptEntry? {
        selection.count == 1 ? selectedEntries.first : nil
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                TextField("Search transcripts or apps", text: $query)
                    .textFieldStyle(.roundedBorder)
                Text(query.isEmpty ? "\(store.entries.count) transcripts" : "\(filtered.count) of \(store.entries.count)")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .monospacedDigit()
            }
            .padding(12)

            Divider()

            if store.entries.isEmpty {
                placeholder("No transcripts yet. Dictate with your AFK shortcut and they'll appear here.")
            } else if filtered.isEmpty {
                placeholder("No transcripts match “\(query)”.")
            } else {
                List(filtered, selection: $selection) { entry in
                    let audioURL = store.recordingURL(for: entry)
                    HistoryRow(
                        entry: entry,
                        hasAudio: audioURL != nil,
                        isPlaying: playback.playingID == entry.id,
                        isRetrying: retryingID == entry.id,
                        onTogglePlay: {
                            if let url = audioURL { playback.toggle(entryID: entry.id, url: url) }
                        },
                        onRetry: retry == nil || audioURL == nil ? nil : { runRetry(entry) }
                    )
                    .tag(entry.id)
                    .contextMenu {
                        Button("Copy") { copy([entry]) }
                        if let raw = entry.rawText {
                            Button("Copy Original (Before Polish)") { copyText(raw) }
                        }
                        Button("Paste into Previous App") { paste(entry.text) }
                        if let url = audioURL {
                            Divider()
                            Button(playback.playingID == entry.id ? "Stop Playback" : "Play Recording") {
                                playback.toggle(entryID: entry.id, url: url)
                            }
                            if retry != nil {
                                Button("Retry Transcription") { runRetry(entry) }
                                    .disabled(retryingID != nil)
                            }
                        }
                        Divider()
                        Button("Delete") { delete([entry.id]) }
                    }
                }
                .onCopyCommand {
                    copy(selectedEntries)
                    return []
                }
                .onDeleteCommand { delete(selection) }
            }

            Divider()

            HStack {
                Button("Copy") { copy(selectedEntries) }
                    .disabled(selection.isEmpty)
                Button("Paste into Previous App") {
                    if let entry = singleSelected { paste(entry.text) }
                }
                .disabled(singleSelected == nil)
                if let entry = singleSelected, let url = store.recordingURL(for: entry) {
                    Button(playback.playingID == entry.id ? "Stop" : "Play") {
                        playback.toggle(entryID: entry.id, url: url)
                    }
                    if retry != nil {
                        Button(retryingID == entry.id ? "Retrying…" : "Retry") {
                            runRetry(entry)
                        }
                        .disabled(retryingID != nil)
                    }
                }
                Button("Delete") { delete(selection) }
                    .disabled(selection.isEmpty)
                if let statusMessage {
                    Text(statusMessage)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button("Clear All…") { confirmClear = true }
                    .disabled(store.entries.isEmpty)
            }
            .padding(12)
        }
        .frame(minWidth: 480, minHeight: 320)
        .alert("Delete all \(store.entries.count) transcripts?", isPresented: $confirmClear) {
            Button("Delete All", role: .destructive) {
                playback.stop()
                store.clear()
                selection.removeAll()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This can't be undone.")
        }
    }

    private func runRetry(_ entry: TranscriptEntry) {
        guard let retry, retryingID == nil else { return }
        playback.stop()
        retryingID = entry.id
        statusMessage = "Retrying…"
        retry(entry) { result in
            retryingID = nil
            switch result {
            case .success:
                showStatus("Updated")
            case let .failure(error):
                showStatus("Retry failed: \(error.localizedDescription)")
            }
        }
    }

    private func showStatus(_ message: String) {
        statusMessage = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            if statusMessage == message { statusMessage = nil }
        }
    }

    private func placeholder(_ text: String) -> some View {
        Text(text)
            .foregroundColor(.secondary)
            .multilineTextAlignment(.center)
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func copy(_ entries: [TranscriptEntry]) {
        guard !entries.isEmpty else { return }
        copyText(entries.map(\.text).joined(separator: "\n\n"))
    }

    private func copyText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        showStatus("Copied")
    }

    private func delete(_ ids: Set<UUID>) {
        if let playing = playback.playingID, ids.contains(playing) { playback.stop() }
        store.delete(ids: ids)
        selection.subtract(ids)
    }
}

private struct HistoryRow: View {
    let entry: TranscriptEntry
    let hasAudio: Bool
    let isPlaying: Bool
    let isRetrying: Bool
    let onTogglePlay: () -> Void
    let onRetry: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.text)
                    .lineLimit(3)
                    .textSelection(.enabled)
                if let raw = entry.rawText {
                    Text("Original: \(raw)")
                        .font(.callout)
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                        .textSelection(.enabled)
                }
                Text(details)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer(minLength: 4)
            if hasAudio {
                HStack(spacing: 4) {
                    Button(action: onTogglePlay) {
                        Image(systemName: isPlaying ? "stop.circle.fill" : "play.circle")
                    }
                    .buttonStyle(.borderless)
                    .help(isPlaying ? "Stop recording" : "Play recording")
                    if let onRetry {
                        if isRetrying {
                            ProgressView().controlSize(.small)
                        } else {
                            Button(action: onRetry) {
                                Image(systemName: "arrow.clockwise.circle")
                            }
                            .buttonStyle(.borderless)
                            .help("Retry transcription with current model & vocabulary")
                        }
                    }
                }
            }
        }
        .padding(.vertical, 3)
    }

    private var details: String {
        var parts = [Self.dateFormatter.string(from: entry.date)]
        if let app = entry.appName { parts.append(entry.pasted ? "pasted into \(app)" : app) }
        if !entry.pasted { parts.append("not pasted") }
        if entry.rawText != nil { parts.append("polished") }
        if let duration = entry.duration { parts.append(String(format: "%.1f s", duration)) }
        return parts.joined(separator: " · ")
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        f.doesRelativeDateFormatting = true
        return f
    }()
}
