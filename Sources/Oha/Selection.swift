import AppKit
import ApplicationServices

/// Reads the text currently selected in the frontmost app.
enum Selection {
    /// Text selected in one of Oha's own windows (the setup window's sample sentence).
    @MainActor
    static func inOwnWindow() -> String? {
        guard NSApp.isActive, let view = NSApp.keyWindow?.firstResponder as? NSTextView else { return nil }
        let range = view.selectedRange()
        guard range.length > 0, let text = view.string as NSString? else { return nil }
        return text.substring(with: range)
    }

    /// Fast path: ask the focused element through the Accessibility API. No side effects.
    static func viaAccessibility() -> String? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.25)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID()
        else { return nil }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(focused as! AXUIElement, kAXSelectedTextAttribute as CFString, &value) == .success,
              let text = value as? String
        else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Fallback for apps that don't expose their selection: press Cmd+C, read the
    /// clipboard, then put the previous clipboard contents back.
    @MainActor
    static func viaCopy() async -> String? {
        let board = NSPasteboard.general
        let saved = Clipboard.snapshot(board)
        let before = board.changeCount

        let source = CGEventSource(stateID: .combinedSessionState)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: 8, keyDown: down)   // 8 = C
            event?.flags = .maskCommand
            event?.post(tap: .cgAnnotatedSessionEventTap)
        }

        var text: String?
        for _ in 0..<40 {
            try? await Task.sleep(for: .milliseconds(8))
            if board.changeCount != before {
                text = board.string(forType: .string)
                break
            }
        }
        if board.changeCount != before {
            Clipboard.restore(saved, to: board)
        }
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty ?? true) ? nil : trimmed
    }
}
