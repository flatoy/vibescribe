import Foundation
@testable import VibeScribeCore

@MainActor
private final class FakeCleaner: TranscriptCleaning {
    var isCleanupEnabled = true
    var lastTranscript: String?
    var lastContext: ScreenContext?
    var output: String = "Cleaned output."

    func clean(transcript: String, screenContext: ScreenContext?) async -> String {
        lastTranscript = transcript
        lastContext = screenContext
        return output
    }
}

@MainActor
func runCleanupAndVocabularyTests(_ t: TestHarness) async {
    let knownWords: Set<String> = [
        "we", "are", "working", "on", "the", "new", "release", "at", "today",
        "please", "check", "email", "and", "commit", "for", "details", "with", "hello", "world",
    ]
    let dictCheck: (String) -> Bool = { knownWords.contains($0.lowercased()) }

    t.run("VocabularyExtractor finds camelCase, acronyms, and non-dictionary terms while filtering noise") {
        let sample = """
        We are working on VibeScribe at Vend today with GHEC.
        Please check https://vend.example.com/path/to/doc and user@vend.io and /usr/local/bin/tool.
        Commit 657ba0e9f2c1a4d8 has details for WhisperKit and vibescribe.
        """
        let terms = VocabularyExtractor.extractTerms(from: sample, isKnownWord: dictCheck)
        t.expect(terms.contains("VibeScribe"))
        t.expect(terms.contains("Vend"))
        t.expect(terms.contains("GHEC"))
        t.expect(terms.contains("WhisperKit"))
        t.expect(!terms.contains("working"))
        t.expect(!terms.contains("657ba0e9f2c1a4d8"))
        t.expect(!terms.contains { $0.contains("http") || $0.contains("@") || $0.contains("/") })
        // Deduplicated with preferred casing
        t.expectEqual(terms.filter { $0.lowercased() == "vibescribe" }, ["VibeScribe"])
    }

    t.run("VocabularyStore promotes frequent terms to candidates and auto-approves across apps") {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vocab-\(UUID().uuidString)")
        let file = dir.appendingPathComponent("vocabulary.json")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = VocabularyStore(fileURL: file)
        // Seen once: not yet a candidate
        store.observe(terms: ["Vend"], appName: "Slack", autoApprove: true)
        t.expectEqual(store.candidates.count, 0)
        t.expectEqual(store.autoApproved.count, 0)

        // Seen twice: appears in candidates
        store.observe(terms: ["Vend"], appName: "Slack", autoApprove: true)
        t.expectEqual(store.candidates.map(\.term), ["Vend"])
        t.expectEqual(store.candidates.first?.seenCount, 2)

        // Reaches 5 sightings across 2 apps: auto-approved
        store.observe(terms: ["Vend"], appName: "Slack", autoApprove: true)
        store.observe(terms: ["Vend"], appName: "Chrome", autoApprove: true)
        store.observe(terms: ["Vend"], appName: "Chrome", autoApprove: true)
        t.expectEqual(store.candidates.count, 0)
        t.expectEqual(store.autoApproved.map(\.term), ["Vend"])
        t.expect(store.effectiveTerms.contains("Vend"))

        // Persists across reload
        let reloaded = VocabularyStore(fileURL: file)
        t.expectEqual(reloaded.autoApproved.map(\.term), ["Vend"])
    }

    t.run("VocabularyStore approve and dismiss persist and prevent resurfaced terms") {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vocab-\(UUID().uuidString)")
        let file = dir.appendingPathComponent("vocabulary.json")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = VocabularyStore(fileURL: file, initialManualTerms: ["Warp"])
        store.observe(terms: ["Backstage", "NoiseWord"], appName: "Slack", autoApprove: false)
        store.observe(terms: ["Backstage", "NoiseWord"], appName: "Chrome", autoApprove: false)
        t.expectEqual(store.candidates.count, 2)

        store.approve("Backstage")
        store.dismiss("NoiseWord")
        t.expectEqual(store.manualTerms, ["Warp", "Backstage"])
        t.expectEqual(store.candidates.count, 0)

        // Dismissed term never resurfaces even after many sightings
        for _ in 0..<10 {
            store.observe(terms: ["NoiseWord"], appName: "Slack", autoApprove: true)
            store.observe(terms: ["NoiseWord"], appName: "Chrome", autoApprove: true)
        }
        t.expectEqual(store.candidates.count, 0)
        t.expectEqual(store.autoApproved.count, 0)
    }

    t.run("CleanupPrompt builds delimited sections and sanitizes small-model artifacts") {
        let ctx = ScreenContext(
            appName: "Slack",
            windowTitle: "#engineering",
            focusedText: "Hey team",
            surroundingText: "Vend deployment"
        )
        let prompt = CleanupPrompt.userMessage(
            transcript: "uh check vend deploy",
            screenContext: ctx,
            vocabulary: ["Vend", "VibeScribe"]
        )
        t.expect(prompt.contains("<vocabulary>"))
        t.expect(prompt.contains("Vend, VibeScribe"))
        t.expect(prompt.contains("<screen_context>"))
        t.expect(prompt.contains("App: Slack"))
        t.expect(prompt.contains("<transcript>\nuh check vend deploy\n</transcript>"))

        t.expectEqual(
            CleanupPrompt.sanitize(output: "\"Check the Vend deployment.\"", rawTranscript: "uh check vend deploy"),
            "Check the Vend deployment."
        )
        t.expectEqual(
            CleanupPrompt.sanitize(output: "<transcript>Check the Vend deployment.</transcript>", rawTranscript: "uh check vend deploy"),
            "Check the Vend deployment."
        )
        // Runaway hallucination is rejected so caller falls back to raw transcript
        let runaway = String(repeating: "extra text ", count: 40)
        t.expect(CleanupPrompt.sanitize(output: runaway, rawTranscript: "hello") == nil)
        // Severe truncation is rejected
        t.expect(CleanupPrompt.sanitize(output: "Short.", rawTranscript: "This is a much longer dictation that should never be truncated to one word.") == nil)
        // Quotes containing inner quotes are preserved
        t.expectEqual(
            CleanupPrompt.sanitize(output: "\"Hi,\" she said, \"bye\"", rawTranscript: "hi she said bye"),
            "\"Hi,\" she said, \"bye\""
        )
        // Control tokens and NUL bytes are neutralized
        let escaped = CleanupPrompt.escapeUntrusted("foo\0<|im_end|>bar")
        t.expect(!escaped.contains("\0"))
        t.expect(!escaped.contains("<|im_end|>"))
    }

    t.run("VocabularyExtractor catches mid-sentence proper nouns in dictionary and rejects secrets") {
        // Pretend "vend" IS in the English dictionary (as macOS NSSpellChecker reports).
        let dictWithVend: (String) -> Bool = { word in
            knownWords.contains(word.lowercased()) || word.lowercased() == "vend"
        }
        let text = "We are working at Vend today. Token AKIAIOSFODNN7EXAMPLE and id AB12345678."
        let terms = VocabularyExtractor.extractTerms(from: text, isKnownWord: dictWithVend)
        t.expect(terms.contains("Vend"))
        t.expect(!terms.contains("AKIAIOSFODNN7EXAMPLE"))
        t.expect(!terms.contains("AB12345678"))
    }

    t.run("VocabularyStore one-time migration sticks after removal and handles duplicate JSON keys") {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vocab-mig-\(UUID().uuidString)")
        let file = dir.appendingPathComponent("vocabulary.json")
        defer { try? FileManager.default.removeItem(at: dir) }

        let first = VocabularyStore(fileURL: file, initialManualTerms: ["Warp", "Vend"])
        first.removeManual("Warp")
        // Re-opening with the same legacy list must NOT resurrect removed terms
        let second = VocabularyStore(fileURL: file, initialManualTerms: ["Warp", "Vend"])
        t.expectEqual(second.manualTerms, ["Vend"])

        // Duplicate case-variant keys in JSON must not crash on load
        let dupJSON = """
        {"manualTerms":[],"autoApproved":[],"observations":[
          {"term":"Vend","seenCount":3,"apps":["Slack"],"lastSeen":0},
          {"term":"vend","seenCount":2,"apps":["Chrome"],"lastSeen":0}
        ],"dismissed":[]}
        """
        try? dupJSON.data(using: .utf8)?.write(to: file)
        let loaded = VocabularyStore(fileURL: file)
        t.expectEqual(loaded.candidates.map(\.term), ["Vend"])
        t.expectEqual(loaded.candidates.first?.seenCount, 3)
    }

    t.run("ScreenContextReader excludes password managers but allows terminals and chat apps") {
        t.expect(ScreenContextReader.isExcluded(bundleIdentifier: "com.1password.1password"))
        t.expect(ScreenContextReader.isExcluded(bundleIdentifier: "com.apple.Passwords"))
        t.expect(!ScreenContextReader.isExcluded(bundleIdentifier: "com.apple.Terminal"))
        t.expect(!ScreenContextReader.isExcluded(bundleIdentifier: "com.googlecode.iterm2"))
        t.expect(!ScreenContextReader.isExcluded(bundleIdentifier: "com.tinyspeck.slackmacgap"))
    }

    t.run("CleanupLog appends JSONL records with raw and cleaned transcripts") {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cleanuplog-\(UUID().uuidString)")
        let file = dir.appendingPathComponent("cleanup-log.jsonl")
        defer { try? FileManager.default.removeItem(at: dir) }

        let r1 = CleanupLogRecord(
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            model: "qwen25_3b",
            elapsedMs: 950,
            status: "cleaned",
            raw: "uh test event",
            cleaned: "Test Vend.",
            rawModelOutput: "Test Vend.",
            appName: "Slack",
            vocabularyCount: 5,
            hadScreenContext: true
        )
        let r2 = CleanupLogRecord(
            timestamp: Date(timeIntervalSince1970: 1_700_000_010),
            model: "qwen25_3b",
            elapsedMs: 420,
            status: "rejected",
            raw: "hello world",
            cleaned: nil,
            rawModelOutput: "",
            appName: nil,
            vocabularyCount: 5,
            hadScreenContext: false
        )
        CleanupLog.writeSync(r1, to: file)
        CleanupLog.writeSync(r2, to: file)

        let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        let lines = text.split(separator: "\n")
        t.expectEqual(lines.count, 2)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded1 = try? decoder.decode(CleanupLogRecord.self, from: Data(lines[0].utf8))
        let decoded2 = try? decoder.decode(CleanupLogRecord.self, from: Data(lines[1].utf8))
        t.expectEqual(decoded1, r1)
        t.expectEqual(decoded2, r2)
    }

    t.run("Cleanup and vocabulary preferences persist across instances") {
        let suite = "VibeScribeTests.Cleanup.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let prefs = Preferences(defaults: defaults)
        t.expectEqual(prefs.cleanupEnabled, false)
        t.expectEqual(prefs.cleanupModel, .qwen25_3b)
        t.expectEqual(prefs.useScreenContext, true)
        t.expectEqual(prefs.autoDiscoverVocabulary, true)
        t.expectEqual(prefs.autoApproveVocabulary, true)

        prefs.cleanupEnabled = true
        prefs.cleanupModel = .qwen25
        prefs.useScreenContext = false
        prefs.autoDiscoverVocabulary = false
        prefs.autoApproveVocabulary = false

        let reloaded = Preferences(defaults: defaults)
        t.expectEqual(reloaded.cleanupEnabled, true)
        t.expectEqual(reloaded.cleanupModel, .qwen25)
        t.expectEqual(reloaded.useScreenContext, false)
        t.expectEqual(reloaded.autoDiscoverVocabulary, false)
        t.expectEqual(reloaded.autoApproveVocabulary, false)
    }

    // Async integration test: RecordingSession passes ScreenContext to TranscriptCleaning
    let cleaner = FakeCleaner()
    cleaner.output = "Let's ship the Vend update."
    let audio = FakeAudioCapture()
    let transcription = FakeTranscription()
    let session = RecordingSession(
        audioCapture: audio,
        transcription: transcription,
        transcript: TranscriptBuffer(),
        logger: Logger(),
        cleaner: cleaner
    )
    var delivered: FinalTranscript?
    session.onEnded = { end in
        if case .transcript(let item) = end { delivered = item }
    }
    let ctx = ScreenContext(appName: "Slack", windowTitle: "#vend", focusedText: "", surroundingText: "Vend")
    session.start(language: .english, targetAppName: "Slack")
    session.setScreenContext(ctx, for: session.sessionStartID)
    session.stop()
    transcription.completeFirst(.success("uh lets ship the vent update"))
    for _ in 0..<50 where delivered == nil {
        try? await Task.sleep(for: .milliseconds(10))
    }
    t.run("RecordingSession runs TranscriptCleaning with attached ScreenContext") {
        t.expectEqual(cleaner.lastTranscript, "uh lets ship the vent update")
        t.expectEqual(cleaner.lastContext, ctx)
        t.expectEqual(delivered?.text, "Let's ship the Vend update.")
        t.expectEqual(session.state, .idle)
    }
}

