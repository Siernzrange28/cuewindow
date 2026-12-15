import AppKit
import Foundation

@MainActor
enum DemoWalkthroughRunner {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func run(outputDirectoryPath: String) -> Int32 {
        let trimmed = outputDirectoryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("-") else {
            fputs("ERROR: --demo-walkthrough requires a new output directory path.\n", stderr)
            return 2
        }

        let outputURL = URL(fileURLWithPath: trimmed).standardizedFileURL
        let fm = FileManager.default
        if fm.fileExists(atPath: outputURL.path) {
            fputs("ERROR: refusing to overwrite existing path: \(outputURL.path)\n", stderr)
            return 2
        }

        do {
            try fm.createDirectory(at: outputURL, withIntermediateDirectories: true, attributes: nil)
        } catch {
            fputs("ERROR: failed to create output directory \(outputURL.path): \(error)\n", stderr)
            return 2
        }

        // Run AppKit completely offscreen: prohibited activation policy, never orderFront,
        // zero AX/window-list queries, zero microphone/speech access, zero screen capture.
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        print("CueWindow --demo-walkthrough (offscreen AppKit synthetic demo, output=\(outputURL.path))")

        var passed = 0
        var failed = 0

        func runProfile(name: String, size: NSSize, capturePNGs: Bool) {
            let controller = CueWindowController(demoOnly: true)
            defer { controller.shutdownEverything() }

            controller.panel.setContentSize(size)

            func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
                if !condition() {
                    throw Failure(description: "[\(name)] \(message)")
                }
            }

            func verifyLayoutAndRender(stepFile: String) throws {
                guard let contentView = controller.panel.contentView else {
                    throw Failure(description: "[\(name)] missing panel contentView")
                }
                contentView.layoutSubtreeIfNeeded()
                let bounds = contentView.bounds
                // Assert panel did NOT unexpectedly grow or shrink from the requested window size!
                try expect(
                    abs(bounds.width - size.width) <= 1.0 && abs(bounds.height - size.height) <= 1.0,
                    "contentView resized unexpectedly from \(size) to \(bounds.size)"
                )

                // Keep text container width synced to the log scroll view width for offscreen rendering.
                if let logScroll = controller.logTextView.enclosingScrollView {
                    let textW = max(120, logScroll.contentSize.width)
                    controller.logTextView.frame.size.width = textW
                    controller.logTextView.textContainer?.containerSize = NSSize(
                        width: textW,
                        height: CGFloat.greatestFiniteMagnitude
                    )
                    controller.logTextView.layoutManager?.ensureLayout(for: controller.logTextView.textContainer!)
                }

                let visibleControls = controller.visibleActionControls()
                var visualFrames: [(name: String, rect: CGRect)] = []
                var fullFrames: [(name: String, rect: CGRect)] = []

                for (ctrlName, view) in visibleControls {
                    try expect(!view.isHidden, "\(ctrlName) unexpectedly hidden")
                    if let nsCtrl = view as? NSControl {
                        try expect(nsCtrl.isEnabled, "\(ctrlName) is not enabled/actionable")
                    }
                    // Compare BOTH visual alignment rect AND full bounds (focus-ring frame).
                    let visualRect = view.alignmentRect(forFrame: view.bounds)
                    let visualInRoot = view.convert(visualRect, to: contentView)
                    let fullInRoot = view.convert(view.bounds, to: contentView)

                    try expect(visualInRoot.width >= 20 && visualInRoot.height >= 16,
                               "\(ctrlName) has tiny/zero alignment rect \(visualInRoot)")
                    let container = bounds.insetBy(dx: -1.0, dy: -1.0)
                    try expect(container.contains(visualInRoot),
                               "\(ctrlName) alignment rect clipped outside \(bounds): \(visualInRoot)")
                    try expect(container.contains(fullInRoot),
                               "\(ctrlName) full bounds clipped outside \(bounds): \(fullInRoot)")
                    visualFrames.append((ctrlName, visualInRoot))
                    fullFrames.append((ctrlName, fullInRoot))
                }

                // Ensure no two visible action controls overlap in visual alignment rects.
                for i in 0..<visualFrames.count {
                    for j in (i + 1)..<visualFrames.count {
                        let overlap = visualFrames[i].rect.intersection(visualFrames[j].rect)
                        if !overlap.isNull && overlap.width > 0.5 && overlap.height > 0.5 {
                            throw Failure(
                                description: "[\(name)] alignment rect overlap: \(visualFrames[i].name) \(visualFrames[i].rect) vs \(visualFrames[j].name) \(visualFrames[j].rect)"
                            )
                        }
                    }
                }

                // Also ensure same-row horizontal siblings do not overlap even in full focus-ring bounds.
                for i in 0..<fullFrames.count {
                    for j in (i + 1)..<fullFrames.count {
                        let sameRow = abs(fullFrames[i].rect.midY - fullFrames[j].rect.midY) < 4.0
                        if sameRow {
                            let overlap = fullFrames[i].rect.intersection(fullFrames[j].rect)
                            if !overlap.isNull && overlap.width > 2.5 && overlap.height > 2.5 {
                                throw Failure(
                                    description: "[\(name)] horizontal focus-ring overlap: \(fullFrames[i].name) \(fullFrames[i].rect) vs \(fullFrames[j].name) \(fullFrames[j].rect)"
                                )
                            }
                        }
                    }
                }

                // Verify safety log has visible non-empty text.
                try expect(!controller.logTextView.string.isEmpty, "safety log must not be blank")

                if capturePNGs {
                    guard let rep = contentView.bitmapImageRepForCachingDisplay(in: bounds) else {
                        throw Failure(description: "[\(name)] failed to create bitmap rep for \(stepFile)")
                    }
                    controller.panel.effectiveAppearance.performAsCurrentDrawingAppearance {
                        contentView.cacheDisplay(in: bounds, to: rep)
                    }
                    guard let pngData = rep.representation(using: .png, properties: [:]) else {
                        throw Failure(description: "[\(name)] failed to encode PNG for \(stepFile)")
                    }
                    let dest = outputURL.appendingPathComponent(stepFile)
                    try expect(!fm.fileExists(atPath: dest.path), "refusing to overwrite \(dest.path)")
                    try pngData.write(to: dest, options: .withoutOverwriting)
                }
            }

