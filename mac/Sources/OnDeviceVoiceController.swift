import AVFoundation
import Foundation
import Speech

/// Monotonic generation gate that invalidates in-flight permission, recognition, and timer
/// callbacks immediately when voice stops, the session stops, or the window closes.
struct VoiceCallbackGate: Sendable {
    private(set) var generation: UInt64 = 0
    private(set) var isActive: Bool = false
    private var revision: UInt64 = 0

    mutating func beginSession() -> UInt64 {
        generation &+= 1
        isActive = true
        return generation
    }

    mutating func invalidate() -> UInt64 {
        generation &+= 1
        isActive = false
        return generation
    }

    func isValid(generation candidate: UInt64) -> Bool {
        isActive && candidate == generation
    }

    /// A queued silence timer may fire after another partial or after a new request starts.
    mutating func notePartial(generation expected: UInt64) -> UInt64? {
        guard isValid(generation: expected) else { return nil }
        revision &+= 1
        return revision
    }

    /// End this recognition request exactly once, whether the recognizer or timer finishes first.
    mutating func finish(generation expected: UInt64, revision timer: UInt64? = nil) -> UInt64? {
        guard isValid(generation: expected), timer == nil || timer == revision else { return nil }
        return beginSession()
    }
}

@MainActor
final class OnDeviceVoiceController {
    var onPartialTranscript: ((String) -> Void)?
    var onFinalTranscript: ((String) -> Void)?
    var onStateChanged: ((Bool, String) -> Void)?

    private var gate = VoiceCallbackGate()
    private var audioEngine: AVAudioEngine?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var speechRecognizer: SFSpeechRecognizer?
    private var settleTimer: Timer?
    var isActive: Bool { gate.isActive }
    private(set) var isListening: Bool = false

    /// Pure fail-closed policy evaluation via Rust core (safe to run headless without permissions).
    nonisolated static func evaluatePolicy(
        recognizerAvailable: Bool,
        supportsOnDevice: Bool,
        speechAuthorized: Bool,
        micAuthorized: Bool
    ) -> CueVoicePolicyDecision {
        do {
            return try RustBridge.evaluateVoicePolicy(
                recognizerAvailable: recognizerAvailable,
                supportsOnDevice: supportsOnDevice,
                speechAuthorized: speechAuthorized,
                micAuthorized: micAuthorized
            )
        } catch {
            return CueVoicePolicyDecision(
                allowed: false,
                reason: "Voice policy check failed closed: \(error)"
            )
        }
    }

    /// Opt-in start: checks/requests permissions, verifies Apple on-device support, and fails closed
    /// without cloud fallback if unavailable. In-flight permission callbacks are ignored if Stop or
    /// close invalidates the generation token before completion.
    func startOptIn() {
        guard !isActive else { return }
        let expectedGen = gate.beginSession()
        onStateChanged?(false, "Waiting for speech and microphone permission…")

        requestPermissions(expectedGen: expectedGen) { [weak self] speechGranted, micGranted in
            Task { @MainActor [weak self] in
                guard let self, self.gate.isValid(generation: expectedGen) else { return }

                let recognizer = SFSpeechRecognizer(locale: Locale.current)
                let recognizerAvailable = recognizer?.isAvailable ?? false
                let supportsOnDevice = recognizer?.supportsOnDeviceRecognition ?? false

                let policy = Self.evaluatePolicy(
                    recognizerAvailable: recognizerAvailable,
                    supportsOnDevice: supportsOnDevice,
                    speechAuthorized: speechGranted,
                    micAuthorized: micGranted
                )
                guard policy.allowed, let validRecognizer = recognizer else {
                    self.stop(statusNote: policy.reason)
                    return
                }

                self.beginOnDeviceCapture(with: validRecognizer, expectedGen: expectedGen)
            }
        }
    }

