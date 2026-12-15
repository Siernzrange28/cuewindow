import Foundation

enum SelfTestRunner {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    /// Reference-identity synthetic handle mirroring CFEqual semantics for AXUIElement tests.
    private final class SyntheticHandle {
        let tag: String
        init(_ tag: String) { self.tag = tag }
    }

    static func run() -> Int32 {
        var passed = 0
        var failed = 0

        func check(_ name: String, _ body: () throws -> Void) {
            do {
                try body()
                print("PASS  \(name)")
                passed += 1
            } catch {
                print("FAIL  \(name): \(error)")
                failed += 1
            }
        }

        func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
            if !condition() {
                throw Failure(description: message)
            }
        }

        print("CueWindow --self-test (headless Swift host + Rust staticlib, zero permissions)")

        check("session_start_diff_and_unchanged_revision") {
            let bridge = try RustBridge(confirmationTtlMs: 5_000)
            let demo = SyntheticDemoTarget()
            let started = try bridge.startSession(target: demo.selectableWindow, nowMs: 1_000)
            try expect(started.running, "session should be running")

            let d1 = try bridge.ingestSnapshot(demo.captureSnapshot(nowMs: 1_050))
            try expect(d1.changed && d1.revision == 1 && d1.visibleCount == 5, "initial snapshot rev 1")

            let d2 = try bridge.ingestSnapshot(demo.captureSnapshot(nowMs: 1_100))
            try expect(!d2.changed && d2.revision == 1, "identical snapshot must not bump revision")

            demo.setEnabled(id: "demo-btn-deploy", enabled: false)
            let d3 = try bridge.ingestSnapshot(demo.captureSnapshot(nowMs: 1_150))
            try expect(d3.changed && d3.revision == 2 && d3.updatedCount == 1, "mutation bumps revision to 2")
        }

        check("show_and_list_commands_highlight_without_staging") {
            let bridge = try RustBridge(confirmationTtlMs: 5_000)
            let demo = SyntheticDemoTarget()
            _ = try bridge.startSession(target: demo.selectableWindow, nowMs: 1_000)
            _ = try bridge.ingestSnapshot(demo.captureSnapshot(nowMs: 1_050))

            let listed = try bridge.submitCommand("list", source: .typed, nowMs: 1_100)
            try expect(listed.kind == "listed" && listed.controls?.count == 5, "list returns 5 controls")

            let shown = try bridge.submitCommand("show export", source: .typed, nowMs: 1_150)
            try expect(shown.kind == "highlighted", "show highlights")
            try expect(shown.matches?.first?.id == "demo-btn-export", "show matches Export Mix")

            let status = try bridge.status(nowMs: 1_160)
            try expect(status.pending == nil, "show must never stage a press")
            try expect(status.highlightedControlIds == ["demo-btn-export"], "highlighted id tracked")
        }

        check("press_instead_redirection_single_confirm_and_duplicate_rejection") {
            let bridge = try RustBridge(confirmationTtlMs: 5_000)
            let demo = SyntheticDemoTarget()
            _ = try bridge.startSession(target: demo.selectableWindow, nowMs: 2_000)
            _ = try bridge.ingestSnapshot(demo.captureSnapshot(nowMs: 2_050))

            let staged = try bridge.submitCommand("press Export Mix", source: .voiceFinal, nowMs: 2_100)
            try expect(staged.kind == "pending_created", "press stages pending")
            guard let req1 = staged.pending?.requestId else {
                throw Failure(description: "missing req1")
            }

            let redirected = try bridge.submitCommand("instead Mute Bus", source: .voiceFinal, nowMs: 2_200)
            try expect(redirected.kind == "pending_created", "instead stages redirected pending")
            try expect(redirected.replacedRequestId == req1, "instead records replaced request id")
            try expect(redirected.pending?.controlId == "demo-btn-mute", "redirected target is Mute Bus")
            guard let req2 = redirected.pending?.requestId else {
                throw Failure(description: "missing req2")
            }

            let oldConfirm = try bridge.confirmPress(
                requestId: req1,
                freshSnapshot: demo.captureSnapshot(nowMs: 2_250),
                nowMs: 2_250
            )
            try expect(
                oldConfirm.kind == "rejected" && oldConfirm.reason == "duplicate_or_consumed",
                "superseded request must be rejected"
            )

            let ok = try bridge.confirmPress(
                requestId: req2,
                freshSnapshot: demo.captureSnapshot(nowMs: 2_300),
                nowMs: 2_300
            )
            try expect(ok.kind == "execute_press" && ok.controlId == "demo-btn-mute", "approved single press")
            let pressResult = demo.performSyntheticPress(
                controlId: ok.controlId ?? "",
                expectedLabel: ok.controlLabel ?? ""
            )
            guard case .success = pressResult else {
                throw Failure(description: "synthetic press failed")
            }
            try expect(demo.pressCount(for: "demo-btn-mute") == 1, "press count incremented to 1")
            try expect(demo.pressCount(for: "demo-btn-export") == 0, "redirected-away control untouched")

            let dup = try bridge.confirmPress(
                requestId: req2,
                freshSnapshot: demo.captureSnapshot(nowMs: 2_350),
                nowMs: 2_350
            )
            try expect(
                dup.kind == "rejected" && dup.reason == "duplicate_or_consumed",
                "duplicate confirmation must be rejected"
            )
            try expect(demo.pressCount(for: "demo-btn-mute") == 1, "press count stayed 1")
        }

