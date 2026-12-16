import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation

struct AudioStreamFormat: Sendable {
    let sampleRate: Int
    let channels: Int
}

enum AudioCaptureError: LocalizedError {
    case noInput

    var errorDescription: String? {
        switch self {
        case .noInput: return "No microphone is available."
        }
    }
}

/// Manages `AVAudioEngine` lifecycle off the main thread on a dedicated high-priority serial queue,
/// so starting/stopping hardware audio never stalls UI animations or hotkey timing.
final class AudioCaptureController: NSObject, @unchecked Sendable {
    /// What to do when the engine reports a configuration change.
    enum ConfigurationChangeAction: Equatable {
        case ignore
        /// Start the same engine again. Building a new one would select the microphone again, and
        /// selecting a microphone can itself post a configuration change.
        case restartInPlace
        /// Build a new engine for the new format, then let the owner start it.
        case rebuild
    }

    static let maxInPlaceRestarts = 3
    static let maxTapInstallAttempts = 3

    private let queue = DispatchQueue(label: "VibeScribe.AudioCapture", qos: .userInteractive)
    private let stateLock = NSLock()
    private var latestToken: UUID?
    private var configurationChangedHandler: (@Sendable (UUID) -> Void)?

    // Accessed strictly on `queue`.
    private var engine = AVAudioEngine()
    private var isRunning = false
    private var activeToken: UUID?
    private var activeBufferHandler: (@Sendable (AVAudioPCMBuffer) -> Void)?
    private var tapFormat: AVAudioFormat?
    private var hardwareFormat: AVAudioFormat?
    private var inPlaceRestarts = 0

    var onConfigurationChanged: (@Sendable (UUID) -> Void)? {
        get { stateLock.withLock { configurationChangedHandler } }
        set { stateLock.withLock { configurationChangedHandler = newValue } }
    }