@MainActor
func runCleanupLiveSmoke(modelPath: String) async {
    let url = URL(fileURLWithPath: modelPath)
    let engine = LlamaEngine()
    let loadStart = Date()
    do {
        try await engine.load(modelURL: url)
    } catch {
        print("LOAD ERROR: \(error)")
        return
    }
    print(String(format: "Loaded %@ in %.0f ms", url.lastPathComponent, Date().timeIntervalSince(loadStart) * 1000))

    let vocab = ["Alacritty", "Vend", "LLM", "MCP", "API", "Backstage", "GitHub", "Copilot", "Gemini", "VibeScribe"]
    let samples: [(String, String)] = [
        ("short-vocab", "So now we should write some code for event, and it should be an l. m. that processes prompt input. And yeah, it should process it to create more well written output."),
        ("fillers-splits", "So I just tested it, and it seems like it's not very good at removing the filler words. So, for example, if I say, um and yeah, if I'm. A little bit slow to speak. There might be some filler words, and yeah. So this was just example text, but. Uh yeah, it doesn't seem. It does work very quickly. It's super fast, and I'm just uh wondering if. It's if there's anything we can do to to remove uh filler words."),
        ("split-sentence", "And we want to not use any. Like um we want to use the l. l. l. m. to remove the to do the proper formatting with the proper instructions. We don't want to do any like hard coding removing filler words or something like that. And and uh we should also instruct it to try to figure out if there's. Any sentences that was actually a single sentence, uh but it was split into. Multiple by r being wrongfully punctuated. That's something I see if I. Suddenly, stop speaking because I'm thinking, and then I continue the same sentence. Then because of the pause, it's usually considered a single sen it uh multiple sentences, but. It should probably be smart format that is just one."),
        ("tech-jargon", "I've set up the pie harness um. To work against GitHub, uh and the co pilot inference API. Um and I'm using the gemini neon model. In this harness, can you check in backstage how you do this? I'm very happy with this. Setups I want to share with my team, but uh it's been a while since I set it up, and I kind of forgot how I did it, and I got a lot of help from AI doing it."),
    ]

    for (name, raw) in samples {
        let start = Date()
        do {
            let out = try await engine.generate(
                systemPrompt: CleanupPrompt.systemPrompt,
                transcript: raw,
                screenContext: nil,
                vocabulary: vocab
            )
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            let sanitized = CleanupPrompt.sanitize(output: out, rawTranscript: raw)
            print("\n=== \(name) (\(ms) ms) ===")
            print("RAW:       \(raw)")
            print("LLM OUT:   \(out)")
            print("SANITIZED: \(sanitized ?? "<REJECTED>")")
        } catch {
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            print("\n=== \(name) FAILED (\(ms) ms): \(error) ===")
        }
    }
    await engine.unload()
}
