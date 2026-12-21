import AVFoundation
import Foundation
import struct os.OSAllocatedUnfairLock

@MainActor
protocol RecordingSessionAudioCapture: AnyObject {
    var onConfigurationChanged: (@Sendable (UUID) -> Void)? { get set }
    func start(
        token: UUID,
        inputDeviceUID: String?,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
        onStarted: @escaping @MainActor (Result<AudioStreamFormat, Error>) -> Void
    )
    func stop(token: UUID, onStopped: @escaping @MainActor () -> Void)
}

enum TranscriptionOutcome: Sendable, Equatable {
    /// `language` is the Whisper code the model detected or was told to use.
    case success(String, language: String? = nil)
    case failure(String)
}

protocol RecordingSessionTranscription: AnyObject, Sendable {
    func start(id: UUID, language: WhisperLanguage) throws
    func sendAudio(buffer: AVAudioPCMBuffer, for id: UUID)
    func finish(id: UUID, onFinished: @Sendable @escaping (TranscriptionOutcome) -> Void)
    func cancel(id: UUID)
    func cancelAll()
}

struct FinalTranscript: Equatable, Sendable {
    let text: String
    let languageCode: String?
    let duration: TimeInterval
    let appName: String?

    init(text: String, languageCode: String?, duration: TimeInterval, appName: String? = nil) {
        self.text = text
        self.languageCode = languageCode
        self.duration = duration
        self.appName = appName
    }

    var wordCount: Int {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
    }
}

/// How a recording ended.
enum SessionEnd: Equatable, Sendable {
    case transcript(FinalTranscript)
    case noSpeech
    case failed(String)
    case couldNotStart(String)
    /// The input device changed mid-recording and capture could not continue on it.
    case interrupted
}

@MainActor
final class RecordingSession: ObservableObject {
    enum State: Equatable, Sendable {
        case idle
        case recording
        case finalizing
    }

    private struct ActiveCapture {
        let id: UUID
        let language: WhisperLanguage
        let startedAt: Date
        let inputDeviceUID: String?
        let targetAppName: String?
        var screenContext: ScreenContext?
        var captureRestarts = 0
    }

    private struct PendingTranscription {
        let id: UUID
        let language: WhisperLanguage
        let duration: TimeInterval
        let targetAppName: String?
        var screenContext: ScreenContext?
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var statusMessage: String = "Idle"
    @Published private(set) var sessionStartID: UUID = UUID()
    @Published private(set) var startedAt: Date?

    /// Live microphone level for the overlay and menu bar icon.
    let level = LevelMeter()

    private let audioCapture: any RecordingSessionAudioCapture
    private let transcription: any RecordingSessionTranscription
    private let transcript: TranscriptBuffer
    private let logger: Logger
    private let cleaner: (any TranscriptCleaning)?
    private var activeCapture: ActiveCapture?
    private var pendingTranscriptions: [UUID: PendingTranscription] = [:]
    private var pendingCleanups: [UUID: Task<Void, Never>] = [:]

    /// A device that changes format every time it opens would otherwise restart forever.
    static let maxCaptureRestarts = 5

    var onEnded: ((SessionEnd) -> Void)?

    var isRecording: Bool { activeCapture != nil }
    var isActive: Bool { state != .idle }

    init(
        audioCapture: any RecordingSessionAudioCapture,
        transcription: any RecordingSessionTranscription,
        transcript: TranscriptBuffer,
        logger: Logger,
        cleaner: (any TranscriptCleaning)? = nil
    ) {
        self.audioCapture = audioCapture
        self.transcription = transcription
        self.transcript = transcript
        self.logger = logger
        self.cleaner = cleaner

        audioCapture.onConfigurationChanged = { [weak self] token in
            self?.hopToMain {
                self?.handleAudioConfigurationChanged(for: token)
            }
        }
    }