        check("partial_voice_stop_and_cancel_interrupt_immediately") {
            let bridge = try RustBridge(confirmationTtlMs: 5_000)
            let demo = SyntheticDemoTarget()
            _ = try bridge.startSession(target: demo.selectableWindow, nowMs: 3_000)
            _ = try bridge.ingestSnapshot(demo.captureSnapshot(nowMs: 3_020))

            let p1 = try bridge.submitCommand("press Save Draft", source: .voiceFinal, nowMs: 3_050)
            guard let req1 = p1.pending?.requestId else { throw Failure(description: "missing req1") }

            let stopRes = try bridge.ingestPartialTranscript("stop", nowMs: 3_080)
            try expect(stopRes.kind == "cancelled" && stopRes.cancelledRequestId == req1, "partial stop cancels")

            let p2 = try bridge.submitCommand("press Export Mix", source: .voiceFinal, nowMs: 3_100)
            guard let req2 = p2.pending?.requestId else { throw Failure(description: "missing req2") }

            let cancelRes = try bridge.ingestPartialTranscript("wait cancel", nowMs: 3_120)
            try expect(cancelRes.kind == "cancelled" && cancelRes.cancelledRequestId == req2, "partial cancel cancels")

            let confirmAfterCancel = try bridge.confirmPress(
                requestId: req2,
                freshSnapshot: demo.captureSnapshot(nowMs: 3_150),
                nowMs: 3_150
            )
            try expect(confirmAfterCancel.kind == "rejected", "confirm after cancel rejected")
        }

