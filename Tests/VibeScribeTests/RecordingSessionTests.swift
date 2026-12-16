import AVFoundation
import Foundation
import struct os.OSAllocatedUnfairLock
@testable import VibeScribeCore

@MainActor
private final class FakeAudioCapture: RecordingSessionAudioCapture {
    var onConfigurationChanged: (@Sendable (UUID) -> Void)?
    var onBuffer: (@Sendable (AVAudioPCMBuffer) -> Void)?
    var inputDeviceUID: String?

    var startError: Error?
    var deferStart = false
    var deferStop = false
    var startCalls = 0
    var stopCalls = 0
    var lastToken: UUID?
    var nextFormat = AudioStreamFormat(sampleRate: 16000, channels: 1)

    private var pendingStarts: [(token: UUID, callback: @MainActor (Result<AudioStreamFormat, Error>) -> Void)] = []
    private var pendingStops: [(token: UUID, callback: @MainActor () -> Void)] = []

    func start(
        token: UUID,
        inputDeviceUID: String?,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
        onStarted: @escaping @MainActor (Result<AudioStreamFormat, Error>) -> Void
    ) {
        self.inputDeviceUID = inputDeviceUID
        self.onBuffer = onBuffer
        lastToken = token
        if deferStart {
            startCalls += 1
            pendingStarts.append((token, onStarted))
            return
        }
        if let startError {
            onStarted(.failure(startError))
            return
        }
        startCalls += 1
        onStarted(.success(nextFormat))
    }

    func stop(token: UUID, onStopped: @escaping @MainActor () -> Void) {
        stopCalls += 1
        if deferStop {
            pendingStops.append((token, onStopped))
            return
        }
        onStopped()
    }

    func completeNextStart(_ result: Result<AudioStreamFormat, Error>? = nil) {
        guard !pendingStarts.isEmpty else { return }
        let item = pendingStarts.removeFirst()
        item.callback(result ?? .success(nextFormat))
    }

    func completeNextStop() {
        guard !pendingStops.isEmpty else { return }
        let item = pendingStops.removeFirst()
        item.callback()
    }

    func fireConfigurationChanged(for token: UUID? = nil) {
        onConfigurationChanged?(token ?? lastToken ?? UUID())
    }
}

private final class FakeTranscription: RecordingSessionTranscription, @unchecked Sendable {
    var startError: Error?
    var startCalls = 0
    var sendCalls = 0
    var sentByID: [UUID: Int] = [:]
    var cancelCalls = 0
    var cancelledIDs: [UUID] = []
    var lastLanguage: WhisperLanguage?
    var pendingFinishCallbacks: [(id: UUID, callback: @Sendable (TranscriptionOutcome) -> Void)] = []

    func start(id: UUID, language: WhisperLanguage) throws {
        if let startError { throw startError }
        startCalls += 1
        lastLanguage = language
    }

    func sendAudio(buffer: AVAudioPCMBuffer, for id: UUID) {
        sendCalls += 1
        sentByID[id, default: 0] += 1
    }

    func finish(id: UUID, onFinished: @Sendable @escaping (TranscriptionOutcome) -> Void) {
        pendingFinishCallbacks.append((id, onFinished))
    }

    func cancel(id: UUID) {
        cancelCalls += 1
        cancelledIDs.append(id)
        pendingFinishCallbacks.removeAll { $0.id == id }
    }

    func cancelAll() {
        cancelCalls += 1
        pendingFinishCallbacks.removeAll()
    }

    func complete(_ outcome: TranscriptionOutcome) {
        let callbacks = pendingFinishCallbacks
        pendingFinishCallbacks.removeAll()
        for entry in callbacks { entry.callback(outcome) }
    }

    func completeFirst(_ outcome: TranscriptionOutcome) {
        guard !pendingFinishCallbacks.isEmpty else { return }
        let first = pendingFinishCallbacks.removeFirst()
        first.callback(outcome)
    }
}

