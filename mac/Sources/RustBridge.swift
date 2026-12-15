import Foundation

enum RustBridgeError: Error, CustomStringConvertible {
    case allocationFailed
    case nullResponse
    case decodeFailed(String)

    var description: String {
        switch self {
        case .allocationFailed:
            return "Failed to initialize CueWindow Rust core engine."
        case .nullResponse:
            return "CueWindow Rust core returned an empty response."
        case .decodeFailed(let detail):
            return "Failed to decode Rust core response: \(detail)"
        }
    }
}

final class RustBridge {
    private let handle: OpaquePointer
    private let decoder = JSONDecoder()

    init(confirmationTtlMs: UInt64 = 15_000) throws {
        guard let ptr = cue_engine_new(confirmationTtlMs) else {
            throw RustBridgeError.allocationFailed
        }
        self.handle = ptr
    }

    deinit {
        cue_engine_free(handle)
    }

    func startSession(target: SelectableWindow, nowMs: UInt64) throws -> CueEngineStatus {
        let raw = target.windowId.withCString { winIdPtr in
            target.windowTitle.withCString { titlePtr in
                target.appName.withCString { appPtr in
                    cue_engine_start_session(
                        handle,
                        winIdPtr,
                        titlePtr,
                        appPtr,
                        target.appPid,
                        target.isDemo,
                        nowMs
                    )
                }
            }
        }
        return try decodeAndFree(raw, as: CueEngineStatus.self)
    }

    func stopSession(nowMs: UInt64) throws -> CueEngineStatus {
        let raw = cue_engine_stop_session(handle, nowMs)
        return try decodeAndFree(raw, as: CueEngineStatus.self)
    }

    func ingestSnapshot(_ payload: ControlSnapshotPayload) throws -> CueSnapshotDiff {
        let raw = withSnapshotInput(payload) { snapshotPtr in
            cue_engine_ingest_snapshot(handle, snapshotPtr)
        }
        return try decodeAndFree(raw, as: CueSnapshotDiff.self)
    }

    func submitCommand(_ text: String, source: CueCommandSource, nowMs: UInt64) throws -> CueActionDecision {
        let raw = text.withCString { ptr in
            cue_engine_submit_command(handle, ptr, source.rawValue, nowMs)
        }
        return try decodeAndFree(raw, as: CueActionDecision.self)
    }

    func ingestPartialTranscript(_ partial: String, nowMs: UInt64) throws -> CueActionDecision {
        let raw = partial.withCString { ptr in
            cue_engine_ingest_partial_transcript(handle, ptr, nowMs)
        }
        return try decodeAndFree(raw, as: CueActionDecision.self)
    }

    func cancel(reason: String, nowMs: UInt64) throws -> CueActionDecision {
        let raw = reason.withCString { ptr in
            cue_engine_cancel(handle, ptr, nowMs)
        }
        return try decodeAndFree(raw, as: CueActionDecision.self)
    }

    func confirmPress(
        requestId: UInt64,
        freshSnapshot: ControlSnapshotPayload,
        nowMs: UInt64
    ) throws -> CueActionDecision {
        let raw = withSnapshotInput(freshSnapshot) { snapshotPtr in
            cue_engine_confirm_press(handle, requestId, snapshotPtr, nowMs)
        }
        return try decodeAndFree(raw, as: CueActionDecision.self)
    }

    func status(nowMs: UInt64) throws -> CueEngineStatus {
        let raw = cue_engine_status_json(handle, nowMs)
        return try decodeAndFree(raw, as: CueEngineStatus.self)
    }

    static func evaluateVoicePolicy(
        recognizerAvailable: Bool,
        supportsOnDevice: Bool,
        speechAuthorized: Bool,
        micAuthorized: Bool
    ) throws -> CueVoicePolicyDecision {
        let raw = cue_engine_evaluate_voice_policy(
            recognizerAvailable,
            supportsOnDevice,
            speechAuthorized,
            micAuthorized
        )
        guard let ptr = raw else {
            throw RustBridgeError.nullResponse
        }
        defer { cue_string_free(ptr) }
        let jsonStr = String(cString: ptr)
        guard let data = jsonStr.data(using: .utf8) else {
            throw RustBridgeError.decodeFailed("invalid UTF-8")
        }
        do {
            return try JSONDecoder().decode(CueVoicePolicyDecision.self, from: data)
        } catch {
            throw RustBridgeError.decodeFailed("\(error) raw=\(jsonStr)")
        }
    }

    private func decodeAndFree<T: Decodable>(_ raw: UnsafeMutablePointer<CChar>?, as type: T.Type) throws -> T {
        guard let ptr = raw else {
            throw RustBridgeError.nullResponse
        }
        defer { cue_string_free(ptr) }
        let jsonStr = String(cString: ptr)
        guard let data = jsonStr.data(using: .utf8) else {
            throw RustBridgeError.decodeFailed("invalid UTF-8")
        }
        do {
            return try decoder.decode(type, from: data)
        } catch {
            throw RustBridgeError.decodeFailed("\(error) raw=\(jsonStr)")
        }
    }

    private func withSnapshotInput<R>(
        _ payload: ControlSnapshotPayload,
        body: (UnsafePointer<CueSnapshotInput>) -> R
    ) -> R {
        var allocated: [UnsafeMutablePointer<CChar>] = []
        func dup(_ value: String) -> UnsafePointer<CChar>? {
            guard let c = strdup(value) else { return nil }
            allocated.append(c)
            return UnsafePointer(c)
        }
        defer {
            for ptr in allocated {
                free(ptr)
            }
        }

        var cControls: [CueControlInput] = []
        cControls.reserveCapacity(payload.controls.count)
        for control in payload.controls {
            cControls.append(
                CueControlInput(
                    control_id: dup(control.id),
                    label: dup(control.label),
                    role: dup(control.role),
                    enabled: control.enabled,
                    visible: control.visible
                )
            )
        }

        let winIdPtr = dup(payload.windowId)
        let winTitlePtr = dup(payload.windowTitle)
        let appNamePtr = dup(payload.appName)
        let frontmostPtr = dup(payload.frontmostWindowId)

        return cControls.withUnsafeBufferPointer { buffer in
            var input = CueSnapshotInput(
                window_id: winIdPtr,
                window_title: winTitlePtr,
                app_name: appNamePtr,
                app_pid: payload.appPid,
                window_focused: payload.windowFocused,
                frontmost_window_id: frontmostPtr,
                controls: buffer.baseAddress,
                controls_len: buffer.count,
                captured_at_ms: payload.capturedAtMs
            )
            return withUnsafePointer(to: &input) { ptr in
                body(ptr)
            }
        }
    }
}
