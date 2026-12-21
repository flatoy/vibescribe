import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import ScreenCaptureKit
import Vision

/// A lightweight text snapshot of the active window, captured via Accessibility
/// when dictation starts so transcript cleanup can disambiguate names and terms.
struct ScreenContext: Equatable, Sendable {
    let appName: String
    let windowTitle: String
    let focusedText: String
    let surroundingText: String

    var isEmpty: Bool {
        appName.isEmpty && windowTitle.isEmpty && focusedText.isEmpty && surroundingText.isEmpty
    }

    /// Plain text representation suitable for feeding into a small LLM prompt.
    func promptText(maxCharacters: Int = 1_200) -> String {
        var parts: [String] = []
        if !appName.isEmpty {
            parts.append("App: \(appName)")
        }
        if !windowTitle.isEmpty {
            parts.append("Window: \(windowTitle)")
        }
        if !focusedText.isEmpty {
            parts.append("Focused field:\n\(focusedText)")
        }
        if !surroundingText.isEmpty {
            parts.append("Visible text:\n\(surroundingText)")
        }
        let joined = parts.joined(separator: "\n")
        return Self.truncated(joined, limit: maxCharacters)
    }

    /// Combined text used by vocabulary discovery.
    var vocabularySourceText: String {
        [windowTitle, focusedText, surroundingText]
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    static func truncated(_ text: String, limit: Int) -> String {
        guard limit > 0, text.count > limit else { return text }
        let end = text.index(text.startIndex, offsetBy: limit)
        return String(text[..<end])
    }
}

/// Reads plain text from the frontmost application using macOS Accessibility APIs.
/// Runs on a dedicated serial queue with a tight deadline and skips secure fields & sensitive apps.
enum ScreenContextReader {
    private static let queue = DispatchQueue(label: "VibeScribe.ScreenContext", qos: .userInitiated)
    private static let axTimeout: Float = 0.15
    private static let wallClockBudget: TimeInterval = 0.18
    private static let maxFocusedCharacters = 500
    private static let maxSurroundingCharacters = 800
    private static let maxVisitedNodes = 60

    private static let excludedBundlePrefixes: [String] = [
        "com.1password.",
        "com.agilebits.onepassword",
        "com.bitwarden.",
        "com.apple.Passwords",
        "com.apple.keychainaccess",
    ]

    static func isExcluded(bundleIdentifier: String?) -> Bool {
        guard let bundleIdentifier, !bundleIdentifier.isEmpty else { return false }
        return excludedBundlePrefixes.contains { bundleIdentifier.hasPrefix($0) }
    }

    static func capture(targetApp: NSRunningApplication?, allowOCR: Bool = true) async -> ScreenContext? {
        guard let targetApp,
              targetApp.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              !isExcluded(bundleIdentifier: targetApp.bundleIdentifier) else {
            return nil
        }
        let pid = targetApp.processIdentifier
        let appName = targetApp.localizedName ?? ""

        let axContext: ScreenContext?
        if AXIsProcessTrusted() {
            axContext = await withCheckedContinuation { continuation in
                queue.async {
                    continuation.resume(returning: readContext(pid: pid, appName: appName))
                }
            }
        } else {
            axContext = nil
        }

        // If Accessibility returned real body text, use it directly.
        if let axContext, !axContext.focusedText.isEmpty || !axContext.surroundingText.isEmpty {
            return axContext
        }

        // Fallback for GPU/canvas apps (like Alacritty, Ghostty, Google Docs) that expose no AX text:
        // capture the active window with ScreenCaptureKit and run on-device Apple Vision OCR.
        guard allowOCR, CGPreflightScreenCaptureAccess() else {
            return axContext
        }
        guard let ocrText = await captureWindowOCR(pid: pid), !ocrText.isEmpty else {
            return axContext
        }

        let context = ScreenContext(
            appName: axContext?.appName ?? appName.trimmed,
            windowTitle: axContext?.windowTitle ?? "",
            focusedText: "",
            surroundingText: ocrText
        )
        return context.isEmpty ? nil : context
    }