@MainActor
func runRecordingSessionTests(_ t: TestHarness) {
    func makeSession() -> (RecordingSession, FakeAudioCapture, FakeTranscription, TranscriptBuffer, Logger) {
        let audio = FakeAudioCapture()
        let transcription = FakeTranscription()
        let buffer = TranscriptBuffer()
        let logger = Logger()
        let session = RecordingSession(
            audioCapture: audio,
            transcription: transcription,
            transcript: buffer,
            logger: logger
        )
        return (session, audio, transcription, buffer, logger)
    }

    t.run("starts recording without a service key") {
        let (session, audio, transcription, _, _) = makeSession()
        t.expect(session.start(language: .english))

        t.expectEqual(session.state, .recording)
        t.expectEqual(audio.startCalls, 1)
        t.expectEqual(transcription.startCalls, 1)
        t.expectEqual(transcription.lastLanguage, .english)
    }

    t.run("buffer callback forwards audio to transcription") {
        let (session, audio, transcription, _, _) = makeSession()
        t.expect(session.start(language: .english))

        let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1)!
        buffer.frameLength = 1
        audio.onBuffer?(buffer)
        t.expectEqual(transcription.sendCalls, 1)
    }

    t.run("stop waits for local transcription before pasting") {
        let (session, audio, transcription, buffer, _) = makeSession()
        var finalized: [String] = []
        var ends: [SessionEnd] = []
        session.onEnded = { end in
            ends.append(end)
            if case .transcript(let transcript) = end { finalized.append(transcript.text) }
        }

        session.start(language: .english)
        session.stop()
        t.expectEqual(session.state, .finalizing)
        t.expectEqual(session.statusMessage, "Transcribing...")
        t.expectEqual(audio.stopCalls, 1)
        t.expectEqual(transcription.pendingFinishCallbacks.count, 1)
        t.expectEqual(finalized, [])

        transcription.complete(.success("hello"))
        t.expectEqual(session.state, .idle)
        t.expectEqual(buffer.final, "hello")
        t.expectEqual(finalized, ["hello"])
    }

    t.run("empty speech finishes without pasting") {
        let (session, _, transcription, _, _) = makeSession()
        var finalized: [String] = []
        var ends: [SessionEnd] = []
        session.onEnded = { end in
            ends.append(end)
            if case .transcript(let transcript) = end { finalized.append(transcript.text) }
        }

        session.start(language: .english)
        session.stop()
        transcription.complete(.success(""))
        t.expectEqual(session.state, .idle)
        t.expectEqual(session.statusMessage, "No speech detected.")
        t.expectEqual(finalized, [])
        t.expectEqual(ends, [.noSpeech])
    }

    t.run("transcription failure is visible and does not paste") {
        let (session, _, transcription, _, _) = makeSession()
        var finalized: [String] = []
        var errors = 0
        session.onEnded = { end in
            switch end {
            case .transcript(let transcript): finalized.append(transcript.text)
            case .failed, .couldNotStart: errors += 1
            default: break
            }
        }

        session.start(language: .english)
        session.stop()
        transcription.complete(.failure("Model unavailable"))
        t.expectEqual(session.state, .idle)
        t.expectEqual(session.statusMessage, "Transcription failed: Model unavailable")
        t.expectEqual(finalized, [])
        t.expectEqual(errors, 1)
    }

    t.run("cancel during recording does not paste") {
        let (session, audio, transcription, buffer, _) = makeSession()
        var finalized: [String] = []
        var ends: [SessionEnd] = []
        session.onEnded = { end in
            ends.append(end)
            if case .transcript(let transcript) = end { finalized.append(transcript.text) }
        }

        session.start(language: .english)
        session.cancel()
        t.expectEqual(session.state, .idle)
        t.expectEqual(audio.stopCalls, 1)
        t.expectEqual(transcription.cancelCalls, 1)
        t.expectEqual(buffer.final, "")
        t.expectEqual(finalized, [])
    }

    t.run("cancel during transcription ignores late completion") {
        let (session, _, transcription, _, _) = makeSession()
        var finalized: [String] = []
        var ends: [SessionEnd] = []
        session.onEnded = { end in
            ends.append(end)
            if case .transcript(let transcript) = end { finalized.append(transcript.text) }
        }

        session.start(language: .english)
        session.stop()
        session.cancel()
        transcription.complete(.success("too late"))
        t.expectEqual(session.state, .idle)
        t.expectEqual(finalized, [])
    }

    t.run("microphone change mid-recording restarts capture and keeps recording") {
        let (session, audio, transcription, _, _) = makeSession()
        var ends: [SessionEnd] = []
        session.onEnded = { ends.append($0) }
        session.start(language: .english)
        audio.nextFormat = AudioStreamFormat(sampleRate: 24000, channels: 1)
        audio.fireConfigurationChanged()
        t.expectEqual(session.state, .recording)
        t.expectEqual(audio.startCalls, 2)
        t.expectEqual(transcription.cancelCalls, 0)
        t.expectEqual(ends, [])

        let format = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1)!
        buffer.frameLength = 1
        audio.onBuffer?(buffer)
        t.expectEqual(transcription.sendCalls, 1)

        var pasted: [String] = []
        session.onEnded = { end in
            if case .transcript(let transcript) = end { pasted.append(transcript.text) }
        }
        session.stop()
        transcription.complete(.success("hello"))
        t.expectEqual(pasted, ["hello"])
    }

    t.run("microphone change while idle leaves state idle") {
        let (session, audio, _, _, _) = makeSession()
        audio.fireConfigurationChanged()
        t.expectEqual(session.state, .idle)
    }

    t.run("failed audio capture cancels prepared transcription") {
        let (session, audio, transcription, _, _) = makeSession()
        audio.startError = TestFailure(message: "Microphone unavailable")
        var errors = 0
        session.onEnded = { end in
            if case .couldNotStart = end { errors += 1 }
        }
        t.expect(!session.start(language: .english))
        t.expectEqual(session.state, .idle)
        t.expectEqual(transcription.cancelCalls, 1)
        t.expectEqual(errors, 1)
    }

    t.run("start while already recording is a no-op") {
        let (session, audio, transcription, _, _) = makeSession()
        session.start(language: .english)
        session.start(language: .english)
        t.expectEqual(audio.startCalls, 1)
        t.expectEqual(transcription.startCalls, 1)
    }

    t.run("sessionStartID changes on each recording") {
        let (session, _, transcription, _, _) = makeSession()
        let initialID = session.sessionStartID
        session.start(language: .english)
        let firstID = session.sessionStartID
        t.expect(initialID != firstID, "sessionStartID should change after start")

        session.stop()
        transcription.complete(.success(""))
        session.start(language: .english)
        t.expect(firstID != session.sessionStartID, "sessionStartID should change on second start")
    }

    t.run("transcript carries detected language, duration and word count") {
        let (session, _, transcription, _, _) = makeSession()
        var result: FinalTranscript?
        session.onEnded = { end in
            if case .transcript(let transcript) = end { result = transcript }
        }
        session.start(language: .automatic)
        session.stop()
        transcription.complete(.success("hei på deg", language: "no"))
        let transcript = try t.require(result)
        t.expectEqual(transcript.languageCode, "no")
        t.expectEqual(transcript.wordCount, 3)
        t.expect(transcript.duration >= 0)
    }

    t.run("chosen language is used when the model reports none") {
        let (session, _, transcription, _, _) = makeSession()
        var result: FinalTranscript?
        session.onEnded = { end in
            if case .transcript(let transcript) = end { result = transcript }
        }
        session.start(language: .english)
        session.stop()
        transcription.complete(.success("hello"))
        t.expectEqual(result?.languageCode, "en")
    }

    t.run("start passes the chosen microphone to capture") {
        let (session, audio, _, _, _) = makeSession()
        session.start(language: .english, inputDeviceUID: "usb-mic")
        t.expectEqual(audio.inputDeviceUID, "usb-mic")
    }

    t.run("microphone change reports an interruption when capture cannot restart") {
        let (session, audio, transcription, _, _) = makeSession()
        var ends: [SessionEnd] = []
        session.onEnded = { ends.append($0) }
        session.start(language: .english)
        audio.startError = TestFailure(message: "Microphone unavailable")
        audio.fireConfigurationChanged()
        t.expectEqual(session.state, .idle)
        t.expectEqual(transcription.cancelCalls, 1)
        t.expectEqual(ends, [.interrupted])
    }

    t.run("a microphone that keeps changing format interrupts after a few restarts") {
        let (session, audio, _, _, _) = makeSession()
        var ends: [SessionEnd] = []
        session.onEnded = { ends.append($0) }
        session.start(language: .english)
        for _ in 0..<RecordingSession.maxCaptureRestarts { audio.fireConfigurationChanged() }
        t.expectEqual(session.state, .recording)
        t.expectEqual(ends, [])

        audio.fireConfigurationChanged()
        t.expectEqual(session.state, .idle)
        t.expectEqual(audio.startCalls, 1 + RecordingSession.maxCaptureRestarts)
        t.expectEqual(ends, [.interrupted])
    }

    t.run("capture ignores a configuration notice from its own microphone selection") {
        t.expectEqual(
            AudioCaptureController.action(engineRunning: true, formatUnchanged: true, inPlaceRestarts: 0),
            .ignore
        )
    }

    t.run("capture restarts in place when the engine stopped but the format is the same") {
        t.expectEqual(
            AudioCaptureController.action(engineRunning: false, formatUnchanged: true, inPlaceRestarts: 0),
            .restartInPlace
        )
        t.expectEqual(
            AudioCaptureController.action(
                engineRunning: false,
                formatUnchanged: true,
                inPlaceRestarts: AudioCaptureController.maxInPlaceRestarts
            ),
            .rebuild
        )
    }

    t.run("capture rebuilds when the microphone format changes") {
        t.expectEqual(
            AudioCaptureController.action(engineRunning: false, formatUnchanged: false, inPlaceRestarts: 0),
            .rebuild
        )
        t.expectEqual(
            AudioCaptureController.action(engineRunning: true, formatUnchanged: false, inPlaceRestarts: 0),
            .rebuild
        )
    }

    t.run("each recording gets its own restart allowance") {
        let (session, audio, transcription, _, _) = makeSession()
        var ends: [SessionEnd] = []
        session.onEnded = { ends.append($0) }
        session.start(language: .english)
        for _ in 0..<RecordingSession.maxCaptureRestarts { audio.fireConfigurationChanged() }
        session.stop()
        transcription.complete(.success(""))

        session.start(language: .english)
        audio.fireConfigurationChanged()
        t.expectEqual(session.state, .recording)
        t.expectEqual(ends, [.noSpeech])
    }

    t.run("new recording can start immediately while previous recording is transcribing") {
        let (session, _, transcription, _, _) = makeSession()
        var results: [FinalTranscript] = []
        session.onEnded = { end in
            if case .transcript(let transcript) = end { results.append(transcript) }
        }

        t.expect(session.start(language: .english, targetAppName: "Slack"))
        session.stop()
        t.expectEqual(session.state, .finalizing)

        // Start a second recording while the first is still transcribing!
        t.expect(session.start(language: .english, targetAppName: "Terminal"))
        t.expectEqual(session.state, .recording)
        t.expect(session.isRecording)

        // First finishes while second is still recording: delivers first transcript, stays recording!
        transcription.completeFirst(.success("first sentence"))
        t.expectEqual(session.state, .recording)
        t.expectEqual(results.map(\.text), ["first sentence"])
        t.expectEqual(results.map(\.appName), ["Slack"])

        // Second stops and finishes: returns to idle and delivers second transcript.
        session.stop()
        t.expectEqual(session.state, .finalizing)
        transcription.completeFirst(.success("second sentence"))
        t.expectEqual(session.state, .idle)
        t.expectEqual(results.map(\.text), ["first sentence", "second sentence"])
        t.expectEqual(results.map(\.appName), ["Slack", "Terminal"])
    }

    t.run("cancelling an active pipelined recording keeps the earlier transcription running") {
        let (session, _, transcription, _, _) = makeSession()
        var texts: [String] = []
        session.onEnded = { end in
            if case .transcript(let transcript) = end { texts.append(transcript.text) }
        }

        session.start(language: .english)
        session.stop()
        session.start(language: .english)
        session.cancel()

        t.expectEqual(session.state, .finalizing)
        transcription.completeFirst(.success("still delivered"))
        t.expectEqual(session.state, .idle)
        t.expectEqual(texts, ["still delivered"])
    }

    t.run("async audio capture failure after a newer recording started is ignored") {
        let (session, audio, transcription, _, _) = makeSession()
        audio.deferStart = true
        var ends: [SessionEnd] = []
        session.onEnded = { ends.append($0) }

        t.expect(session.start(language: .english))
        session.cancel()
        t.expect(session.start(language: .english))
        // Late failure for the first (cancelled) capture must not affect the second.
        audio.completeNextStart(.failure(AudioCaptureError.noInput))
        t.expectEqual(session.state, .recording)
        t.expectEqual(ends, [])

        audio.completeNextStart(.success(audio.nextFormat))
        session.stop()
        transcription.completeFirst(.success("worked"))
        t.expectEqual(session.state, .idle)
        t.expectEqual(ends.count, 1)
    }

    t.run("tapFormat prefers hardware input format over a stale output format") {
        let hw = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
        let staleOut = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let chosen = AudioInputDevices.tapFormat(inputFormat: hw, outputFormat: staleOut)
        t.expectEqual(chosen?.sampleRate, 24_000)
        t.expectEqual(chosen?.channelCount, 1)
    }

    t.run("tapFormat converts non-float hardware input format to Float32") {
        let int16 = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
        let out = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let chosen = AudioInputDevices.tapFormat(inputFormat: int16, outputFormat: out)
        t.expectEqual(chosen?.sampleRate, 16_000)
        t.expectEqual(chosen?.channelCount, 1)
        t.expectEqual(chosen?.commonFormat, .pcmFormatFloat32)
    }

    t.run("tapFormat falls back to output format or nil when hardware format is empty") {
        var emptyDesc = AudioStreamBasicDescription()
        let empty = AVAudioFormat(streamDescription: &emptyDesc)!
        let out = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        t.expectEqual(AudioInputDevices.tapFormat(inputFormat: empty, outputFormat: out)?.sampleRate, 48_000)
        t.expect(AudioInputDevices.tapFormat(inputFormat: empty, outputFormat: empty) == nil)
    }

    t.run("installTap throws a catchable error instead of crashing on a format mismatch") {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let hw = input.inputFormat(forBus: 0)
        guard hw.sampleRate > 0, hw.channelCount > 0 else { return }
        let wrongRate: Double = hw.sampleRate == 24_000 ? 48_000 : 24_000
        let wrongFormat = AVAudioFormat(standardFormatWithSampleRate: wrongRate, channels: hw.channelCount)!
        var threw = false
        do {
            try AudioInputDevices.installTap(on: input, format: wrongFormat) { _, _ in }
        } catch {
            threw = true
        }
        input.removeTap(onBus: 0)
        t.expect(threw)
    }

    t.run("stop waits for audio capture to flush before starting transcription") {
        let (session, audio, transcription, _, _) = makeSession()
        audio.deferStop = true
        var texts: [String] = []
        session.onEnded = { end in
            if case .transcript(let transcript) = end { texts.append(transcript.text) }
        }

        session.start(language: .english)
        session.stop()
        t.expectEqual(session.state, .finalizing)
        t.expectEqual(transcription.pendingFinishCallbacks.count, 0)

        // New recording can start immediately even while previous audio stop is still flushing.
        t.expect(session.start(language: .english))
        t.expectEqual(session.state, .recording)

        audio.completeNextStop()
        t.expectEqual(transcription.pendingFinishCallbacks.count, 1)
        transcription.completeFirst(.success("first"))
        t.expectEqual(texts, ["first"])
        t.expectEqual(session.state, .recording)
    }
}