    override init() {
        super.init()
        installConfigurationObserver(for: engine)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func start(
        token: UUID,
        inputDeviceUID: String?,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
        onStarted: @escaping @MainActor (Result<AudioStreamFormat, Error>) -> Void
    ) {
        stateLock.withLock { latestToken = token }

        queue.async { [weak self] in
            guard let self, self.isCurrent(token) else { return }
            do {
                let format = try self.startEngine(token: token, inputDeviceUID: inputDeviceUID, onBuffer: onBuffer)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { onStarted(.success(format)) }
                }
            } catch {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { onStarted(.failure(error)) }
                }
            }
        }
    }

    func stop(token: UUID, onStopped: @escaping @MainActor () -> Void) {
        stateLock.withLock {
            if latestToken == token {
                latestToken = nil
            }
        }

        queue.async { [weak self] in
            if let self, self.isRunning, self.activeToken == token {
                self.stopAndResetEngine()
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { onStopped() }
            }
        }
    }

    private func isCurrent(_ token: UUID) -> Bool {
        stateLock.withLock { latestToken == token }
    }

    private func startEngine(
        token: UUID,
        inputDeviceUID: String?,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) throws -> AudioStreamFormat {
        if isRunning {
            stopEngine()
        }
        resetEngine()

        let inputNode = selectInputNode(deviceUID: inputDeviceUID)
        // An unplugged microphone reports an empty format; avoid calling installTap with it.
        guard let initialFormat = AudioInputDevices.tapFormat(for: inputNode) else {
            resetEngine()
            throw AudioCaptureError.noInput
        }

        let format = try installTapWithRetry(
            initialFormat: initialFormat,
            inputDeviceUID: inputDeviceUID,
            onBuffer: onBuffer
        )

        engine.prepare()
        do {
            try engine.start()
        } catch {
            stopAndResetEngine()
            throw error
        }

        isRunning = true
        activeToken = token
        activeBufferHandler = onBuffer
        tapFormat = format
        hardwareFormat = engine.inputNode.inputFormat(forBus: 0)
        inPlaceRestarts = 0

        return AudioStreamFormat(sampleRate: Int(format.sampleRate), channels: Int(format.channelCount))
    }

    private func selectInputNode(deviceUID: String?) -> AVAudioInputNode {
        let inputNode = engine.inputNode
        if let uid = deviceUID, let deviceID = AudioInputDevices.deviceID(forUID: uid) {
            AudioInputDevices.select(deviceID, on: inputNode)
        }
        return inputNode
    }

    /// Bluetooth headsets often switch from 48 kHz A2DP to 16/24 kHz HFP while the tap is being
    /// installed, causing `installTap` to fail with a format mismatch against the new hardware
    /// format. Re-reading the hardware format and retrying lets capture start on the first press.
    private func installTapWithRetry(
        initialFormat: AVAudioFormat,
        inputDeviceUID: String?,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) throws -> AVAudioFormat {
        var format = initialFormat
        var lastError: Error?
        for attempt in 0..<Self.maxTapInstallAttempts {
            let inputNode = engine.inputNode
            do {
                try installTap(on: inputNode, format: format, onBuffer: onBuffer)
                return format
            } catch {
                lastError = error
                inputNode.removeTap(onBus: 0)
                guard attempt + 1 < Self.maxTapInstallAttempts else { break }
                if attempt == 0,
                   let refreshed = AudioInputDevices.tapFormat(for: inputNode),
                   refreshed.sampleRate != format.sampleRate || refreshed.channelCount != format.channelCount {
                    format = refreshed
                    continue
                }
                resetEngine()
                let rebuiltNode = selectInputNode(deviceUID: inputDeviceUID)
                guard let rebuiltFormat = AudioInputDevices.tapFormat(for: rebuiltNode) else {
                    resetEngine()
                    throw AudioCaptureError.noInput
                }
                format = rebuiltFormat
            }
        }
        resetEngine()
        throw lastError ?? AudioCaptureError.noInput
    }

    private func installTap(
        on inputNode: AVAudioInputNode,
        format: AVAudioFormat,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) throws {
        try AudioInputDevices.installTap(on: inputNode, format: format) { buffer, _ in
            onBuffer(buffer)
        }
    }

    private func stopEngine() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        isRunning = false
    }

    private func stopAndResetEngine() {
        stopEngine()
        activeToken = nil
        activeBufferHandler = nil
        tapFormat = nil
        hardwareFormat = nil
        resetEngine()
    }

    private func resetEngine() {
        removeConfigurationObserver(for: engine)
        let fresh = AVAudioEngine()
        engine = fresh
        installConfigurationObserver(for: fresh)
    }

    private func installConfigurationObserver(for target: AVAudioEngine) {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleConfigurationChangeNotification(_:)),
            name: .AVAudioEngineConfigurationChange,
            object: target
        )
    }

    private func removeConfigurationObserver(for target: AVAudioEngine) {
        NotificationCenter.default.removeObserver(
            self,
            name: .AVAudioEngineConfigurationChange,
            object: target
        )
    }

    /// Posted on an internal AVAudioEngine queue, where tearing the engine down can deadlock,
    /// so the work moves to `queue` alongside every other start and stop.
    @objc private func handleConfigurationChangeNotification(_ notification: Notification) {
        guard let object = notification.object as AnyObject? else { return }
        let sourceID = ObjectIdentifier(object)
        queue.async { [weak self] in
            self?.handleConfigurationChange(from: sourceID)
        }
    }

    /// The engine has stopped itself. Bluetooth headsets get here right after `start()`, when
    /// opening their microphone switches them to a lower-quality headset profile.
    private func handleConfigurationChange(from sourceID: ObjectIdentifier) {
        // Ignore a late notice from an engine that `start()` or `stop()` has since replaced.
        guard isRunning,
              ObjectIdentifier(engine) == sourceID,
              let token = activeToken,
              isCurrent(token),
              let tapFormat,
              let hardwareFormat,
              let bufferHandler = activeBufferHandler else { return }

        let hardware = engine.inputNode.inputFormat(forBus: 0)
        let action = Self.action(
            engineRunning: engine.isRunning,
            formatUnchanged: hardware.sampleRate == hardwareFormat.sampleRate
                && hardware.channelCount == hardwareFormat.channelCount,
            inPlaceRestarts: inPlaceRestarts
        )
        switch action {
        case .ignore:
            return
        case .restartInPlace:
            inPlaceRestarts += 1
            if restartInPlace(format: tapFormat, onBuffer: bufferHandler) { return }
        case .rebuild:
            break
        }
        stopAndResetEngine()
        onConfigurationChanged?(token)
    }

    private func restartInPlace(
        format: AVAudioFormat,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) -> Bool {
        let inputNode = engine.inputNode
        inputNode.removeTap(onBus: 0)
        do {
            try installTap(on: inputNode, format: format, onBuffer: onBuffer)
            engine.prepare()
            try engine.start()
            return true
        } catch {
            inputNode.removeTap(onBus: 0)
            return false
        }
    }

    /// A notice that arrives while the engine still runs in the tap's format came from `start()`
    /// itself, before the engine started.
    static func action(engineRunning: Bool, formatUnchanged: Bool, inPlaceRestarts: Int) -> ConfigurationChangeAction {
        guard formatUnchanged else { return .rebuild }
        if engineRunning { return .ignore }
        return inPlaceRestarts < maxInPlaceRestarts ? .restartInPlace : .rebuild
    }
}