    /// Starts capturing a new recording immediately. Never blocked by earlier recordings
    /// that are still being transcribed in the background.
    @discardableResult
    func start(
        language: WhisperLanguage,
        inputDeviceUID: String? = nil,
        targetAppName: String? = nil
    ) -> Bool {
        guard activeCapture == nil else { return false }

        let id = UUID()
        do {
            try transcription.start(id: id, language: language)
        } catch {
            statusMessage = "Failed to start recording: \(error.localizedDescription)"
            logger.append(statusMessage, level: .error)
            onEnded?(.couldNotStart(error.localizedDescription))
            return false
        }

        let now = Date()
        let capture = ActiveCapture(
            id: id,
            language: language,
            startedAt: now,
            inputDeviceUID: inputDeviceUID,
            targetAppName: targetAppName
        )
        activeCapture = capture
        transcript.reset()
        level.reset()
        sessionStartID = id
        startedAt = now
        statusMessage = "Listening..."
        updateState()
        logger.append("Language: \(language.displayName).", level: .info)
        logger.append("Listening started.", level: .info)

        startCapture(for: capture, isRestart: false)
        return activeCapture?.id == id
    }

    /// Attaches an asynchronously captured screen context to an active or pending recording.
    func setScreenContext(_ context: ScreenContext?, for id: UUID) {
        guard let context else { return }
        if activeCapture?.id == id {
            activeCapture?.screenContext = context
        } else if pendingTranscriptions[id] != nil {
            pendingTranscriptions[id]?.screenContext = context
        }
    }

    func isSessionAlive(_ id: UUID) -> Bool {
        activeCapture?.id == id || pendingTranscriptions[id] != nil || pendingCleanups[id] != nil
    }

    func stop() {
        guard let capture = activeCapture else { return }
        activeCapture = nil
        let duration = Date().timeIntervalSince(capture.startedAt)
        pendingTranscriptions[capture.id] = PendingTranscription(
            id: capture.id,
            language: capture.language,
            duration: duration,
            targetAppName: capture.targetAppName,
            screenContext: capture.screenContext
        )
        level.reset()
        startedAt = nil
        statusMessage = "Transcribing..."
        updateState()
        logger.append(String(format: "Recording stopped · %.1f s", duration), level: .info)

        audioCapture.stop(token: capture.id) { [weak self] in
            self?.beginTranscription(for: capture.id)
        }
    }

    /// Cancels the active recording (leaving earlier in-flight transcriptions running),
    /// or cancels pending transcriptions if not currently recording.
    func cancel() {
        if let capture = activeCapture {
            activeCapture = nil
            startedAt = nil
            level.reset()
            transcript.reset()
            audioCapture.stop(token: capture.id) {}
            transcription.cancel(id: capture.id)
            updateState()
            statusMessage = state == .finalizing ? "Transcribing..." : "Idle"
            logger.append("Recording cancelled.", level: .info)
            return
        }

        guard !pendingTranscriptions.isEmpty || !pendingCleanups.isEmpty else { return }
        let ids = Array(pendingTranscriptions.keys)
        pendingTranscriptions.removeAll()
        for id in ids {
            transcription.cancel(id: id)
        }
        for (_, task) in pendingCleanups {
            task.cancel()
        }
        pendingCleanups.removeAll()
        transcript.reset()
        updateState()
        statusMessage = "Idle"
        logger.append("Recording cancelled.", level: .info)
    }

    /// Cancels both the active recording and every in-flight transcription.
    func cancelAll() {
        guard isActive else { return }
        if let capture = activeCapture {
            activeCapture = nil
            startedAt = nil
            level.reset()
            audioCapture.stop(token: capture.id) {}
        }
        pendingTranscriptions.removeAll()
        for (_, task) in pendingCleanups {
            task.cancel()
        }
        pendingCleanups.removeAll()
        transcription.cancelAll()
        transcript.reset()
        updateState()
        statusMessage = "Idle"
        logger.append("Recording cancelled.", level: .info)
    }

    private func startCapture(for capture: ActiveCapture, isRestart: Bool) {
        let handler = Self.bufferHandler(id: capture.id, transcription: transcription, level: level)
        audioCapture.start(
            token: capture.id,
            inputDeviceUID: capture.inputDeviceUID,
            onBuffer: handler
        ) { [weak self] result in
            self?.handleCaptureStarted(id: capture.id, isRestart: isRestart, result: result)
        }
    }

