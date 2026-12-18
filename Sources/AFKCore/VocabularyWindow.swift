import AppKit
import SwiftUI

/// Editor for the custom vocabulary (one term per line, plus optional `Term = alias1, alias2`),
/// with a banner of suggestions learned automatically from manual post-paste edits.
@MainActor
public final class VocabularyWindowController: NSObject, NSWindowDelegate {
    /// Called with the saved vocabulary.
    public var onSave: ((LexiconStore) -> Void)?

    private let suggestions: SuggestionStore
    private let model = VocabularyEditorModel()
    private var window: NSWindow?

    public init(suggestions: SuggestionStore? = nil) {
        self.suggestions = suggestions ?? SuggestionStore()
        super.init()
        model.save = { [weak self] in self?.save() }
        model.cancel = { [weak self] in self?.window?.close() }
        model.applyLine = { [weak self] line, suggestionID in
            self?.acceptSuggestion(line: line, id: suggestionID)
        }
    }

    public func show() {
        if window == nil { window = makeWindow() }
        model.text = VocabularyStore.loadText()
        model.error = nil
        window?.center()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    private func acceptSuggestion(line: String, id: UUID) {
        var current = model.text
        if !current.isEmpty && !current.hasSuffix("\n") { current += "\n" }
        current += line + "\n"
        model.text = current
        suggestions.dismiss(id: id)
        do {
            try VocabularyStore.save(model.text)
            onSave?(LexiconStore(from: model.text))
        } catch {
            model.error = "Couldn't save: \(error.localizedDescription)"
        }
    }

    private func save() {
        do {
            try VocabularyStore.save(model.text)
            onSave?(LexiconStore(from: model.text))
            window?.close()
        } catch {
            model.error = "Couldn't save: \(error.localizedDescription)"
        }
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 600),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "AFK Vocabulary"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 440, height: 400)
        window.contentView = NSHostingView(rootView: VocabularyEditorView(model: model, suggestions: suggestions))
        window.delegate = self
        return window
    }
}

@MainActor
final class VocabularyEditorModel: ObservableObject {
    @Published var text = ""
    @Published var error: String?
    var save: () -> Void = {}
    var cancel: () -> Void = {}
    var applyLine: (String, UUID) -> Void = { _, _ in }

    var lexicon: LexiconStore { LexiconStore(from: text) }
}

private struct VocabularyEditorView: View {
    @ObservedObject var model: VocabularyEditorModel
    @ObservedObject var suggestions: SuggestionStore

    var body: some View {
        let lexicon = model.lexicon
        VStack(alignment: .leading, spacing: 10) {
            Text("Custom Vocabulary")
                .font(.headline)
            Text("One word or phrase per line: names, product terms, jargon (e.g. GRPO, PyTorch, 宇辰). Optional mishearing aliases: `PyTorch = pie torch, buy torch`. The first \(LexiconStore.maxKeyTerms) terms go to Grok STT (API limit); up to \(LexiconStore.maxPolishTerms) terms and all aliases are used by Polish. Lines starting with # are comments. Syncs with iPhone via iCloud.")
                .font(.callout)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if !suggestions.items.isEmpty {
                GroupBox(label: Text("Learned from your edits (\(suggestions.items.count))").font(.caption).fontWeight(.semibold)) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(suggestions.items.prefix(5)) { item in
                            HStack(spacing: 6) {
                                Text("\(item.heard) → \(item.term)")
                                    .font(.system(size: 12, design: .monospaced))
                                    .lineLimit(1)
                                Spacer()
                                if item.heard.lowercased() != item.term.lowercased() {
                                    Button("+ Alias") { model.applyLine(item.aliasLine, item.id) }
                                        .controlSize(.small)
                                }
                                Button("+ Term") { model.applyLine(item.term, item.id) }
                                    .controlSize(.small)
                                Button {
                                    suggestions.dismiss(id: item.id)
                                } label: {
                                    Image(systemName: "xmark")
                                }
                                .buttonStyle(.borderless)
                                .help("Dismiss suggestion")
                            }
                        }
                    }
                    .padding(4)
                }
            }

            TextEditor(text: $model.text)
                .font(.system(size: 13, design: .monospaced))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.3)))

            VStack(alignment: .leading, spacing: 2) {
                let aliasNote = lexicon.replacements.isEmpty ? "" : " · \(lexicon.replacements.count) alias rules"
                Text("\(lexicon.terms.count) terms (first \(lexicon.keyTermsForStt.count)/\(LexiconStore.maxKeyTerms) → STT · \(lexicon.termsForPolish.count)/\(LexiconStore.maxPolishTerms) → Polish\(aliasNote))")
                    .monospacedDigit()
                if !lexicon.tooLongTerms.isEmpty {
                    Text("Over \(LexiconStore.maxTermLength) characters, skipped for STT: \(lexicon.tooLongTerms.joined(separator: ", "))")
                        .foregroundColor(.orange)
                        .lineLimit(2)
                }
                if lexicon.overLimitCount > 0 {
                    Text("\(lexicon.overLimitCount) term(s) past the first \(LexiconStore.maxKeyTerms) are used by Polish only (xAI STT caps key terms at \(LexiconStore.maxKeyTerms))")
                        .foregroundColor(.secondary)
                }
                if let error = model.error {
                    Text(error).foregroundColor(.red)
                }
            }
            .font(.caption)

            HStack {
                Button("Reset to Examples") {
                    model.text = VocabularyStore.bundledText ?? ""
                }
                .disabled(VocabularyStore.bundledText == nil)
                Spacer()
                Button("Cancel", action: model.cancel)
                    .keyboardShortcut(.cancelAction)
                Button("Save", action: model.save)
                    .keyboardShortcut("s", modifiers: .command)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(16)
        .frame(minWidth: 440, minHeight: 400)
    }
}
