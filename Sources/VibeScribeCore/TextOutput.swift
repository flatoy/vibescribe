import AppKit
import ApplicationServices
import Carbon

enum OutputResult: Equatable {
    case pasted
    case copied
}

/// Puts a transcript into the active app, or on the clipboard.
@MainActor
final class TextOutput {
    /// Marks VibeScribe's own synthetic paste events so HotkeyListener ignores them.
    nonisolated static let syntheticEventTag: Int64 = 0x5653_4352

    private let preferences: Preferences
    private let logger: Logger
    private let clipboardRestoreDelay: TimeInterval = 0.25
    /// Brief spacing when two pipelined transcripts finish back-to-back so the target app
    /// reads the first transcript from the pasteboard before the second overwrites it.
    private let minimumPasteSpacing: TimeInterval = 0.12

    private var savedSnapshot: PasteboardSnapshot?
    private var expectedChangeCount: Int?
    private var restoreWork: DispatchWorkItem?
    private var pendingPastes: [String] = []
    private var flushPasteWork: DispatchWorkItem?
    private var lastPasteTime: TimeInterval = -.infinity

    init(preferences: Preferences, logger: Logger) {
        self.preferences = preferences
        self.logger = logger
    }

    @discardableResult
    func deliver(_ text: String) -> OutputResult {
        let pasteboard = NSPasteboard.general
        let canPaste = preferences.outputMode == .paste && PasteAccess.isGranted
        guard canPaste else {
            cancelPendingRestore()
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            if preferences.outputMode == .paste {
                logger.append("Paste skipped: Accessibility not granted. Copied instead.", level: .warning)
            } else {
                logger.append("Transcript copied to the clipboard.", level: .info)
            }
            return .copied
        }

        // Preserve the user's pre-dictation clipboard across overlapping rapid pastes.
        if preferences.restoreClipboard, savedSnapshot == nil {
            savedSnapshot = PasteboardSnapshot(pasteboard: pasteboard)
        }
        restoreWork?.cancel()
        restoreWork = nil

        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - lastPasteTime
        if pendingPastes.isEmpty && elapsed >= minimumPasteSpacing {
            return performPaste(text, on: pasteboard)
        }

        pendingPastes.append(text)
        scheduleFlushPaste(after: max(minimumPasteSpacing - elapsed, 0.02))
        return .pasted
    }

    func copy(_ text: String) {
        cancelPendingRestore()
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    @discardableResult
    private func performPaste(_ text: String, on pasteboard: NSPasteboard) -> OutputResult {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        expectedChangeCount = pasteboard.changeCount

        // Use a private event source so physically held modifiers (e.g. Option for the next
        // pipelined dictation) do not leak into the synthetic Cmd+V keystroke.
        guard let source = CGEventSource(stateID: .privateState) else {
            logger.append("Could not create a keyboard event to paste. The transcript is on the clipboard.", level: .error)
            cancelPendingRestore()
            return .copied
        }
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true)
        keyDown?.flags = .maskCommand
        keyDown?.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false)
        keyUp?.flags = .maskCommand
        keyUp?.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
        keyDown?.post(tap: .cghidEventTap)
        keyUp?.post(tap: .cghidEventTap)
        lastPasteTime = ProcessInfo.processInfo.systemUptime
        logger.append("Pasted into the active app.", level: .info)

        if savedSnapshot != nil, pendingPastes.isEmpty {
            scheduleRestore(to: pasteboard)
        }
        return .pasted
    }

    private func scheduleFlushPaste(after delay: TimeInterval) {
        guard flushPasteWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.flushPasteWork = nil
                guard !self.pendingPastes.isEmpty else { return }
                let next = self.pendingPastes.removeFirst()
                self.performPaste(next, on: NSPasteboard.general)
                if !self.pendingPastes.isEmpty {
                    self.scheduleFlushPaste(after: self.minimumPasteSpacing)
                }
            }
        }
        flushPasteWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func scheduleRestore(to pasteboard: NSPasteboard) {
        restoreWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.restoreWork = nil
                guard self.pendingPastes.isEmpty, let snapshot = self.savedSnapshot else { return }
                // Only restore if the user has not copied something else in the meantime.
                if let expected = self.expectedChangeCount, pasteboard.changeCount == expected {
                    snapshot.restore(to: pasteboard)
                }
                self.savedSnapshot = nil
                self.expectedChangeCount = nil
            }
        }
        restoreWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + clipboardRestoreDelay, execute: work)
    }

    private func cancelPendingRestore() {
        restoreWork?.cancel()
        restoreWork = nil
        savedSnapshot = nil
        expectedChangeCount = nil
    }
}

private struct PasteboardSnapshot {
    private let items: [[NSPasteboard.PasteboardType: Data]]

    init(pasteboard: NSPasteboard) {
        items = pasteboard.pasteboardItems?.map { item in
            var dataByType: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    dataByType[type] = data
                }
            }
            return dataByType
        } ?? []
    }

    func restore(to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        guard !items.isEmpty else { return }
        let restoredItems = items.map { dataByType -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in dataByType {
                item.setData(data, forType: type)
            }
            return item
        }
        pasteboard.writeObjects(restoredItems)
    }
}
