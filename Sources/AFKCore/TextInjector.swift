import AppKit
import ApplicationServices
import Carbon

/// Where a paste landed, handed to `EditWatcher` to learn manual corrections.
public struct PasteLanding: @unchecked Sendable {
    public let element: AXUIElement?
    public let pastedText: String
    public let valueAfterPaste: String?
    public let insertionRange: NSRange?
}

/// Outcome of a clipboard + ⌘V paste attempt.
public enum PasteOutcome: @unchecked Sendable {
    case pasted(PasteLanding)
    /// AX confirmed the focused field did not change after ⌘V; text stays on clipboard.
    case unconfirmed
}

/// Clipboard + ⌘V insert with CJK IME swap dance, full multi-type clipboard snapshot,
/// `changeCount` ownership check, and Accessibility paste verification.
/// Adapted from Scribe (MIT): https://github.com/xiangst0816/scribe
public final class TextInjector {
    public init() {}

    /// All representations of every item currently on a pasteboard.
    public struct PasteboardSnapshot {
        public let items: [[(NSPasteboard.PasteboardType, Data)]]

        public init(pasteboard: NSPasteboard) {
            var captured: [[(NSPasteboard.PasteboardType, Data)]] = []
            for item in pasteboard.pasteboardItems ?? [] {
                var reps: [(NSPasteboard.PasteboardType, Data)] = []
                for type in item.types {
                    if let data = item.data(forType: type) {
                        reps.append((type, data))
                    }
                }
                if !reps.isEmpty { captured.append(reps) }
            }
            self.items = captured
        }

        public func restore(to pasteboard: NSPasteboard) {
            pasteboard.clearContents()
            guard !items.isEmpty else { return }
            let newItems: [NSPasteboardItem] = items.map { reps in
                let item = NSPasteboardItem()
                for (type, data) in reps {
                    item.setData(data, forType: type)
                }
                return item
            }
            pasteboard.writeObjects(newItems)
        }
    }

    public func paste(_ text: String, completion: (@MainActor @Sendable (PasteOutcome) -> Void)? = nil) {
        guard !text.isEmpty else { return }

        let pasteboard = NSPasteboard.general
        let snapshot = PasteboardSnapshot(pasteboard: pasteboard)
        let focusedBefore = Self.focusedElementSnapshot()

        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        let ownedChangeCount = pasteboard.changeCount

        let originalSource = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
        let needSwitch = !isASCIICapable(originalSource)
        if needSwitch, let asciiSource = findASCIICapableSource() {
            TISSelectInputSource(asciiSource)
            usleep(50_000)
        }

        let source = CGEventSource(stateID: .combinedSessionState)
        let vKeyCode: CGKeyCode = 0x09
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: true)
        keyDown?.flags = .maskCommand
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: false)
        keyUp?.flags = .maskCommand
        keyDown?.post(tap: .cgAnnotatedSessionEventTap)
        keyUp?.post(tap: .cgAnnotatedSessionEventTap)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            if needSwitch {
                TISSelectInputSource(originalSource)
            }
            let after = focusedBefore.element.map { Self.readElementState($0) }
            let confirmed: Bool
            if let beforeVal = focusedBefore.value, let afterVal = after?.value {
                // Readable field: confirm value or selection changed (or secure input blocked it).
                let caretChanged = focusedBefore.range != after?.range
                confirmed = (afterVal != beforeVal) || caretChanged
            } else {
                // Opaque element (Terminal, WebView, Electron): trust ⌘V succeeded.
                confirmed = true
            }

            if !confirmed {
                // Leave the transcript on the clipboard so the user can press ⌘V manually.
                completion?(.unconfirmed)
                return
            }

            let insertionRange: NSRange? = {
                guard let afterVal = after?.value else { return nil }
                if let beforeRange = focusedBefore.range {
                    let nsTextLen = (text as NSString).length
                    let nsValLen = (afterVal as NSString).length
                    let loc = min(beforeRange.location, nsValLen)
                    let len = min(nsTextLen, max(0, nsValLen - loc))
                    return NSRange(location: loc, length: len)
                }
                let r = (afterVal as NSString).range(of: text, options: .backwards)
                return r.location == NSNotFound ? nil : r
            }()

            let landing = PasteLanding(
                element: focusedBefore.element,
                pastedText: text,
                valueAfterPaste: after?.value,
                insertionRange: insertionRange
            )
            completion?(.pasted(landing))

            // Restore the previous clipboard only if nothing else wrote to it meanwhile.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                guard pasteboard.changeCount == ownedChangeCount else { return }
                snapshot.restore(to: pasteboard)
            }
        }
    }

    // MARK: - Accessibility inspection

    private struct ElementSnapshot {
        let element: AXUIElement?
        let value: String?
        let range: NSRange?
    }

    private static func focusedElementSnapshot() -> ElementSnapshot {
        let system = AXUIElementCreateSystemWide()
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &ref) == .success,
              let ref
        else {
            return ElementSnapshot(element: nil, value: nil, range: nil)
        }
        // AXUIElement is a CFTypeRef; verify type ID before bridging.
        guard CFGetTypeID(ref) == AXUIElementGetTypeID() else {
            return ElementSnapshot(element: nil, value: nil, range: nil)
        }
        let element = unsafeBitCast(ref, to: AXUIElement.self)
        let state = readElementState(element)
        return ElementSnapshot(element: element, value: state.value, range: state.range)
    }

    static func readElementValue(_ element: AXUIElement) -> String? {
        var valRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &valRef) == .success,
              let str = valRef as? String
        else { return nil }
        return str
    }

    private static func readElementState(_ element: AXUIElement) -> (value: String?, range: NSRange?) {
        let value = readElementValue(element)
        var rangeRef: CFTypeRef?
        var nsRange: NSRange?
        if AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
           let rangeRef,
           CFGetTypeID(rangeRef) == AXValueGetTypeID() {
            let axVal = unsafeBitCast(rangeRef, to: AXValue.self)
            var cfRange = CFRange(location: 0, length: 0)
            if AXValueGetValue(axVal, .cfRange, &cfRange) {
                nsRange = NSRange(location: cfRange.location, length: cfRange.length)
            }
        }
        return (value, nsRange)
    }

    // MARK: - Keyboard input source

    private func isASCIICapable(_ source: TISInputSource) -> Bool {
        guard let ptr = TISGetInputSourceProperty(source, kTISPropertyInputSourceIsASCIICapable) else {
            return false
        }
        let value = Unmanaged<CFBoolean>.fromOpaque(ptr).takeUnretainedValue()
        return CFBooleanGetValue(value)
    }

    private func findASCIICapableSource() -> TISInputSource? {
        let criteria = [
            kTISPropertyInputSourceIsASCIICapable: true,
            kTISPropertyInputSourceIsEnabled: true,
        ] as CFDictionary
        guard let sourceList = TISCreateInputSourceList(criteria, false)?.takeRetainedValue() as? [TISInputSource] else {
            return nil
        }
        for source in sourceList {
            if let idPtr = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) {
                let id = Unmanaged<CFString>.fromOpaque(idPtr).takeUnretainedValue() as String
                if id == "com.apple.keylayout.ABC" || id == "com.apple.keylayout.US" {
                    return source
                }
            }
        }
        return sourceList.first
    }
}
