import ApplicationServices
import Foundation
import os

private let learnLog = Logger(subsystem: "xyz.yuchenlin.afk", category: "learn")

/// A dictionary/alias suggestion learned from the user manually correcting a pasted transcript.
public struct EditSuggestion: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let term: String
    public let heard: String
    public let date: Date

    public init(id: UUID = UUID(), term: String, heard: String, date: Date = Date()) {
        self.id = id
        self.term = term
        self.heard = heard
        self.date = date
    }

    /// `Term = heard` when the mishearing differs beyond casing; otherwise just `Term`.
    public var aliasLine: String {
        if heard.isEmpty || heard.lowercased() == term.lowercased() {
            return term
        }
        return "\(term) = \(heard)"
    }
}

/// Extracts crisp term/alias corrections from what the user edited right after a paste.
public enum EditDiff {
    public struct Correction: Equatable, Sendable {
        public let heard: String
        public let corrected: String
    }

    /// Compares the field text right after paste (`before`) with the edited field (`after`),
    /// returning a correction only when the user replaced a short phrase that came from `pasted`.
    public static func extractCorrection(pasted: String, before: String, after: String) -> Correction? {
        guard before != after, !pasted.isEmpty else { return nil }

        let a = Array(before)
        let b = Array(after)

        // Longest common prefix & suffix.
        var pre = 0
        let minLen = min(a.count, b.count)
        while pre < minLen && a[pre] == b[pre] { pre += 1 }

        var suf = 0
        while suf < (minLen - pre) && a[a.count - 1 - suf] == b[b.count - 1 - suf] { suf += 1 }

        // Expand ASCII word boundaries outward so partial-word edits ("Botbench" → "BotBench",
        // "PNI" → "PII") yield complete words instead of single-letter fragments ("N" → "I").
        var aStart = pre
        var bStart = pre
        var aEnd = a.count - suf
        var bEnd = b.count - suf

        while aStart > 0 && bStart > 0 && isASCIIWord(a[aStart - 1]) && a[aStart - 1] == b[bStart - 1] {
            aStart -= 1
            bStart -= 1
        }
        while aEnd < a.count && bEnd < b.count && isASCIIWord(a[aEnd]) && a[aEnd] == b[bEnd] {
            aEnd += 1
            bEnd += 1
        }

        let heard = String(a[aStart..<aEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
        let corrected = String(b[bStart..<bEnd]).trimmingCharacters(in: .whitespacesAndNewlines)

        // Must be a real substitution (not pure insertion or pure deletion).
        guard !heard.isEmpty, !corrected.isEmpty, heard != corrected else { return nil }
        // Ignore pure punctuation or whitespace tweaks.
        let stripPunct: (String) -> String = { s in
            s.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || Polisher.isCJK($0) }
                .map(String.init).joined()
        }
        let heardCore = stripPunct(heard)
        let corrCore = stripPunct(corrected)
        guard !heardCore.isEmpty, !corrCore.isEmpty else { return nil }
        if heardCore == corrCore { return nil } // punctuation-only tweak

        // Keep only concise term-sized edits (not full-sentence rewrites).
        guard heard.count <= 32, corrected.count <= 32 else { return nil }
        guard !heard.contains(where: { "\n。！？!?".contains($0) }),
              !corrected.contains(where: { "\n。！？!?".contains($0) })
        else { return nil }
        guard heard.split(whereSeparator: \.isWhitespace).count <= 4,
              corrected.split(whereSeparator: \.isWhitespace).count <= 4
        else { return nil }

        // Ensure the replaced phrase was actually part of AFK's paste (and not >60% of a long paste).
        guard pasted.range(of: heard) != nil else { return nil }
        if pasted.count >= 16 && Double(heard.count) / Double(pasted.count) > 0.6 { return nil }

        return Correction(heard: heard, corrected: corrected)
    }

    private static func isASCIIWord(_ ch: Character) -> Bool {
        guard ch.isASCII else { return false }
        return ch.isLetter || ch.isNumber || ch == "_" || ch == "-"
    }
}

/// Persisted list of pending vocabulary suggestions learned from manual user edits.
@MainActor
public final class SuggestionStore: ObservableObject {
    public static let maxSuggestions = 20

