import AVFoundation
import Foundation
import WhisperKit

enum WhisperModelError: LocalizedError {
    case missing
    case notReady

    var errorDescription: String? {
        switch self {
        case .missing:
            return "The speech model is missing. Open VibeScribe to download it."
        case .notReady:
            return "The speech model is still being prepared. Open VibeScribe to check its progress."
        }
    }
}

enum WhisperModelLocator {
    private static var isAppBundle: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    static func modelFolder(for model: SpeechModelID = .largeV3) -> URL {
        if !isAppBundle {
            return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent(".build/\(model.developmentFolderName)", isDirectory: true)
        }
        return supportFolder().appendingPathComponent(model.folderName, isDirectory: true)
    }

    static func manifestURL(for model: SpeechModelID = .largeV3) -> URL {
        if isAppBundle {
            return Bundle.main.resourceURL!.appendingPathComponent(model.manifestName)
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("scripts/\(model.manifestName)")
    }

    /// Application Support folder for the app's own data.
    static func supportFolder() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let name = isAppBundle ? (Bundle.main.bundleIdentifier ?? "VibeScribe") : "VibeScribe-Development"
        return support.appendingPathComponent(name, isDirectory: true)
    }

    /// Downloads no model uses any more: large-v3 turbo used to be Argmax's 632 MB build.
    private static let retiredFolders = ["WhisperModel-large-v3-v20240930_turbo_632MB"]

    /// Frees the space taken by retired downloads.
    @MainActor
    static func removeRetiredModels(logger: Logger) {
        guard isAppBundle else { return }
        for name in retiredFolders {
            let folder = supportFolder().appendingPathComponent(name, isDirectory: true)
            guard FileManager.default.fileExists(atPath: folder.path) else { continue }
            do {
                try FileManager.default.removeItem(at: folder)
                logger.append("Removed \(name), which no speech model uses any more.")
            } catch {
                logger.append("Could not remove \(name): \(error.localizedDescription)", level: .warning)
            }
        }
    }

    static func isComplete(_ folder: URL, for model: SpeechModelID) -> Bool {
        model.requiredFiles.allSatisfy {
            FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path)
        }
    }
}

private final class AudioRecording {
    let id: UUID
    let language: WhisperLanguage
    var segments: [AudioSegment] = []
    var error: String?

    init(id: UUID, language: WhisperLanguage) {
        self.id = id
        self.language = language
    }
}

/// Collects recordings and transcribes them with the installed speech model.
/// Supports pipelined recordings: starting a new recording does not cancel earlier
/// recordings that are still finishing transcription in the background.
final class WhisperKitClient: RecordingSessionTranscription, @unchecked Sendable {
    private var engine: (any SpeechEngine)?
    private var vocabulary = ""
    private let lock = NSLock()
    private var recordings: [UUID: AudioRecording] = [:]
    private var activeTaskIDs: Set<UUID> = []
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var latestRecordingID: UUID?

    init() {}

    /// Makes a loaded model the one dictation uses. A transcription already under way finishes with the previous one.
    func install(_ engine: any SpeechEngine) {
        lock.withLock { self.engine = engine }
    }

    /// Names and jargon to prompt the decoder with, comma separated.
    func setVocabulary(_ words: String) {
        lock.withLock { vocabulary = words }
    }

    func start(id: UUID, language: WhisperLanguage) throws {
        try lock.withLock {
            guard engine != nil else { throw WhisperModelError.notReady }
            recordings[id] = AudioRecording(id: id, language: language)
            latestRecordingID = id
        }
    }

    /// Single-session convenience for tests and benchmarks.
    func start(language: WhisperLanguage) throws {
        try start(id: UUID(), language: language)
    }

    func sendAudio(buffer: AVAudioPCMBuffer, for id: UUID) {
        let sampleRate = buffer.format.sampleRate
        let samples = AudioBufferConverter.monoSamples(from: buffer)

        lock.lock()
        defer { lock.unlock() }
        guard let recording = recordings[id] else { return }
        guard let samples else {
            recording.error = "The microphone supplied an unsupported audio format."
            return
        }
        guard recording.error == nil else { return }
        recording.segments.append(samples, sampleRate: sampleRate)
    }

    /// Single-session convenience for tests and benchmarks.
    func sendAudio(buffer: AVAudioPCMBuffer) {
        guard let id = lock.withLock({ latestRecordingID }) else { return }
        sendAudio(buffer: buffer, for: id)
    }

    func finish(id: UUID, onFinished: @Sendable @escaping (TranscriptionOutcome) -> Void) {
        let setup: (recording: AudioRecording?, engine: (any SpeechEngine)?, vocabulary: String) = lock.withLock {
            let recording = recordings.removeValue(forKey: id)
            let engine = self.engine
            let vocabulary = self.vocabulary
            if recording != nil, engine != nil, recording?.error == nil {
                activeTaskIDs.insert(id)
            }
            return (recording, engine, vocabulary)
        }

        guard let recording = setup.recording, let engine = setup.engine else {
            onFinished(.failure(WhisperModelError.missing.localizedDescription))
            return
        }
        if let error = recording.error {
            onFinished(.failure(error))
            return
        }
        let segments = recording.segments.filter { !$0.samples.isEmpty }
        guard !segments.isEmpty else {
            complete(id: id, outcome: .success(""), onFinished: onFinished)
            return
        }
        let language = recording.language
        let vocabulary = setup.vocabulary

        let task = Task { [weak self] in
            do {
                let result = try await engine.transcribe(
                    segments: segments,
                    language: language,
                    vocabulary: vocabulary
                )
                self?.complete(id: id, outcome: .success(result.text, language: result.language), onFinished: onFinished)
            } catch {
                self?.complete(id: id, outcome: .failure(error.localizedDescription), onFinished: onFinished)
            }
        }

        lock.lock()
        if activeTaskIDs.contains(id) {
            tasks[id] = task
        } else {
            task.cancel()
        }
        lock.unlock()
    }

