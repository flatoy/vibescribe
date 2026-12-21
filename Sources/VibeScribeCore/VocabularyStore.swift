import AppKit
import Foundation

struct VocabularyEntry: Codable, Identifiable, Equatable, Sendable {
    var term: String
    var seenCount: Int
    var apps: [String]
    var lastSeen: Date

    var id: String { term.lowercased() }
}

/// Extracts likely domain terms, product names, acronyms, and proper nouns from
/// screen text while filtering out ordinary dictionary words and UI noise.
enum VocabularyExtractor {
    private static let ignoredWords: Set<String> = [
        "http", "https", "www", "com", "org", "net", "html", "json", "yaml", "toml",
        "utf", "true", "false", "null", "nil", "none", "todo", "fixme", "note",
        "ok", "am", "pm", "id", "ui", "ux", "os", "pm", "pr", "db", "io",
        "file", "edit", "view", "window", "help", "search", "settings", "preferences",
        "cancel", "save", "delete", "close", "open", "copy", "paste", "undo", "redo",
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "january", "february", "march", "april", "may", "june", "july", "august",
        "september", "october", "november", "december",
        "today", "yesterday", "tomorrow", "untitled", "inbox", "drafts", "sent",
        "the", "and", "for", "with", "from", "this", "that", "have", "will", "you", "your",
        "submit", "new", "all", "back", "next", "done", "more", "less", "show", "hide",
    ]

    /// Extracts unique candidate vocabulary terms from `text`.
    /// `isKnownWord` defaults to checking macOS's English dictionary via `NSSpellChecker`.
    static func extractTerms(
        from text: String,
        isKnownWord: ((String) -> Bool)? = nil
    ) -> [String] {
        guard !text.isEmpty else { return [] }
        let dictionaryCheck = isKnownWord ?? defaultDictionaryCheck

        var bestCasingByKey: [String: String] = [:]
        var orderedKeys: [String] = []

        // Split into rough whitespace-separated chunks first so URLs, emails, and file paths
        // can be discarded whole before word-level extraction.
        let lines = text.components(separatedBy: .newlines)
        for line in lines {
            let chunks = line.split(whereSeparator: { $0.isWhitespace })
            var sentenceStart = true
            for rawChunk in chunks {
                let chunk = String(rawChunk)
                let endsSentence = chunk.last.map { ".!?:".contains($0) } ?? false
                defer { sentenceStart = endsSentence }

                if isURLOrPathOrEmail(chunk) { continue }

                let token = trimPunctuation(chunk)
                guard isEligibleToken(token) else { continue }

                let key = token.lowercased()
                if ignoredWords.contains(key) { continue }

                let keep: Bool
                if isCamelOrMixedCase(token) {
                    keep = true
                } else if isAcronym(token) {
                    keep = true
                } else if !sentenceStart && isTitleCase(token) {
                    keep = true
                } else if !dictionaryCheck(key) {
                    keep = true
                } else {
                    keep = false
                }

                guard keep else { continue }
                if let existing = bestCasingByKey[key] {
                    if casingScore(token) > casingScore(existing) {
                        bestCasingByKey[key] = token
                    }
                } else {
                    bestCasingByKey[key] = token
                    orderedKeys.append(key)
                }
            }
        }

        return orderedKeys.compactMap { bestCasingByKey[$0] }
    }

    private static func defaultDictionaryCheck(_ word: String) -> Bool {
        let checker = NSSpellChecker.shared
        // `language: nil` checks across the user's configured macOS languages (e.g. English + Norwegian).
        let range = checker.checkSpelling(
            of: word,
            startingAt: 0,
            language: nil,
            wrap: false,
            inSpellDocumentWithTag: 0,
            wordCount: nil
        )
        return range.location == NSNotFound
    }

    private static func isURLOrPathOrEmail(_ chunk: String) -> Bool {
        let lower = chunk.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("www.") {
            return true
        }
        if chunk.contains("@") || chunk.contains("/") || chunk.contains("\\") || chunk.contains("://") {
            return true
        }
        return false
    }