    private func handleCaptureStarted(id: UUID, isRestart: Bool, result: Result<AudioStreamFormat, Error>) {
        switch result {
        case .success(let format):
            guard activeCapture?.id == id else { return }
            if isRestart {
                logger.append(
                    "Audio input changed. Capture restarted (\(format.sampleRate) Hz, \(format.channels) ch).",
                    level: .info
                )
            } else {
                logger.append("Audio capture started (\(format.sampleRate) Hz, \(format.channels) ch).", level: .info)
            }

        case .failure(let error):
            if activeCapture?.id == id {
                activeCapture = nil
                startedAt = nil
                level.reset()
                audioCapture.stop(token: id) {}
                transcription.cancel(id: id)
                updateState()
                if isRestart {
                    logger.append(
                        "Audio input changed and capture could not restart: \(error.localizedDescription)",
                        level: .error
                    )
                    statusMessage = "Input changed. Press the shortcut to try again."
                    logger.append("Recording stopped because the input device changed.", level: .warning)
                    onEnded?(.interrupted)
                } else {
                    statusMessage = "Failed to start recording: \(error.localizedDescription)"
                    logger.append(statusMessage, level: .error)
                    onEnded?(.couldNotStart(error.localizedDescription))
                }
            } else if pendingTranscriptions.removeValue(forKey: id) != nil {
                transcription.cancel(id: id)
                updateState()
                if activeCapture == nil {
                    statusMessage = "Failed to start recording: \(error.localizedDescription)"
                }
                logger.append("Failed to start recording: \(error.localizedDescription)", level: .error)
                onEnded?(.couldNotStart(error.localizedDescription))
            }
        }
    }

    private func beginTranscription(for id: UUID) {
        guard pendingTranscriptions[id] != nil else { return }
        transcription.finish(id: id) { @Sendable [weak self] outcome in
            self?.hopToMain {
                self?.finalizeStop(id: id, outcome: outcome)
            }
        }
    }

    private func finalizeStop(id: UUID, outcome: TranscriptionOutcome) {
        guard let pending = pendingTranscriptions.removeValue(forKey: id) else { return }

        switch outcome {
        case .success(let text, let detected):
            transcript.reset()
            transcript.handle(text, isFinal: true)
            let finalized = transcript.effectiveText
            if finalized.isEmpty {
                updateState()
                if activeCapture == nil {
                    statusMessage = state == .finalizing ? "Transcribing..." : "No speech detected."
                }
                logger.append("No speech heard. Nothing pasted.", level: .warning)
                onEnded?(.noSpeech)
            } else if let cleaner, cleaner.isCleanupEnabled {
                if activeCapture == nil {
                    statusMessage = "Polishing..."
                }
                let languageCode = detected ?? pending.language.whisperCode
                let screenContext = pending.screenContext
                let task = Task { [weak self] in
                    let polished = await cleaner.clean(transcript: finalized, screenContext: screenContext)
                    guard let self, !Task.isCancelled else { return }
                    self.pendingCleanups.removeValue(forKey: id)
                    self.updateState()
                    self.deliverTranscript(
                        text: polished,
                        languageCode: languageCode,
                        duration: pending.duration,
                        appName: pending.targetAppName
                    )
                }
                pendingCleanups[id] = task
                updateState()
            } else {
                updateState()
                deliverTranscript(
                    text: finalized,
                    languageCode: detected ?? pending.language.whisperCode,
                    duration: pending.duration,
                    appName: pending.targetAppName
                )
            }
        case .failure(let message):
            updateState()
            let errorMessage = "Transcription failed: \(message)"
            if activeCapture == nil {
                statusMessage = state == .finalizing ? "Transcribing..." : errorMessage
            }
            logger.append(errorMessage, level: .error)
            onEnded?(.failed(message))
        }
    }