    @Published public private(set) var items: [EditSuggestion] = []
    public let fileURL: URL

    public nonisolated static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AFK/suggestions.json")
    }

    public init(fileURL: URL = SuggestionStore.defaultURL) {
        self.fileURL = fileURL
        load()
    }

    @discardableResult
    public func record(heard: String, corrected: String, existingLexicon: LexiconStore) -> Bool {
        let termKey = corrected.lowercased()
        let heardKey = heard.lowercased()

        // Skip if this exact term + alias (or case-only term) is already covered in lexicon.
        let hasTerm = existingLexicon.terms.contains { $0.lowercased() == termKey }
        let hasAlias = heardKey == termKey || existingLexicon.replacements.contains {
            $0.pattern.lowercased() == heardKey && $0.replacement.lowercased() == termKey
        }
        if hasTerm && hasAlias { return false }

        // Skip if already pending.
        if items.contains(where: { $0.term.lowercased() == termKey && $0.heard.lowercased() == heardKey }) {
            return false
        }

        items.insert(EditSuggestion(term: corrected, heard: heard), at: 0)
        if items.count > Self.maxSuggestions {
            items = Array(items.prefix(Self.maxSuggestions))
        }
        save()
        learnLog.info("learned edit suggestion (\(heard.count, privacy: .public) → \(corrected.count, privacy: .public) chars)")
        return true
    }

    public func dismiss(id: UUID) {
        items.removeAll { $0.id == id }
        save()
    }

    public func clear() {
        items.removeAll()
        save()
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([EditSuggestion].self, from: data)
        else { return }
        items = decoded
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(items)
            try data.write(to: fileURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            learnLog.error("couldn't save suggestions: \(error.localizedDescription, privacy: .public)")
        }
    }
}

/// Watches the focused AX field briefly after a paste (up to 25 s) to detect manual fixes.
@MainActor
public final class EditWatcher {
    public var onCorrection: ((EditDiff.Correction) -> Void)?

    private var timer: Timer?
    private var landing: PasteLanding?
    private var startedAt = Date.distantPast
    private var lastObservedValue: String?
    private var lastEditAt: Date?
    private var missCount = 0

    private static let maxWatchSeconds: TimeInterval = 25
    private static let settleSeconds: TimeInterval = 3.0

    public init() {}

    public func watch(_ landing: PasteLanding) {
        finishNow()
        guard landing.element != nil, let initial = landing.valueAfterPaste, !initial.isEmpty else { return }
        self.landing = landing
        self.startedAt = Date()
        self.lastObservedValue = initial
        self.lastEditAt = nil
        self.missCount = 0
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
    }

    /// Stops watching and judges the latest observed edit (if any).
    public func finishNow() {
        timer?.invalidate()
        timer = nil
        defer {
            landing = nil
            lastObservedValue = nil
            lastEditAt = nil
            missCount = 0
        }
        guard let landing,
              let before = landing.valueAfterPaste,
              let after = lastObservedValue,
              before != after
        else { return }
        if let correction = EditDiff.extractCorrection(pasted: landing.pastedText, before: before, after: after) {
            onCorrection?(correction)
        }
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
        landing = nil
        lastObservedValue = nil
        lastEditAt = nil
        missCount = 0
    }

    private func poll() {
        guard let landing, let element = landing.element, let initial = landing.valueAfterPaste else {
            stop()
            return
        }
        let now = Date()
        if now.timeIntervalSince(startedAt) >= Self.maxWatchSeconds {
            finishNow()
            return
        }
        guard let current = TextInjector.readElementValue(element) else {
            missCount += 1
            if missCount >= 3 { finishNow() }
            return
        }
        missCount = 0
        if current != lastObservedValue {
            lastObservedValue = current
            lastEditAt = (current == initial) ? nil : now
        } else if let editedAt = lastEditAt, now.timeIntervalSince(editedAt) >= Self.settleSeconds {
            finishNow()
        }
    }
}