            func runTyped(_ command: String) {
                controller.commandField.stringValue = command
                controller.runCommandButton.performClick(nil)
            }

            func totalDemoPresses() -> Int {
                controller.demoTarget.controls.reduce(0) { $0 + $1.pressCount }
            }

            do {
                // Step 01: Initial stopped panel
                try expect(controller.latestStatus?.running == false, "must start stopped")
                try expect(controller.pendingCard.isHidden, "pendingCard must be hidden initially")
                try verifyLayoutAndRender(stepFile: "\(name)-01-initial.png")

                // Step 02: Click Start Observing
                controller.startStopButton.performClick(nil)
                try expect(controller.latestStatus?.running == true, "session must be running after Start")
                try expect(controller.latestStatus?.visibleControlCount == 5, "expected 5 synthetic controls")
                try verifyLayoutAndRender(stepFile: "\(name)-02-started.png")

                // Step 03: press Export Mix
                runTyped("press Export Mix")
                try expect(controller.latestStatus?.pending?.controlLabel == "Export Mix", "pending must be Export Mix")
                try expect(!controller.pendingCard.isHidden, "pendingCard must be visible")
                try verifyLayoutAndRender(stepFile: "\(name)-03-staged-export.png")

                // Step 04: instead Save Draft
                runTyped("instead Save Draft")
                try expect(controller.latestStatus?.pending?.controlLabel == "Save Draft", "pending must redirect to Save Draft")
                try expect(!controller.pendingCard.isHidden, "pendingCard must stay visible after redirection")
                try verifyLayoutAndRender(stepFile: "\(name)-04-redirected-save.png")

                // Step 05: Cancel via actual Cancel button
                controller.cancelPendingButton.performClick(nil)
                try expect(controller.latestStatus?.pending == nil, "no pending after Cancel")
                try expect(controller.pendingCard.isHidden, "pendingCard hidden after Cancel")
                try verifyLayoutAndRender(stepFile: "\(name)-05-cancelled.png")

                // Step 06: press Toggle Grid
                runTyped("press Toggle Grid")
                try expect(controller.latestStatus?.pending?.controlLabel == "Toggle Grid", "pending must be Toggle Grid")
                try expect(!controller.pendingCard.isHidden, "pendingCard visible for Toggle Grid")
                try verifyLayoutAndRender(stepFile: "\(name)-06-staged-grid.png")

                // Step 07: Confirm once via actual Confirm Single Press button
                controller.confirmPressButton.performClick(nil)
                try expect(controller.latestStatus?.pending == nil, "pending cleared after Confirm")
                try expect(controller.pendingCard.isHidden, "pendingCard hidden after Confirm")
                try expect(controller.demoTarget.pressCount(for: "demo-chk-grid") == 1, "Toggle Grid press count must be 1")
                try expect(totalDemoPresses() == 1, "total demo presses must be exactly 1")
                try verifyLayoutAndRender(stepFile: "\(name)-07-confirmed-grid.png")

                // Step 08: press Export Mix again
                runTyped("press Export Mix")
                try expect(controller.latestStatus?.pending?.controlLabel == "Export Mix", "pending must be Export Mix before rename")
                try expect(!controller.pendingCard.isHidden, "pendingCard visible before rename")
                try verifyLayoutAndRender(stepFile: "\(name)-08-staged-export-before-rename.png")

                // Step 09: Click Rename Target, then Confirm Single Press -> must reject and leave zero pending & pressCount == 1
                controller.demoRenameButton.performClick(nil)
                controller.confirmPressButton.performClick(nil)
                try expect(controller.latestStatus?.pending == nil, "no pending after rename rejection")
                try expect(controller.pendingCard.isHidden, "pendingCard hidden after rename rejection")
                try expect(controller.feedbackLabel.stringValue.contains("control_label_changed"),
                           "feedback must report control_label_changed, got: \(controller.feedbackLabel.stringValue)")
                try expect(controller.demoTarget.pressCount(for: "demo-btn-export") == 0, "Export Mix must not be pressed")
                try expect(totalDemoPresses() == 1, "total demo presses must remain 1 after rejected rename")
                try verifyLayoutAndRender(stepFile: "\(name)-09-rejected-after-rename.png")

                // Step 10: Click Stop Observing
                controller.startStopButton.performClick(nil)
                try expect(controller.latestStatus?.running == false, "session must be stopped")
                try expect(controller.latestStatus?.pending == nil, "no pending after Stop")
                try expect(controller.pendingCard.isHidden, "pendingCard hidden after Stop")
                try verifyLayoutAndRender(stepFile: "\(name)-10-stopped.png")

                // Model a picker refresh with a disappearing target. No real windows are enumerated.
                controller.demoResetButton.performClick(nil)
                controller.startStopButton.performClick(nil)
                runTyped("press Export Mix")
                controller.refreshWindowsButton.performClick(nil)
                try expect(controller.latestStatus?.pending != nil, "refresh lost a present target")
                runTyped("instead Missing Button")
                try expect(controller.latestStatus?.pending == nil && controller.pendingCard.isHidden,
                           "failed redirection left an active press")
                runTyped("press Export Mix")
                try expect(controller.latestStatus?.pending != nil, "disappearance test needs a pending press")
                let replacement = SelectableWindow(windowId: "demo:replacement", cgWindowNumber: 0,
                    windowTitle: "Replacement", appName: "Demo", appPid: 0, bounds: .zero, isDemo: true)
                controller.updateWindowList([replacement])
                try expect(controller.latestStatus?.running == false, "observation transferred to fallback")
                try expect(controller.latestStatus?.pending == nil && controller.pendingCard.isHidden,
                           "disappearing window left a pending press")
                try expect(controller.startStopButton.title == "Start Observing" && totalDemoPresses() == 0,
                           "fallback should be stopped with no presses")
                let twins = [61, 62].map { number in
                    SelectableWindow(windowId: "mac:1:\(number)", cgWindowNumber: number,
                        windowTitle: "Same Title", appName: "Demo", appPid: 1, bounds: .zero, isDemo: false)
                }
                // Metadata only. Both entries remain unselected, and demoOnly bars live access.
                controller.updateWindowList([replacement] + twins)
                try expect(controller.targetPopup.numberOfItems == 3, "duplicate titles collapsed picker rows")
                try expect(controller.targetPopup.itemTitles[1] != controller.targetPopup.itemTitles[2],
                           "identically titled windows must be distinguishable")
                try expect(controller.targetPopup.indexOfSelectedItem == 0, "picker changed target")
                print("PASS  \(name) refresh, missing redirect, and disappearance")
                print("PASS  walkthrough_\(name) (\(Int(size.width))x\(Int(size.height)), 10 steps, layout+PNGs verified)")
                passed += 1
            } catch {
                print("FAIL  walkthrough_\(name): \(error)")
                failed += 1
            }
        }

        runProfile(name: "default", size: CueWindowController.defaultWindowSize, capturePNGs: true)
        runProfile(name: "minsize", size: CueWindowController.minimumWindowSize, capturePNGs: true)

        print("WALKTHROUGH SUMMARY: \(passed) passed, \(failed) failed, output=\(outputURL.path)")
        return failed == 0 ? 0 : 1
    }
}