    /// Capture has stopped because the input format changed. AirPods do this as soon as their
    /// microphone opens, so recording carries on in the new format.
    private func handleAudioConfigurationChanged(for id: UUID) {
        guard var capture = activeCapture, capture.id == id else {
            if activeCapture == nil {
                logger.append("Audio input changed. Capture engine reset.", level: .warning)
                if state == .idle { statusMessage = "Audio input changed. Ready." }
            }
            return
        }
        if capture.captureRestarts < Self.maxCaptureRestarts {
            capture.captureRestarts += 1
            activeCapture = capture
            startCapture(for: capture, isRestart: true)
            return
        }
        activeCapture = nil
        startedAt = nil
        level.reset()
        transcript.reset()
        audioCapture.stop(token: capture.id) {}
        transcription.cancel(id: capture.id)
        updateState()
        statusMessage = "Input changed. Press the shortcut to try again."
        logger.append("Recording stopped because the input device changed.", level: .warning)
        onEnded?(.interrupted)
    }

    private func deliverTranscript(
        text: String,
        languageCode: String?,
        duration: TimeInterval,
        appName: String?
    ) {
        if activeCapture == nil {
            statusMessage = state == .finalizing ? "Transcribing..." : "Ready"
        }
        let result = FinalTranscript(
            text: text,
            languageCode: languageCode,
            duration: duration,
            appName: appName
        )
        logger.append(
            "Transcribed \(result.wordCount) words · \(result.languageCode ?? "auto")",
            level: .info
        )
        onEnded?(.transcript(result))
    }

    private func updateState() {
        let next: State
        if activeCapture != nil {
            next = .recording
        } else if !pendingTranscriptions.isEmpty || !pendingCleanups.isEmpty {
            next = .finalizing
        } else {
            next = .idle
        }
        if state != next {
            state = next
        }
    }

    /// Built outside the main actor: buffers arrive on the real-time audio thread.
    private nonisolated static func bufferHandler(
        id: UUID,
        transcription: any RecordingSessionTranscription,
        level: LevelMeter
    ) -> @Sendable (AVAudioPCMBuffer) -> Void {
        { buffer in
            transcription.sendAudio(buffer: buffer, for: id)
            level.pushFromAudioThread(LevelMeter.normalizedLevel(of: buffer))
        }
    }

    private nonisolated func hopToMain(_ work: @escaping @MainActor () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { work() }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { work() }
            }
        }
    }
}

extension AudioCaptureController: RecordingSessionAudioCapture {}

/// Smoothed microphone level between 0 and 1.
@MainActor
final class LevelMeter: ObservableObject {
    @Published private(set) var level: Float = 0

    private let pending = OSAllocatedUnfairLock<(value: Float?, scheduled: Bool)>(initialState: (nil, false))

    func push(_ value: Float) {
        // Fast attack, slower release, like a VU meter.
        let factor: Float = value > level ? 0.6 : 0.15
        level += (value - level) * factor
    }

    /// Coalesces audio-thread updates without allocating a Swift Task per audio buffer.
    nonisolated func pushFromAudioThread(_ value: Float) {
        let shouldSchedule = pending.withLock { state -> Bool in
            state.value = value
            guard !state.scheduled else { return false }
            state.scheduled = true
            return true
        }
        guard shouldSchedule else { return }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.drainPending() }
        }
    }

    private func drainPending() {
        let value = pending.withLock { state -> Float? in
            state.scheduled = false
            let latest = state.value
            state.value = nil
            return latest
        }
        if let value { push(value) }
    }

    func reset() {
        pending.withLock { $0.value = nil }
        level = 0
    }

    /// For previews and README screenshots.
    func simulate(_ value: Float) {
        level = value
    }

    /// Maps RMS to 0...1 on a -50...-10 dBFS scale, which covers normal speech.
    nonisolated static func normalizedLevel(of buffer: AVAudioPCMBuffer) -> Float {
        guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return 0 }
        let samples = channels[0]
        let count = Int(buffer.frameLength)
        var sum: Float = 0
        for index in 0..<count {
            sum += samples[index] * samples[index]
        }
        let rms = (sum / Float(count)).squareRoot()
        guard rms > 0 else { return 0 }
        let decibels = 20 * log10(rms)
        return min(max((decibels + 50) / 40, 0), 1)
    }
}