        check("stale_target_label_identity_disabled_missing_ambiguous_focus_window_expiry_stop") {
            let bridge = try RustBridge(confirmationTtlMs: 4_000)
            let demo = SyntheticDemoTarget()
            _ = try bridge.startSession(target: demo.selectableWindow, nowMs: 10_000)

            func stage(_ cmd: String, at now: UInt64) throws -> UInt64 {
                demo.reset()
                _ = try bridge.ingestSnapshot(demo.captureSnapshot(nowMs: now))
                let res = try bridge.submitCommand(cmd, source: .typed, nowMs: now + 10)
                guard res.kind == "pending_created", let id = res.pending?.requestId else {
                    throw Failure(description: "failed to stage \(cmd): \(res)")
                }
                return id
            }

            let r1 = try stage("press Export Mix", at: 10_100)
            demo.renameControl(id: "demo-btn-export", to: "Delete Mix")
            let d1 = try bridge.confirmPress(requestId: r1, freshSnapshot: demo.captureSnapshot(nowMs: 10_150), nowMs: 10_150)
            try expect(d1.reason == "control_label_changed", "expected control_label_changed, got \(d1.reason ?? "nil")")

            let r2 = try stage("press Export Mix", at: 10_200)
            demo.replaceControlIdentity(id: "demo-btn-export", newId: "demo-btn-export-new")
            let d2 = try bridge.confirmPress(requestId: r2, freshSnapshot: demo.captureSnapshot(nowMs: 10_250), nowMs: 10_250)
            try expect(d2.reason == "control_identity_changed", "expected control_identity_changed, got \(d2.reason ?? "nil")")

            let r3 = try stage("press Mute Bus", at: 10_300)
            demo.setEnabled(id: "demo-btn-mute", enabled: false)
            let d3 = try bridge.confirmPress(requestId: r3, freshSnapshot: demo.captureSnapshot(nowMs: 10_350), nowMs: 10_350)
            try expect(d3.reason == "control_disabled", "expected control_disabled, got \(d3.reason ?? "nil")")

            let r4 = try stage("press Save Draft", at: 10_400)
            demo.removeControl(id: "demo-btn-save")
            let d4 = try bridge.confirmPress(requestId: r4, freshSnapshot: demo.captureSnapshot(nowMs: 10_450), nowMs: 10_450)
            try expect(d4.reason == "control_missing", "expected control_missing, got \(d4.reason ?? "nil")")

            let r5 = try stage("press Save Draft", at: 10_500)
            demo.addDuplicateLabel(fromId: "demo-btn-save", newId: "demo-btn-save-2")
            let d5 = try bridge.confirmPress(requestId: r5, freshSnapshot: demo.captureSnapshot(nowMs: 10_550), nowMs: 10_550)
            try expect(d5.reason == "ambiguous_match", "expected ambiguous_match, got \(d5.reason ?? "nil")")

            let r6 = try stage("press Deploy Staging", at: 10_600)
            demo.setFocusState(focused: false, frontmostWindowId: "")
            let d6 = try bridge.confirmPress(requestId: r6, freshSnapshot: demo.captureSnapshot(nowMs: 10_650), nowMs: 10_650)
            try expect(d6.reason == "focus_lost", "expected focus_lost, got \(d6.reason ?? "nil")")

            let r7 = try stage("press Deploy Staging", at: 10_700)
            demo.setFocusState(focused: false, frontmostWindowId: "mac:999:42")
            let d7 = try bridge.confirmPress(requestId: r7, freshSnapshot: demo.captureSnapshot(nowMs: 10_750), nowMs: 10_750)
            try expect(d7.reason == "window_switched", "expected window_switched, got \(d7.reason ?? "nil")")

            let r8 = try stage("press Export Mix", at: 10_800)
            let d8 = try bridge.confirmPress(requestId: r8, freshSnapshot: demo.captureSnapshot(nowMs: 16_000), nowMs: 16_000)
            try expect(d8.reason == "expired", "expected expired, got \(d8.reason ?? "nil")")

            let r9 = try stage("press Export Mix", at: 17_000)
            _ = try bridge.stopSession(nowMs: 17_020)
            let d9 = try bridge.confirmPress(requestId: r9, freshSnapshot: demo.captureSnapshot(nowMs: 17_050), nowMs: 17_050)
            try expect(d9.reason == "session_stopped", "expected session_stopped, got \(d9.reason ?? "nil")")
        }

        check("window_binding_rejects_missing_cg_window_and_never_falls_back_to_remaining_window") {
            let remainingWin = SyntheticHandle("other-remaining-window")
            let res = WindowIdentityBinder.bindUniqueWindow(
                expectedCgWindowNumber: 42,
                expectedPid: 500,
                liveCGWindow: nil,
                axCandidates: [
                    WindowMatchCandidate(
                        handle: remainingWin,
                        title: "Document",
                        frame: CGRect(x: 100, y: 100, width: 800, height: 600)
                    ),
                ],
                pinnedHandle: nil,
                handlesEqual: { $0 === $1 }
            )
            guard case .failure(.cgWindowMissingOrChanged) = res else {
                throw Failure(description: "must reject when CG window vanished")
            }

            // Even if CG window still exists but only a non-matching same-app window remains:
            let liveCG = LiveCGWindowMeta(
                cgWindowNumber: 42,
                ownerPid: 500,
                layer: 0,
                title: "Target Doc",
                bounds: CGRect(x: 100, y: 100, width: 800, height: 600)
            )
            let mismatchRes = WindowIdentityBinder.bindUniqueWindow(
                expectedCgWindowNumber: 42,
                expectedPid: 500,
                liveCGWindow: liveCG,
                axCandidates: [
                    WindowMatchCandidate(
                        handle: remainingWin,
                        title: "Different Doc",
                        frame: CGRect(x: 300, y: 200, width: 640, height: 480)
                    ),
                ],
                pinnedHandle: nil,
                handlesEqual: { $0 === $1 }
            )
            guard case .failure(.noMatchingAXWindow) = mismatchRes else {
                throw Failure(description: "must never fall back to remaining same-app window")
            }
        }