    private static func trimPunctuation(_ chunk: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        var scalars = chunk.unicodeScalars[...]
        while let first = scalars.first, !allowed.contains(first) || first == "-" || first == "_" || first == "." {
            scalars = scalars.dropFirst()
        }
        while let last = scalars.last, !allowed.contains(last) || last == "-" || last == "_" || last == "." {
            scalars = scalars.dropLast()
        }
        return String(scalars)
    }

    private static func isEligibleToken(_ token: String) -> Bool {
        guard token.count >= 2, token.count <= 36 else { return false }
        let letters = token.unicodeScalars.filter { CharacterSet.letters.contains($0) }
        guard letters.count >= 2 else { return false }
        let digits = token.unicodeScalars.filter { CharacterSet.decimalDigits.contains($0) }
        // Reject secret-looking alphanumeric tokens (e.g. API keys, order IDs, hashes).
        if digits.count >= 2 && token.count >= 8 {
            return false
        }
        // Reject long ALL-CAPS tokens (e.g. AWS key IDs like AKIAIOSFODNN7EXAMPLE).
        if token.count > 8 && letters.allSatisfy({ CharacterSet.uppercaseLetters.contains($0) }) {
            return false
        }
        // Skip hex-looking hashes (e.g. commit SHAs or UUID fragments).
        if token.count >= 7 && token.unicodeScalars.allSatisfy({
            CharacterSet(charactersIn: "0123456789abcdefABCDEF-").contains($0)
        }) {
            return false
        }
        // Skip snake_case code identifiers with multiple underscores.
        if token.filter({ $0 == "_" }).count >= 2 { return false }
        return true
    }

    private static func isCamelOrMixedCase(_ token: String) -> Bool {
        guard token.count >= 3 else { return false }
        let chars = Array(token)
        let hasUpperAfterFirst = chars.dropFirst().contains { $0.isUppercase }
        let hasLower = chars.contains { $0.isLowercase }
        return hasUpperAfterFirst && hasLower
    }

    private static func isAcronym(_ token: String) -> Bool {
        guard token.count >= 3, token.count <= 8 else { return false }
        let letters = token.filter(\.isLetter)
        guard letters.count >= 2 else { return false }
        return letters.allSatisfy(\.isUppercase)
    }

    private static func isTitleCase(_ token: String) -> Bool {
        guard let first = token.first, first.isUppercase else { return false }
        return token.dropFirst().contains(where: \.isLowercase)
    }

    private static func casingScore(_ token: String) -> Int {
        if isCamelOrMixedCase(token) { return 3 }
        if isAcronym(token) { return 2 }
        if isTitleCase(token) { return 1 }
        return 0
    }
}

/// Manages manual, auto-approved, and candidate vocabulary terms discovered from screen context.
@MainActor
final class VocabularyStore: ObservableObject {
    static let candidateMinCount = 2
    static let autoApproveMinCount = 5
    static let autoApproveMinApps = 2
    static let autoApproveSingleAppCount = 8
    private static let maxStoredObservations = 500

    private struct DiskPayload: Codable {
        var manualTerms: [String]
        var autoApproved: [VocabularyEntry]
        var observations: [VocabularyEntry]
        var dismissed: [String]
    }

    @Published private(set) var manualTerms: [String] = []
    @Published private(set) var autoApproved: [VocabularyEntry] = []
    @Published private(set) var candidates: [VocabularyEntry] = []

    /// All tracked observations, including terms seen only once so far.
    private var observations: [String: VocabularyEntry] = [:]
    private var dismissed: Set<String> = []
    private let fileURL: URL
    var onEffectiveTermsChanged: (([String]) -> Void)?

    init(fileURL: URL, initialManualTerms: [String] = []) {
        self.fileURL = fileURL
        let existed = FileManager.default.fileExists(atPath: fileURL.path)
        load()
        // Only seed legacy terms once, when creating a new store file, so later removals stick.
        if !existed, !initialManualTerms.isEmpty {
            var changed = false
            for term in initialManualTerms {
                if addManualInternal(term) { changed = true }
            }
            if changed { persist() }
        }
    }