    private static func captureWindowOCR(pid: pid_t) async -> String? {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else {
            return nil
        }
        // Pick the largest on-screen normal window belonging to the target app.
        let matching = content.windows.filter { window in
            window.owningApplication?.processID == pid
                && window.isOnScreen
                && window.frame.width >= 100
                && window.frame.height >= 80
        }
        guard let targetWindow = matching.max(by: { ($0.frame.width * $0.frame.height) < ($1.frame.width * $1.frame.height) }) else {
            return nil
        }

        let filter = SCContentFilter(desktopIndependentWindow: targetWindow)
        let config = SCStreamConfiguration()
        let scale = min(1.0, 1600.0 / max(1.0, targetWindow.frame.width))
        config.width = max(1, Int(targetWindow.frame.width * scale))
        config.height = max(1, Int(targetWindow.frame.height * scale))
        config.showsCursor = false

        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) else {
            return nil
        }

        return await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: recognizeText(in: image))
            }
        }
    }

    private static func recognizeText(in image: CGImage) -> String? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.usesLanguageCorrection = false

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }

        guard let observations = request.results, !observations.isEmpty else { return nil }
        // Vision coordinates have y=0 at the bottom; sort top-to-bottom so we can take the bottom
        // lines (most recent terminal output & active prompt).
        let ordered = observations.sorted { $0.boundingBox.midY > $1.boundingBox.midY }
        let lines = ordered.compactMap { $0.topCandidates(1).first?.string.trimmed }.filter { !$0.isEmpty }
        guard !lines.isEmpty else { return nil }

        let joined = lines.joined(separator: "\n")
        if joined.count > maxSurroundingCharacters {
            let start = joined.index(joined.endIndex, offsetBy: -maxSurroundingCharacters)
            return String(joined[start...])
        }
        return joined
    }

    private static func readContext(pid: pid_t, appName: String) -> ScreenContext? {
        let deadline = CFAbsoluteTimeGetCurrent() + wallClockBudget
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, axTimeout)

        let focusedWindow = elementAttribute(kAXFocusedWindowAttribute as CFString, of: appElement)
        if let focusedWindow {
            AXUIElementSetMessagingTimeout(focusedWindow, axTimeout)
        }
        let windowTitle = focusedWindow.flatMap { stringAttribute(kAXTitleAttribute as CFString, of: $0) }?.trimmed ?? ""

        let focusedElement = elementAttribute(kAXFocusedUIElementAttribute as CFString, of: appElement)
        if let focusedElement {
            AXUIElementSetMessagingTimeout(focusedElement, axTimeout)
        }
        let focusedText = focusedElement.flatMap { readFocusedText(from: $0) } ?? ""

        let surroundingText: String
        if let focusedWindow, CFAbsoluteTimeGetCurrent() < deadline {
            surroundingText = readSurroundingText(in: focusedWindow, excluding: focusedElement, deadline: deadline)
        } else {
            surroundingText = ""
        }

        let context = ScreenContext(
            appName: appName.trimmed,
            windowTitle: windowTitle,
            focusedText: focusedText,
            surroundingText: surroundingText
        )
        return context.isEmpty ? nil : context
    }

    /// Returns `false` if the element is a password/secure field OR if its role could not be read.
    private static func isSafeToRead(_ element: AXUIElement) -> Bool {
        var roleValue: CFTypeRef?
        let roleStatus = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleValue)
        guard roleStatus == .success, let role = roleValue as? String else {
            return false
        }
        if role.localizedCaseInsensitiveContains("secure") {
            return false
        }
        if let subrole = stringAttribute(kAXSubroleAttribute as CFString, of: element) {
            if subrole == (kAXSecureTextFieldSubrole as String)
                || subrole.localizedCaseInsensitiveContains("secure")
                || subrole.localizedCaseInsensitiveContains("password") {
                return false
            }
        }
        return true
    }

    private static func readFocusedText(from element: AXUIElement) -> String? {
        guard isSafeToRead(element) else { return nil }

        if let selected = stringAttribute(kAXSelectedTextAttribute as CFString, of: element)?.trimmed,
           !selected.isEmpty {
            return ScreenContext.truncated(selected, limit: maxFocusedCharacters)
        }

        // Prefer a bounded range around the caret so large editors don't copy megabytes over IPC.
        if let caretSnippet = readTextAroundCaret(from: element)?.trimmed, !caretSnippet.isEmpty {
            return ScreenContext.truncated(caretSnippet, limit: maxFocusedCharacters)
        }

        guard let value = stringAttribute(kAXValueAttribute as CFString, of: element)?.trimmed,
              !value.isEmpty else {
            return nil
        }

        if value.count > maxFocusedCharacters {
            let start = value.index(value.endIndex, offsetBy: -maxFocusedCharacters)
            return String(value[start...])
        }
        return value
    }

    private static func readTextAroundCaret(from element: AXUIElement) -> String? {
        var rangeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
              let rangeRef,
              CFGetTypeID(rangeRef) == AXValueGetTypeID() else {
            return nil
        }
        var selectedRange = CFRange(location: 0, length: 0)
        guard AXValueGetValue(rangeRef as! AXValue, .cfRange, &selectedRange) else {
            return nil
        }

        let half = maxFocusedCharacters / 2
        let start = max(0, selectedRange.location - half)
        var length = maxFocusedCharacters
        if let totalChars = intAttribute(kAXNumberOfCharactersAttribute as CFString, of: element) {
            length = max(0, min(length, totalChars - start))
        }
        guard length > 0 else { return nil }

        var slice = CFRange(location: start, length: length)
        guard let sliceValue = AXValueCreate(.cfRange, &slice) else { return nil }
        var textRef: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXStringForRangeParameterizedAttribute as CFString,
            sliceValue,
            &textRef
        ) == .success,
              let text = textRef as? String else {
            return nil
        }
        return text
    }

    private static func readSurroundingText(
        in window: AXUIElement,
        excluding focused: AXUIElement?,
        deadline: CFAbsoluteTime
    ) -> String {
        var queue: [AXUIElement] = [window]
        var index = 0
        var snippets: [String] = []
        var seen = Set<String>()
        var totalChars = 0

        while index < queue.count,
              index < maxVisitedNodes,
              totalChars < maxSurroundingCharacters,
              CFAbsoluteTimeGetCurrent() < deadline {
            let node = queue[index]
            index += 1
            AXUIElementSetMessagingTimeout(node, axTimeout)

            if let focused, CFEqual(node, focused) {
                continue
            }
            guard isSafeToRead(node) else {
                continue
            }

            let role = stringAttribute(kAXRoleAttribute as CFString, of: node) ?? ""
            if role == (kAXStaticTextRole as String)
                || role == (kAXTextAreaRole as String)
                || role == (kAXTextFieldRole as String)
                || role == "AXHeading" {
                let candidate = stringAttribute(kAXValueAttribute as CFString, of: node)?.trimmed
                    ?? stringAttribute(kAXTitleAttribute as CFString, of: node)?.trimmed
                if let candidate, candidate.count >= 2, seen.insert(candidate).inserted {
                    let remaining = maxSurroundingCharacters - totalChars
                    let clipped = ScreenContext.truncated(candidate, limit: remaining)
                    snippets.append(clipped)
                    totalChars += clipped.count + 1
                }
            }

            if queue.count < maxVisitedNodes,
               CFAbsoluteTimeGetCurrent() < deadline,
               let children = arrayAttribute(kAXChildrenAttribute as CFString, of: node) {
                for child in children.prefix(maxVisitedNodes - queue.count) {
                    queue.append(child)
                }
            }
        }

        return snippets.joined(separator: "\n")
    }

    private static func elementAttribute(_ attribute: CFString, of element: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success,
              let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        return (value as! AXUIElement)
    }

    private static func stringAttribute(_ attribute: CFString, of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success,
              let string = value as? String else {
            return nil
        }
        return string
    }

    private static func intAttribute(_ attribute: CFString, of element: AXUIElement) -> Int? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success,
              let number = value as? NSNumber else {
            return nil
        }
        return number.intValue
    }

    private static func arrayAttribute(_ attribute: CFString, of element: AXUIElement) -> [AXUIElement]? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success,
              let raw = value as? [Any] else {
            return nil
        }
        return raw.compactMap { item in
            let ref = item as CFTypeRef
            guard CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
            return (ref as! AXUIElement)
        }
    }
}