        check("window_binding_rejects_ambiguous_same_app_ties") {
            let winA = SyntheticHandle("win-a")
            let winB = SyntheticHandle("win-b")
            let bounds = CGRect(x: 120, y: 80, width: 700, height: 500)
            let liveCG = LiveCGWindowMeta(
                cgWindowNumber: 77,
                ownerPid: 501,
                layer: 0,
                title: "Untitled",
                bounds: bounds
            )
            let res = WindowIdentityBinder.bindUniqueWindow(
                expectedCgWindowNumber: 77,
                expectedPid: 501,
                liveCGWindow: liveCG,
                axCandidates: [
                    WindowMatchCandidate(handle: winA, title: "Untitled", frame: bounds),
                    WindowMatchCandidate(handle: winB, title: "Untitled", frame: bounds),
                ],
                pinnedHandle: nil,
                handlesEqual: { $0 === $1 }
            )
            guard case .failure(.ambiguousAXWindowTie) = res else {
                throw Failure(description: "must reject tie between identical same-app windows")
            }
        }

        check("window_and_control_pinning_reject_identical_title_path_label_replacements") {
            let origWin = SyntheticHandle("ax-win-orig")
            let replacedWin = SyntheticHandle("ax-win-replacement")
            let bounds = CGRect(x: 50, y: 50, width: 900, height: 600)
            let liveCG = LiveCGWindowMeta(
                cgWindowNumber: 88,
                ownerPid: 600,
                layer: 0,
                title: "Mixer",
                bounds: bounds
            )

            // Initial bind succeeds uniquely.
            let initial = WindowIdentityBinder.bindUniqueWindow(
                expectedCgWindowNumber: 88,
                expectedPid: 600,
                liveCGWindow: liveCG,
                axCandidates: [WindowMatchCandidate(handle: origWin, title: "Mixer", frame: bounds)],
                pinnedHandle: nil,
                handlesEqual: { $0 === $1 }
            )
            guard case .success(let boundWin) = initial else {
                throw Failure(description: "expected unique initial bind")
            }
            try expect(boundWin.handle === origWin, "bound original window")

            // Identical title + bounds window with a NEW handle fails pinned identity check.
            let afterWinReplace = WindowIdentityBinder.bindUniqueWindow(
                expectedCgWindowNumber: 88,
                expectedPid: 600,
                liveCGWindow: liveCG,
                axCandidates: [WindowMatchCandidate(handle: replacedWin, title: "Mixer", frame: bounds)],
                pinnedHandle: origWin,
                handlesEqual: { $0 === $1 }
            )
            guard case .failure(.pinnedWindowReplaced) = afterWinReplace else {
                throw Failure(description: "identical title/bounds replacement window must fail pinned CFEqual check")
            }

            // Same window, but staged button replaced by a new element instance with identical path & label.
            let origBtn = SyntheticHandle("ax-btn-orig")
            let replacedBtn = SyntheticHandle("ax-btn-replacement")
            let samePin = WindowIdentityBinder.verifyPinnedControl(
                stagedWindow: origWin,
                stagedElement: origBtn,
                freshWindow: origWin,
                freshElement: origBtn,
                handlesEqual: { $0 === $1 }
            )
            try expect(samePin, "identical window + element handle passes pin check")

            let replacedPin = WindowIdentityBinder.verifyPinnedControl(
                stagedWindow: origWin,
                stagedElement: origBtn,
                freshWindow: origWin,
                freshElement: replacedBtn,
                handlesEqual: { $0 === $1 }
            )
            try expect(!replacedPin, "replaced element handle must fail pin check even with identical path/label")

            // Verify end-to-end rejection when host rewrites identity on pin mismatch.
            let bridge = try RustBridge(confirmationTtlMs: 5_000)
            let demo = SyntheticDemoTarget()
            _ = try bridge.startSession(target: demo.selectableWindow, nowMs: 20_000)
            _ = try bridge.ingestSnapshot(demo.captureSnapshot(nowMs: 20_010))
            let staged = try bridge.submitCommand("press Export Mix", source: .typed, nowMs: 20_020)
            guard let reqId = staged.pending?.requestId else { throw Failure(description: "missing reqId") }

            let baseSnap = demo.captureSnapshot(nowMs: 20_050)
            let rewrittenControls = baseSnap.controls.map { ctrl -> CueControl in
                if ctrl.id == "demo-btn-export" {
                    return CueControl(
                        id: ctrl.id + ":replaced",
                        label: ctrl.label,
                        role: ctrl.role,
                        enabled: ctrl.enabled,
                        visible: ctrl.visible
                    )
                }
                return ctrl
            }
            let replacedSnap = ControlSnapshotPayload(
                windowId: baseSnap.windowId,
                windowTitle: baseSnap.windowTitle,
                appName: baseSnap.appName,
                appPid: baseSnap.appPid,
                windowFocused: baseSnap.windowFocused,
                frontmostWindowId: baseSnap.frontmostWindowId,
                controls: rewrittenControls,
                capturedAtMs: 20_050
            )
            let decision = try bridge.confirmPress(requestId: reqId, freshSnapshot: replacedSnap, nowMs: 20_050)
            try expect(
                decision.kind == "rejected" && decision.reason == "control_identity_changed",
                "pin mismatch must reject with control_identity_changed"
            )
        }