    /// Single-session convenience for tests and benchmarks.
    func finish(onFinished: @Sendable @escaping (TranscriptionOutcome) -> Void) {
        guard let id = lock.withLock({ latestRecordingID }) else {
            onFinished(.failure(WhisperModelError.missing.localizedDescription))
            return
        }
        finish(id: id, onFinished: onFinished)
    }

    func cancel(id: UUID) {
        let task: Task<Void, Never>? = lock.withLock {
            recordings.removeValue(forKey: id)
            activeTaskIDs.remove(id)
            return tasks.removeValue(forKey: id)
        }
        task?.cancel()
    }

    func cancelAll() {
        let allTasks: [Task<Void, Never>] = lock.withLock {
            recordings.removeAll()
            activeTaskIDs.removeAll()
            latestRecordingID = nil
            let current = Array(tasks.values)
            tasks.removeAll()
            return current
        }
        for task in allTasks {
            task.cancel()
        }
    }

    func cancel() {
        cancelAll()
    }

    private func complete(
        id: UUID,
        outcome: TranscriptionOutcome,
        onFinished: @Sendable (TranscriptionOutcome) -> Void
    ) {
        let active: Bool = lock.withLock {
            tasks.removeValue(forKey: id)
            return activeTaskIDs.remove(id) != nil
        }
        guard active else { return }
        onFinished(outcome)
    }
}

struct EngineResult: Sendable {
    let text: String
    let language: String?
}

/// A speech model that turns microphone audio into text once `prepare()` has loaded it.
protocol SpeechEngine: Actor {
    func prepare() async throws
    func transcribe(segments: [AudioSegment], language: WhisperLanguage, vocabulary: String) async throws -> EngineResult
}

actor WhisperEngine: SpeechEngine {
    private let modelFolder: URL
    private var model: WhisperKit?
    private var loadTask: Task<Void, Error>?
    private var lastTranscription: Task<EngineResult, Error>?

    init(modelFolder: URL) {
        self.modelFolder = modelFolder
    }

    func prepare() async throws {
        if model != nil { return }
        if let loadTask {
            try await loadTask.value
            return
        }

        let task = Task { try await loadLocalModel() }
        loadTask = task
        do {
            try await task.value
            loadTask = nil
        } catch {
            loadTask = nil
            throw error
        }
    }

    func transcribe(
        segments: [AudioSegment],
        language: WhisperLanguage,
        vocabulary: String
    ) async throws -> EngineResult {
        let previous = lastTranscription
        let task = Task {
            if let previous { _ = try? await previous.value }
            try Task.checkCancellation()
            return try await performTranscription(
                segments: segments,
                language: language,
                vocabulary: vocabulary
            )
        }
        lastTranscription = task
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func performTranscription(
        segments: [AudioSegment],
        language: WhisperLanguage,
        vocabulary: String
    ) async throws -> EngineResult {
        try await prepare()
        try Task.checkCancellation()
        let audio = try AudioBufferConverter.whisperSamples(from: segments)
        guard !audio.isEmpty, SpeechDetector.containsSpeech(audio, sampleRate: Double(WhisperKit.sampleRate)) else {
            return EngineResult(text: "", language: language.whisperCode)
        }
        guard let model else { throw WhisperModelError.missing }

        let options = DecodingOptions(
            language: language.whisperCode,
            detectLanguage: language == .automatic,
            withoutTimestamps: true,
            promptTokens: Self.promptTokens(for: vocabulary, tokenizer: model.tokenizer)
        )
        let results = try await model.transcribe(audioArray: audio, decodeOptions: options)
        try Task.checkCancellation()
        // Drop segments Whisper itself thinks are silence it filled in.
        let text = results
            .flatMap(\.segments)
            .filter { !($0.noSpeechProb > 0.6 && $0.avgLogprob < -1) }
            .map(\.text)
            .joined(separator: " ")
            .replacingOccurrences(of: #"<\|[^|]*\|>"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmed
        return EngineResult(text: text, language: results.first?.language ?? language.whisperCode)
    }

    /// Whisper treats the prompt as preceding text, so a word list nudges its spelling.
    private static func promptTokens(for vocabulary: String, tokenizer: WhisperTokenizer?) -> [Int]? {
        let words = vocabulary.trimmed
        guard !words.isEmpty, let tokenizer else { return nil }
        let tokens = tokenizer.encode(text: " " + words)
            .filter { $0 < tokenizer.specialTokens.specialTokenBegin }
        return tokens.isEmpty ? nil : tokens
    }

    private func loadLocalModel() async throws {
        guard WhisperModelLocator.isComplete(modelFolder, for: .largeV3) else { throw WhisperModelError.missing }
        // Validate the local tokenizer first so WhisperKit never falls back to a Hub download.
        _ = try await AutoTokenizerWrapper.from(modelFolder: modelFolder)
        let config = WhisperKitConfig(
            modelFolder: modelFolder.path,
            tokenizerFolder: modelFolder,
            verbose: false,
            prewarm: false,
            load: true,
            download: false
        )
        model = try await WhisperKit(config)
    }
}
