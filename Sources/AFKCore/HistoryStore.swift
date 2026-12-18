import Foundation
import os

private let historyLog = Logger(subsystem: "xyz.yuchenlin.afk", category: "history")

public struct TranscriptEntry: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let date: Date
    public let text: String
    /// The unpolished transcript, when `text` was polished from it.
    public let rawText: String?
    /// Seconds of audio recorded.
    public let duration: TimeInterval?
    /// App that was frontmost when the transcript arrived (where it was pasted).
    public let appName: String?
    public let pasted: Bool
    /// Optional WAV filename under the history recordings folder (for replay & Retry).
    public let audioFileName: String?

    public init(
        id: UUID = UUID(),
        date: Date = Date(),
        text: String,
        rawText: String? = nil,
        duration: TimeInterval? = nil,
        appName: String? = nil,
        pasted: Bool,
        audioFileName: String? = nil
    ) {
        self.id = id
        self.date = date
        self.text = text
        self.rawText = rawText
        self.duration = duration
        self.appName = appName
        self.pasted = pasted
        self.audioFileName = audioFileName
    }
}

/// Every transcript, newest first, persisted as JSON (mode 600) on each change,
/// with rolling WAV retention for the latest recordings so entries can be replayed or retried.
@MainActor
public final class HistoryStore: ObservableObject {
    public static let maxSavedRecordings = 50

    @Published public private(set) var entries: [TranscriptEntry] = []
    public let fileURL: URL
    public let recordingsDirectory: URL

    public nonisolated static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AFK/history.json")
    }

    public init(fileURL: URL = HistoryStore.defaultURL) {
        self.fileURL = fileURL
        self.recordingsDirectory = fileURL.deletingLastPathComponent().appendingPathComponent("recordings", isDirectory: true)
        load()
    }

    public func add(_ entry: TranscriptEntry) {
        entries.insert(entry, at: 0)
        pruneOldRecordings()
        save()
    }

    /// Replaces an existing entry in place (e.g. after Retry re-transcribes its saved audio).
    public func update(_ entry: TranscriptEntry) {
        guard let idx = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        entries[idx] = entry
        save()
    }

    public func delete(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        for entry in entries where ids.contains(entry.id) {
            removeRecordingFile(entry.audioFileName)
        }
        entries.removeAll { ids.contains($0.id) }
        save()
    }

    public func clear() {
        for entry in entries {
            removeRecordingFile(entry.audioFileName)
        }
        entries.removeAll()
        save()
    }

    /// Persists 16 kHz mono PCM16 as a private WAV file (mode 600) for replay/retry.
    @discardableResult
    public func saveRecording(pcm16: Data, for entryID: UUID, sampleRate: Int = AudioRecorder.sampleRate) -> String? {
        guard pcm16.count > sampleRate * 2 / 5 else { return nil }
        let fileName = "\(entryID.uuidString).wav"
        let url = recordingsDirectory.appendingPathComponent(fileName)
        do {
            try FileManager.default.createDirectory(at: recordingsDirectory, withIntermediateDirectories: true)
            let wav = OpenAITranscriber.wav(pcm16: pcm16, sampleRate: sampleRate)
            try wav.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return fileName
        } catch {
            historyLog.error("couldn't save recording \(fileName, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Returns the existing WAV file URL for `entry`, or nil if absent/pruned.
    public func recordingURL(for entry: TranscriptEntry) -> URL? {
        guard let name = entry.audioFileName else { return nil }
        let url = recordingsDirectory.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Reads raw 16 kHz mono PCM16 back out of a saved WAV recording (strips the 44-byte RIFF header).
    public func loadRecordingPCM(for entry: TranscriptEntry) -> Data? {
        guard let url = recordingURL(for: entry), let data = try? Data(contentsOf: url), data.count > 44 else {
            return nil
        }
        return Data(data.dropFirst(44))
    }

    private func pruneOldRecordings() {
        var kept = 0
        for i in entries.indices {
            guard let name = entries[i].audioFileName else { continue }
            if kept < Self.maxSavedRecordings {
                kept += 1
            } else {
                removeRecordingFile(name)
                let e = entries[i]
                entries[i] = TranscriptEntry(
                    id: e.id, date: e.date, text: e.text, rawText: e.rawText,
                    duration: e.duration, appName: e.appName, pasted: e.pasted, audioFileName: nil
                )
            }
        }
    }

    private func removeRecordingFile(_ name: String?) {
        guard let name else { return }
        try? FileManager.default.removeItem(at: recordingsDirectory.appendingPathComponent(name))
    }

    /// Case- and accent-insensitive match on the text, original text, or app name; empty query returns all.
    public func search(_ query: String) -> [TranscriptEntry] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return entries }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        return entries.filter {
            $0.text.range(of: q, options: options) != nil
                || ($0.rawText?.range(of: q, options: options) != nil)
                || ($0.appName?.range(of: q, options: options) != nil)
        }
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        do {
            entries = try Self.decoder.decode([TranscriptEntry].self, from: data)
                .sorted { $0.date > $1.date }
        } catch {
            // Keep the unreadable file instead of overwriting it on the next save.
            let stamp = Int(Date().timeIntervalSince1970)
            let aside = fileURL.deletingLastPathComponent()
                .appendingPathComponent("history-unreadable-\(stamp).json")
            try? FileManager.default.moveItem(at: fileURL, to: aside)
            historyLog.error("history unreadable, moved to \(aside.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    private func save() {
        do {
            let dir = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Self.encoder.encode(entries).write(to: fileURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            historyLog.error("couldn't save history: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// ISO 8601 with milliseconds, so entries round-trip exactly and keep their order.
    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            try container.encode(f.string(from: date))
        }
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let raw = try decoder.singleValueContainer().decode(String.self)
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = f.date(from: raw) { return date }
            f.formatOptions = [.withInternetDateTime]
            if let date = f.date(from: raw) { return date }
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Bad date \(raw)"))
        }
        return d
    }()
}