        check("voice_callback_gate_invalidates_stale_callbacks_on_stop_or_close") {
            var gate = VoiceCallbackGate()
            let g1 = gate.beginSession()
            try expect(gate.isValid(generation: g1), "active generation is valid")

            // Stop or window close invalidates g1 immediately.
            _ = gate.invalidate()
            try expect(!gate.isValid(generation: g1), "stale callback from g1 rejected after Stop/close")

            // Even after a later Voice start (g2), stale callbacks from g1 stay rejected.
            let g2 = gate.beginSession()
            try expect(!gate.isValid(generation: g1), "stale g1 callback rejected even after restart")
            try expect(gate.isValid(generation: g2), "new g2 generation is valid")
        }

        check("speech_pause_redirect_and_stale_timer_or_final") {
            // Simulate cumulative partial transcripts, a pause and a late final from Apple.
            // No audio hardware or recognizer is used in this test.
            let bridge = try RustBridge(confirmationTtlMs: 5_000)
            let demo = SyntheticDemoTarget()
            _ = try bridge.startSession(target: demo.selectableWindow, nowMs: 1_000)
            _ = try bridge.ingestSnapshot(demo.captureSnapshot(nowMs: 1_050))
            var gate = VoiceCallbackGate()
            let first = gate.beginSession()
            guard let early = gate.notePartial(generation: first),
                  let complete = gate.notePartial(generation: first) else {
                throw Failure(description: "partial transcript lost")
            }
            try expect(gate.finish(generation: first, revision: early) == nil, "stale timer won")
            guard let second = gate.finish(generation: first, revision: complete) else {
                throw Failure(description: "pause must rotate recognition request")
            }
            let export = try bridge.submitCommand("press Export Mix", source: .voiceFinal, nowMs: 2_000)
            try expect(export.pending?.controlId == "demo-btn-export", "missing first command")
            try expect(gate.notePartial(generation: first) == nil, "prior request must not append words")
            try expect(gate.finish(generation: first) == nil, "late final committed twice")
            guard let redirect = gate.notePartial(generation: second),
                  let third = gate.finish(generation: second) else {
                throw Failure(description: "redirect needs its own recognition request")
            }
            let save = try bridge.submitCommand("instead Save Draft", source: .voiceFinal, nowMs: 2_300)
            try expect(save.pending?.controlId == "demo-btn-save", "follow-up must replace the first command")
            try expect(save.replacedRequestId == export.pending?.requestId, "wrong command replaced")
            try expect(gate.finish(generation: second, revision: redirect) == nil, "timer duplicated final")
            let stopped = try bridge.ingestPartialTranscript("stop", nowMs: 2_400)
            try expect(stopped.kind == "cancelled", "partial stop must cancel after redirect")
            _ = gate.invalidate()
            try expect(gate.finish(generation: third) == nil, "late callback resumed voice after stop")
            let status = try bridge.status(nowMs: 2_450)
            try expect(status.pending == nil, "interrupted press must be gone")
        }

        check("voice_on_device_policy_fails_closed") {
            let noOnDevice = OnDeviceVoiceController.evaluatePolicy(
                recognizerAvailable: true,
                supportsOnDevice: false,
                speechAuthorized: true,
                micAuthorized: true
            )
            try expect(!noOnDevice.allowed, "must fail closed when on-device unavailable")

            let noMic = OnDeviceVoiceController.evaluatePolicy(
                recognizerAvailable: true,
                supportsOnDevice: true,
                speechAuthorized: true,
                micAuthorized: false
            )
            try expect(!noMic.allowed, "must fail closed when mic denied")

            let noSpeech = OnDeviceVoiceController.evaluatePolicy(
                recognizerAvailable: true,
                supportsOnDevice: true,
                speechAuthorized: false,
                micAuthorized: true
            )
            try expect(!noSpeech.allowed, "must fail closed when speech denied")

            let ok = OnDeviceVoiceController.evaluatePolicy(
                recognizerAvailable: true,
                supportsOnDevice: true,
                speechAuthorized: true,
                micAuthorized: true
            )
            try expect(ok.allowed, "allowed only when all on-device preconditions hold")
        }

        print("SUMMARY: \(passed) passed, \(failed) failed")
        return failed == 0 ? 0 : 1
    }
}