    static func defaultURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("VibeScribe", isDirectory: true)
            .appendingPathComponent("vocabulary.json")
    }

    /// Combined active vocabulary terms: manual entries first, then auto-approved sorted by frequency.
    var effectiveTerms: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for term in manualTerms {
            let key = term.lowercased()
            if seen.insert(key).inserted { result.append(term) }
        }
        for entry in autoApproved {
            let key = entry.term.lowercased()
            if seen.insert(key).inserted { result.append(entry.term) }
        }
        return result
    }

    /// Comma-separated string for WhisperKit's vocabulary prompt.
    var effectivePromptString: String {
        effectiveTerms.prefix(50).joined(separator: ", ")
    }

    /// Records terms extracted from a screen context snapshot.
    func observe(
        context: ScreenContext,
        autoApprove: Bool,
        now: Date = Date(),
        isKnownWord: ((String) -> Bool)? = nil
    ) {
        let source = context.vocabularySourceText
        guard !source.isEmpty else { return }
        let terms = VocabularyExtractor.extractTerms(from: source, isKnownWord: isKnownWord)
        guard !terms.isEmpty else { return }
        observe(terms: terms, appName: context.appName, autoApprove: autoApprove, now: now)
    }

    func observe(terms: [String], appName: String, autoApprove: Bool, now: Date = Date()) {
        let previousPrompt = effectivePromptString
        let manualKeys = Set(manualTerms.map { $0.lowercased() })
        var autoByKey = Dictionary(
            autoApproved.map { ($0.term.lowercased(), $0) },
            uniquingKeysWith: { a, b in a.seenCount >= b.seenCount ? a : b }
        )
        var dirty = false

        for raw in terms {
            let term = raw.trimmed
            guard !term.isEmpty else { continue }
            let key = term.lowercased()
            if dismissed.contains(key) || manualKeys.contains(key) { continue }

            if var existingAuto = autoByKey[key] {
                existingAuto.seenCount += 1
                existingAuto.lastSeen = now
                if !appName.isEmpty, !existingAuto.apps.contains(appName) {
                    existingAuto.apps.append(appName)
                }
                autoByKey[key] = existingAuto
                dirty = true
                continue
            }

            var entry = observations[key] ?? VocabularyEntry(
                term: term,
                seenCount: 0,
                apps: [],
                lastSeen: now
            )
            entry.seenCount += 1
            entry.lastSeen = now
            if !appName.isEmpty, !entry.apps.contains(appName) {
                entry.apps.append(appName)
            }
            if term.contains(where: \.isUppercase) && !entry.term.contains(where: \.isUppercase) {
                entry.term = term
            }
            dirty = true

            if autoApprove && shouldAutoApprove(entry) {
                observations.removeValue(forKey: key)
                autoByKey[key] = entry
            } else {
                observations[key] = entry
            }
        }

        guard dirty else { return }
        pruneObservationsIfNeeded()
        autoApproved = Self.sortedEntries(Array(autoByKey.values))
        rebuildCandidates()
        persist()
        if effectivePromptString != previousPrompt {
            onEffectiveTermsChanged?(effectiveTerms)
        }
    }

    func addManual(_ raw: String) {
        let pieces = raw.split { $0 == "," || $0.isNewline }.map { String($0).trimmed }.filter { !$0.isEmpty }
        var changed = false
        for piece in pieces {
            if addManualInternal(piece) { changed = true }
        }
        guard changed else { return }
        rebuildCandidates()
        persist()
        onEffectiveTermsChanged?(effectiveTerms)
    }

    func removeManual(_ term: String) {
        let key = term.lowercased()
        let before = manualTerms.count
        manualTerms.removeAll { $0.lowercased() == key }
        guard manualTerms.count != before else { return }
        persist()
        onEffectiveTermsChanged?(effectiveTerms)
    }

    /// Promotes a candidate or auto-approved entry into the permanent manual vocabulary.
    func approve(_ term: String) {
        let key = term.lowercased()
        let canonical = observations[key]?.term
            ?? autoApproved.first(where: { $0.term.lowercased() == key })?.term
            ?? term.trimmed
        guard !canonical.isEmpty else { return }
        observations.removeValue(forKey: key)
        autoApproved.removeAll { $0.term.lowercased() == key }
        dismissed.remove(key)
        if !manualTerms.contains(where: { $0.lowercased() == key }) {
            manualTerms.append(canonical)
        }
        rebuildCandidates()
        persist()
        onEffectiveTermsChanged?(effectiveTerms)
    }

    /// Dismisses a candidate or auto-approved entry so it won't be suggested again.
    func dismiss(_ term: String) {
        let key = term.lowercased()
        let hadEffective = autoApproved.contains { $0.term.lowercased() == key }
        observations.removeValue(forKey: key)
        autoApproved.removeAll { $0.term.lowercased() == key }
        dismissed.insert(key)
        rebuildCandidates()
        persist()
        if hadEffective {
            onEffectiveTermsChanged?(effectiveTerms)
        }
    }

    func clearCandidates() {
        observations.removeAll()
        rebuildCandidates()
        persist()
    }

    private func addManualInternal(_ raw: String) -> Bool {
        let term = raw.trimmed
        guard !term.isEmpty else { return false }
        let key = term.lowercased()
        dismissed.remove(key)
        observations.removeValue(forKey: key)
        autoApproved.removeAll { $0.term.lowercased() == key }
        guard !manualTerms.contains(where: { $0.lowercased() == key }) else { return false }
        manualTerms.append(term)
        return true
    }

    private func shouldAutoApprove(_ entry: VocabularyEntry) -> Bool {
        if entry.seenCount >= Self.autoApproveMinCount && entry.apps.count >= Self.autoApproveMinApps {
            return true
        }
        return entry.seenCount >= Self.autoApproveSingleAppCount
    }

    private func rebuildCandidates() {
        let list = observations.values.filter { $0.seenCount >= Self.candidateMinCount }
        candidates = Self.sortedEntries(Array(list))
    }

    private static func sortedEntries(_ entries: [VocabularyEntry]) -> [VocabularyEntry] {
        entries.sorted { lhs, rhs in
            if lhs.seenCount != rhs.seenCount { return lhs.seenCount > rhs.seenCount }
            if lhs.apps.count != rhs.apps.count { return lhs.apps.count > rhs.apps.count }
            return lhs.term.localizedCaseInsensitiveCompare(rhs.term) == .orderedAscending
        }
    }

    private func pruneObservationsIfNeeded() {
        guard observations.count > Self.maxStoredObservations else { return }
        let keep = observations.values
            .sorted { lhs, rhs in
                if lhs.seenCount != rhs.seenCount { return lhs.seenCount > rhs.seenCount }
                return lhs.lastSeen > rhs.lastSeen
            }
            .prefix(Self.maxStoredObservations)
        observations = Dictionary(uniqueKeysWithValues: keep.map { ($0.term.lowercased(), $0) })
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        guard let payload = try? JSONDecoder().decode(DiskPayload.self, from: data) else {
            let backup = fileURL.appendingPathExtension("corrupt")
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.moveItem(at: fileURL, to: backup)
            return
        }
        manualTerms = payload.manualTerms
        autoApproved = Self.sortedEntries(payload.autoApproved)
        observations = Dictionary(
            payload.observations.map { ($0.term.lowercased(), $0) },
            uniquingKeysWith: { a, b in a.seenCount >= b.seenCount ? a : b }
        )
        dismissed = Set(payload.dismissed.map { $0.lowercased() })
        rebuildCandidates()
    }

    private func persist() {
        let payload = DiskPayload(
            manualTerms: manualTerms,
            autoApproved: autoApproved,
            observations: Array(observations.values),
            dismissed: Array(dismissed).sorted()
        )
        let url = fileURL
        guard let data = try? JSONEncoder().encode(payload) else { return }
        let directory = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