private final class SignalGate: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if opened {
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func open() {
        let toResume: [CheckedContinuation<Void, Never>] = lock.withLock {
            opened = true
            let current = waiters
            waiters.removeAll()
            return current
        }
        toResume.forEach { $0.resume() }
    }
}

private actor PipelinedFakeEngine: SpeechEngine {
    private let firstGate: SignalGate
    private var callIndex = 0
    private var lastTask: Task<EngineResult, Error>?

    init(firstGate: SignalGate) {
        self.firstGate = firstGate
    }

    func prepare() async throws {}

    func transcribe(segments: [AudioSegment], language: WhisperLanguage, vocabulary: String) async throws -> EngineResult {
        callIndex += 1
        let index = callIndex
        let sampleCount = segments.reduce(0) { $0 + $1.samples.count }
        let previous = lastTask
        let gate = firstGate
        let task = Task {
            if let previous { _ = try? await previous.value }
            if index == 1 { await gate.wait() }
            try Task.checkCancellation()
            return EngineResult(text: "rec-\(index)-\(sampleCount)", language: language.whisperCode)
        }
        lastTask = task
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }
}

@MainActor
func runWhisperKitClientPipeliningTests(_ t: TestHarness) async {
    func makeBuffer(frames: AVAudioFrameCount) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        return buffer
    }

    let firstGate = SignalGate()
    let engine = PipelinedFakeEngine(firstGate: firstGate)
    let client = WhisperKitClient()
    client.install(engine)

    let id1 = UUID()
    let id2 = UUID()
    let completed = OSAllocatedUnfairLock<[(UUID, TranscriptionOutcome)]>(initialState: [])

    do {
        try client.start(id: id1, language: .english)
        client.sendAudio(buffer: makeBuffer(frames: 400), for: id1)
        client.finish(id: id1) { outcome in
            completed.withLock { $0.append((id1, outcome)) }
        }

        // Start and finish recording 2 while recording 1 is still transcribing.
        try client.start(id: id2, language: .english)
        client.sendAudio(buffer: makeBuffer(frames: 800), for: id2)
        // A stray late buffer tagged for id1 must not contaminate id2.
        client.sendAudio(buffer: makeBuffer(frames: 100), for: id1)
        client.finish(id: id2) { outcome in
            completed.withLock { $0.append((id2, outcome)) }
        }

        // Let recording 1 finish; both should complete in order with isolated buffers.
        firstGate.open()
        for _ in 0..<200 where completed.withLock({ $0.count }) < 2 {
            try? await Task.sleep(for: .milliseconds(10))
        }
    } catch {
        t.run("WhisperKitClient pipelines overlapping recordings without cancelling earlier work") { throw error }
        return
    }

    let results = completed.withLock { $0 }
    t.run("WhisperKitClient pipelines overlapping recordings without cancelling earlier work") {
        t.expectEqual(results.count, 2)
        t.expectEqual(results[0].0, id1)
        t.expectEqual(results[0].1, .success("rec-1-400", language: "en"))
        t.expectEqual(results[1].0, id2)
        t.expectEqual(results[1].1, .success("rec-2-800", language: "en"))
    }
}