    /// Immediately invalidates all in-flight speech callbacks, stops microphone capture,
    /// and cancels any active speech recognition task.
    func stop(statusNote: String = "Voice off") {
        _ = gate.invalidate()
        teardownCaptureHardware()
        isListening = false
        onStateChanged?(false, statusNote)
    }

    private func teardownCaptureHardware() {
        settleTimer?.invalidate()
        settleTimer = nil

        if let engine = audioEngine {
            engine.inputNode.removeTap(onBus: 0)
            if engine.isRunning {
                engine.stop()
            }
        }
        audioEngine = nil

        recognitionRequest?.endAudio()
        recognitionRequest = nil

        recognitionTask?.cancel()
        recognitionTask = nil
        speechRecognizer = nil
    }

    private func requestPermissions(expectedGen: UInt64, completion: @escaping @Sendable (Bool, Bool) -> Void) {
        SFSpeechRecognizer.requestAuthorization { [weak self] speechStatus in
            Task { @MainActor [weak self] in
                guard let self, self.gate.isValid(generation: expectedGen) else { return }
                guard speechStatus == .authorized else {
                    self.stop(statusNote: "Speech permission denied. Microphone stays off.")
                    return
                }
                guard SFSpeechRecognizer(locale: Locale.current)?.supportsOnDeviceRecognition == true else {
                    self.stop(statusNote: "On-device recognition unavailable. Microphone stays off.")
                    return
                }
                AVCaptureDevice.requestAccess(for: .audio) { micOk in
                    completion(true, micOk)
                }
            }
        }
    }

    private func beginOnDeviceCapture(with recognizer: SFSpeechRecognizer, expectedGen: UInt64) {
        guard gate.isValid(generation: expectedGen) else { return }
        teardownCaptureHardware()

        let engine = AVAudioEngine()
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.taskHint = .dictation

        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0 && format.channelCount > 0 else {
            stop(statusNote: "No usable microphone input format; voice stays off.")
            return
        }

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            stop(statusNote: "Failed to start local microphone: \(error.localizedDescription)")
            return
        }

        self.audioEngine = engine
        self.recognitionRequest = request
        self.speechRecognizer = recognizer
        if !self.isListening {
            self.isListening = true
            self.onStateChanged?(true, "On-device voice listening (local Apple Speech)")
        }

        self.recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let errorDesc = error?.localizedDescription
            Task { @MainActor [weak self] in
                guard let self,
                      self.isListening,
                      self.gate.isValid(generation: expectedGen)
                else {
                    return
                }
                if let errorDesc = errorDesc {
                    self.stop(statusNote: "Voice stopped: \(errorDesc)")
                    return
                }
                self.handleTranscriptUpdate(text ?? "", isFinal: isFinal, expectedGen: expectedGen)
            }
        }
    }

    private func handleTranscriptUpdate(_ transcript: String, isFinal: Bool, expectedGen: UInt64) {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let revision = gate.notePartial(generation: expectedGen) else { return }

        if !trimmed.isEmpty { onPartialTranscript?(trimmed) }

        settleTimer?.invalidate()
        if isFinal {
            finishUtterance(trimmed, expectedGen: expectedGen)
        } else if !trimmed.isEmpty {
            settleTimer = Timer.scheduledTimer(withTimeInterval: 0.9, repeats: false) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.finishUtterance(trimmed, expectedGen: expectedGen, revision: revision)
                }
            }
        }
    }

    // Speech results are cumulative within a request. Start the next command on a new one
    // even if the silence timer fired before Apple's final callback.
    private func finishUtterance(_ text: String, expectedGen: UInt64, revision: UInt64? = nil) {
        guard isListening,
              let nextGen = gate.finish(generation: expectedGen, revision: revision) else { return }
        if !text.isEmpty { onFinalTranscript?(text) }
        guard gate.isValid(generation: nextGen) else { return }
        guard let recognizer = speechRecognizer,
              recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else {
            stop(statusNote: "On-device recognizer became unavailable.")
            return
        }
        beginOnDeviceCapture(with: recognizer, expectedGen: nextGen)
    }
}
