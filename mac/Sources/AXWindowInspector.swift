import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Live CoreGraphics window metadata for a single CGWindowID verification.
struct LiveCGWindowMeta: Equatable, Sendable {
    let cgWindowNumber: Int
    let ownerPid: Int32
    let layer: Int
    let title: String
    let bounds: CGRect
}

/// Candidate window record used by `WindowIdentityBinder` (works for both live AXUIElement
/// windows and synthetic test tokens).
struct WindowMatchCandidate<Handle> {
    let handle: Handle
    let title: String
    let frame: CGRect?
}

enum WindowBindingError: Equatable, Error {
    case cgWindowMissingOrChanged
    case noMatchingAXWindow
    case ambiguousAXWindowTie
    case pinnedWindowReplaced
}

/// Pure, strict window & element identity binder shared by live AX inspection and headless tests.
///
/// Guarantees:
/// - Selected CGWindowID + PID must still be present on screen at layer 0.
/// - AX window match must satisfy bounds/title tolerance AND be strictly unique (rejects ties;
///   never falls back to another or last remaining same-app window).
/// - Once pinned, every subsequent snapshot & confirmation must pass handle identity equality
///   (`CFEqual` for `AXUIElement`), rejecting identical-title/bounds replacements.
enum WindowIdentityBinder {
    static let positionTolerance: CGFloat = 18.0
    static let sizeTolerance: CGFloat = 24.0

    static func bindUniqueWindow<Handle>(
        expectedCgWindowNumber: Int,
        expectedPid: Int32,
        liveCGWindow: LiveCGWindowMeta?,
        axCandidates: [WindowMatchCandidate<Handle>],
        pinnedHandle: Handle?,
        handlesEqual: (Handle, Handle) -> Bool
    ) -> Result<WindowMatchCandidate<Handle>, WindowBindingError> {
        guard let cg = liveCGWindow,
              cg.cgWindowNumber == expectedCgWindowNumber,
              cg.ownerPid == expectedPid,
              cg.layer == 0,
              cg.bounds.width >= 1,
              cg.bounds.height >= 1
        else {
            return .failure(.cgWindowMissingOrChanged)
        }

        // If already pinned, the pinned AX handle MUST still exist among the app's live windows
        // and still match the live CG window bounds/title.
        var matching: [(candidate: WindowMatchCandidate<Handle>, score: Int)] = []

        for candidate in axCandidates {
            guard let frame = candidate.frame else { continue }
            let dx = abs(frame.origin.x - cg.bounds.origin.x)
            let dy = abs(frame.origin.y - cg.bounds.origin.y)
            let dw = abs(frame.size.width - cg.bounds.size.width)
            let dh = abs(frame.size.height - cg.bounds.size.height)

            guard dx <= positionTolerance,
                  dy <= positionTolerance,
                  dw <= sizeTolerance,
                  dh <= sizeTolerance
            else {
                continue
            }

            // If CoreGraphics reports a non-empty title, require exact title agreement too.
            let cgTitle = cg.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let axTitle = candidate.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cgTitle.isEmpty && axTitle != cgTitle {
                continue
            }

            let deltaPenalty = Int((dx + dy + dw + dh).rounded())
            let titleBonus = (!cgTitle.isEmpty && axTitle == cgTitle) ? 1_000 : 0
            let score = 500 + titleBonus - deltaPenalty
            matching.append((candidate, score))
        }

        guard !matching.isEmpty else {
            return .failure(.noMatchingAXWindow)
        }

        // If we have a pinned handle, check whether the pinned handle itself is uniquely matched.
        if let pinned = pinnedHandle {
            let pinnedMatches = matching.filter { handlesEqual($0.candidate.handle, pinned) }
            guard pinnedMatches.count == 1 else {
                return .failure(.pinnedWindowReplaced)
            }
            // Also reject if another distinct same-app window tied for the exact same bounds+title.
            if matching.count > 1 {
                let topScore = matching.map(\.score).max() ?? Int.min
                let topScorers = matching.filter { $0.score == topScore }
                if topScorers.count > 1 {
                    return .failure(.ambiguousAXWindowTie)
                }
            }
            return .success(pinnedMatches[0].candidate)
        }

        // Initial binding: strictly require a single unambiguous best match — reject ties!
        let maxScore = matching.map(\.score).max() ?? Int.min
        let best = matching.filter { $0.score == maxScore }
        guard best.count == 1 else {
            return .failure(.ambiguousAXWindowTie)
        }
        return .success(best[0].candidate)
    }

    /// Verifies that both the pinned window handle and staged control handle still match the
    /// freshly resolved handles (using `CFEqual` for `AXUIElement`), catching replacement controls
    /// even when title, AX tree path, and visible label are identical.
    static func verifyPinnedControl<Handle>(
        stagedWindow: Handle,
        stagedElement: Handle,
        freshWindow: Handle?,
        freshElement: Handle?,
        handlesEqual: (Handle, Handle) -> Bool
    ) -> Bool {
        guard let fw = freshWindow, let fe = freshElement else {
            return false
        }
        return handlesEqual(stagedWindow, fw) && handlesEqual(stagedElement, fe)
    }
}

struct LiveAXSnapshotResult {
    let payload: ControlSnapshotPayload
    let windowElement: AXUIElement?
    let elementsByControlId: [String: AXUIElement]
    let bindingError: WindowBindingError?
}

struct StagedLiveControlPin {
    let requestId: UInt64
    let controlId: String
    let windowElement: AXUIElement
    let controlElement: AXUIElement
}

final class AXWindowInspector {
    private static let allowedRoles: Set<String> = [
        kAXButtonRole as String,
        kAXCheckBoxRole as String,
        kAXRadioButtonRole as String,
        kAXPopUpButtonRole as String,
        kAXMenuButtonRole as String,
        "AXTab",
        "AXDisclosureTriangle",
    ]

    private static let skippedPrivateRoles: Set<String> = [
        "AXSecureTextField",
        kAXTextFieldRole as String,
        kAXTextAreaRole as String,
        kAXComboBoxRole as String,
        "AXSearchField",
        "AXPasswordField",
    ]

    private static let maxDepth = 12
    private static let maxVisitedNodes = 420
    private static let maxCollectedControls = 120

    private var pinnedTargetWindowId: String?
    private var pinnedWindowElement: AXUIElement?
    private var stagedControlPin: StagedLiveControlPin?

    func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        if !prompt {
            return AXIsProcessTrusted()
        }
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    /// Clear all pinned AX window and staged control handles (called on Stop, target change, or close).
    func clearPins() {
        pinnedTargetWindowId = nil
        pinnedWindowElement = nil
        stagedControlPin = nil
    }

    /// Clear only the staged button pin (called on cancel, invalidation, or post-confirm).
    func clearStagedControlPin() {
        stagedControlPin = nil
    }

    /// Retain the exact `AXUIElement` window and control handles when a press request is staged.
    func pinStagedControl(
        requestId: UInt64,
        controlId: String,
        windowElement: AXUIElement,
        controlElement: AXUIElement
    ) {
        stagedControlPin = StagedLiveControlPin(
            requestId: requestId,
            controlId: controlId,
            windowElement: windowElement,
            controlElement: controlElement
        )
    }

    /// Pin the uniquely matched `AXUIElement` window at session start. Fails closed if the CG
    /// window disappeared, belongs to another PID, or ties with another same-app window.
    func pinTargetWindow(for target: SelectableWindow) -> Result<AXUIElement, WindowBindingError> {
        clearPins()
        guard AXIsProcessTrusted() else {
            return .failure(.noMatchingAXWindow)
        }
        let bound = resolvePinnedOrBindWindow(for: target, existingPin: nil)
        switch bound {
        case .success(let candidate):
            pinnedTargetWindowId = target.windowId
            pinnedWindowElement = candidate.handle
            return .success(candidate.handle)
        case .failure(let err):
            return .failure(err)
        }
    }

    /// Lists selectable on-screen standard application windows using window metadata only
    /// (never captures screenshots or pixels).
    func listSelectableWindows() -> [SelectableWindow] {
        let myPid = ProcessInfo.processInfo.processIdentifier
        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return []
        }

        var results: [SelectableWindow] = []
        var seenIds = Set<String>()

        for entry in list {
            guard let layer = entry[kCGWindowLayer as String] as? Int, layer == 0 else {
                continue
            }
            guard let pid = entry[kCGWindowOwnerPID as String] as? Int32, pid != myPid else {
                continue
            }
            guard let windowNumber = entry[kCGWindowNumber as String] as? Int else {
                continue
            }
            guard let appName = entry[kCGWindowOwnerName as String] as? String, !appName.isEmpty else {
                continue
            }
            guard let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  bounds.width >= 140,
                  bounds.height >= 90
            else {
                continue
            }

            let rawTitle = (entry[kCGWindowName as String] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let windowId = "mac:\(pid):\(windowNumber)"
            guard seenIds.insert(windowId).inserted else { continue }

            results.append(
                SelectableWindow(
                    windowId: windowId,
                    cgWindowNumber: windowNumber,
                    windowTitle: rawTitle.isEmpty ? "\(appName) Window" : rawTitle,
                    appName: appName,
                    appPid: pid,
                    bounds: bounds,
                    isDemo: false
                )
            )
        }

        results.sort { lhs, rhs in
            if lhs.appName.localizedCaseInsensitiveCompare(rhs.appName) != .orderedSame {
                return lhs.appName.localizedCaseInsensitiveCompare(rhs.appName) == .orderedAscending
            }
            return lhs.windowTitle.localizedCaseInsensitiveCompare(rhs.windowTitle) == .orderedAscending
        }

        return results
    }

    /// Reads visible pressable control labels from the single pinned macOS window via AXUIElement.
    func captureSnapshot(for target: SelectableWindow, nowMs: UInt64) -> LiveAXSnapshotResult {
        guard AXIsProcessTrusted() else {
            return emptySnapshot(for: target, nowMs: nowMs, frontmostWindowId: "", error: .noMatchingAXWindow)
        }

        let existingPin: AXUIElement? = (pinnedTargetWindowId == target.windowId) ? pinnedWindowElement : nil
        guard let activePin = existingPin else {
            return emptySnapshot(for: target, nowMs: nowMs, frontmostWindowId: "unpinned", error: .pinnedWindowReplaced)
        }

        let bound = resolvePinnedOrBindWindow(for: target, existingPin: activePin)
        guard case .success(let matchedWindow) = bound else {
            let err: WindowBindingError
            if case .failure(let e) = bound { err = e } else { err = .pinnedWindowReplaced }
            return emptySnapshot(for: target, nowMs: nowMs, frontmostWindowId: "stale-window", error: err)
        }

        let winEl = matchedWindow.handle
        let liveTitle = matchedWindow.title.isEmpty ? target.windowTitle : matchedWindow.title
        let (windowFocused, frontmostWindowId) = resolveFocusState(
            target: target,
            pinnedWindowElement: winEl
        )

        let windowFrame = matchedWindow.frame ?? readFrame(winEl)
        var controls: [CueControl] = []
        var elements: [String: AXUIElement] = [:]
        var visited = 0

        collectControls(
            element: winEl,
            path: "0",
            depth: 0,
            windowFrame: windowFrame,
            visited: &visited,
            controls: &controls,
            elements: &elements
        )

        let payload = ControlSnapshotPayload(
            windowId: target.windowId,
            windowTitle: liveTitle,
            appName: target.appName,
            appPid: target.appPid,
            windowFocused: windowFocused,
            frontmostWindowId: frontmostWindowId,
            controls: controls,
            capturedAtMs: nowMs
        )
        return LiveAXSnapshotResult(
            payload: payload,
            windowElement: winEl,
            elementsByControlId: elements,
            bindingError: nil
        )
    }

    /// Re-verifies staged `AXUIElement` window and button identity (`CFEqual`) against a fresh
    /// snapshot right before Rust confirmation. If a same-path/same-label element replaced the
    /// staged control, rewrites that control's ID in the snapshot so Rust deterministically
    /// rejects with `control_identity_changed`.
    func verifyStagedPinForConfirmation(
        requestId: UInt64,
        expectedControlId: String,
        freshResult: LiveAXSnapshotResult
    ) -> (snapshotForRust: ControlSnapshotPayload, verifiedElement: AXUIElement?) {
        guard let pin = stagedControlPin,
              pin.requestId == requestId,
              pin.controlId == expectedControlId
        else {
            return (rewriteControlIdentity(in: freshResult.payload, controlId: expectedControlId, suffix: ":unpinned"), nil)
        }

        let freshElement = freshResult.elementsByControlId[expectedControlId]
        let sameIdentity = WindowIdentityBinder.verifyPinnedControl(
            stagedWindow: pin.windowElement,
            stagedElement: pin.controlElement,
            freshWindow: freshResult.windowElement,
            freshElement: freshElement,
            handlesEqual: { CFEqual($0, $1) }
        )

        guard sameIdentity, let verified = freshElement else {
            return (rewriteControlIdentity(in: freshResult.payload, controlId: expectedControlId, suffix: ":replaced"), nil)
        }

        return (freshResult.payload, verified)
    }

    /// Performs at most one AXPress on a freshly `CFEqual`-verified AXUIElement matching the
    /// approved decision, rechecking focus and enabled state immediately prior to press.
    func performSinglePress(
        for target: SelectableWindow,
        windowElement: AXUIElement,
        element: AXUIElement,
        expectedLabel: String
    ) -> Result<String, CueHostError> {
        guard AXIsProcessTrusted() else {
            return .failure(CueHostError("Accessibility permission is not granted."))
        }
        guard let pinnedWin = pinnedWindowElement, CFEqual(pinnedWin, windowElement) else {
            return .failure(CueHostError("Pinned window changed immediately before press."))
        }
        let (focused, _) = resolveFocusState(target: target, pinnedWindowElement: pinnedWin)
        guard focused else {
            return .failure(CueHostError("Selected window lost focus right before AXPress; aborted."))
        }
        guard readBoolAttribute(element, kAXEnabledAttribute) == true else {
            return .failure(CueHostError("AX element became disabled right before press."))
        }
        let currentLabel = readSafePublicLabel(element)
        guard !currentLabel.isEmpty, currentLabel == expectedLabel else {
            return .failure(CueHostError("AX element label changed right before press."))
        }
        guard supportsPressAction(element) else {
            return .failure(CueHostError("AX element does not support AXPress."))
        }

        let err = AXUIElementPerformAction(element, kAXPressAction as CFString)
        if err == .success {
            return .success("Executed single AXPress on '\(expectedLabel)'.")
        }
        return .failure(CueHostError("AXPress failed with AXError(\(err.rawValue))."))
    }

    // MARK: - Private AX / CG Helpers

    private func rewriteControlIdentity(
        in payload: ControlSnapshotPayload,
        controlId: String,
        suffix: String
    ) -> ControlSnapshotPayload {
        let updatedControls = payload.controls.map { ctrl -> CueControl in
            if ctrl.id == controlId {
                return CueControl(
                    id: ctrl.id + suffix,
                    label: ctrl.label,
                    role: ctrl.role,
                    enabled: ctrl.enabled,
                    visible: ctrl.visible
                )
            }
            return ctrl
        }
        return ControlSnapshotPayload(
            windowId: payload.windowId,
            windowTitle: payload.windowTitle,
            appName: payload.appName,
            appPid: payload.appPid,
            windowFocused: payload.windowFocused,
            frontmostWindowId: payload.frontmostWindowId,
            controls: updatedControls,
            capturedAtMs: payload.capturedAtMs
        )
    }

    private func emptySnapshot(
        for target: SelectableWindow,
        nowMs: UInt64,
        frontmostWindowId: String,
        error: WindowBindingError
    ) -> LiveAXSnapshotResult {
        LiveAXSnapshotResult(
            payload: ControlSnapshotPayload(
                windowId: target.windowId,
                windowTitle: target.windowTitle,
                appName: target.appName,
                appPid: target.appPid,
                windowFocused: false,
                frontmostWindowId: frontmostWindowId,
                controls: [],
                capturedAtMs: nowMs
            ),
            windowElement: nil,
            elementsByControlId: [:],
            bindingError: error
        )
    }

    private func fetchLiveCGWindowMeta(windowNumber: Int) -> LiveCGWindowMeta? {
        guard windowNumber > 0 else { return nil }
        guard let list = CGWindowListCopyWindowInfo(
            [.optionIncludingWindow],
            CGWindowID(windowNumber)
        ) as? [[String: Any]],
            let entry = list.first
        else {
            return nil
        }

        guard let num = entry[kCGWindowNumber as String] as? Int,
              let pid = entry[kCGWindowOwnerPID as String] as? Int32,
              let layer = entry[kCGWindowLayer as String] as? Int,
              let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
              let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary)
        else {
            return nil
        }

        let title = (entry[kCGWindowName as String] as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return LiveCGWindowMeta(
            cgWindowNumber: num,
            ownerPid: pid,
            layer: layer,
            title: title,
            bounds: bounds
        )
    }

    private func resolvePinnedOrBindWindow(
        for target: SelectableWindow,
        existingPin: AXUIElement?
    ) -> Result<WindowMatchCandidate<AXUIElement>, WindowBindingError> {
        let liveCG = fetchLiveCGWindowMeta(windowNumber: target.cgWindowNumber)
        let appElement = AXUIElementCreateApplication(target.appPid)

        var windowsValue: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsValue)
        guard err == .success, let windows = windowsValue as? [AXUIElement], !windows.isEmpty else {
            return .failure(.noMatchingAXWindow)
        }

        let candidates: [WindowMatchCandidate<AXUIElement>] = windows.map { win in
            WindowMatchCandidate(
                handle: win,
                title: readStringAttribute(win, kAXTitleAttribute) ?? "",
                frame: readFrame(win)
            )
        }

        return WindowIdentityBinder.bindUniqueWindow(
            expectedCgWindowNumber: target.cgWindowNumber,
            expectedPid: target.appPid,
            liveCGWindow: liveCG,
            axCandidates: candidates,
            pinnedHandle: existingPin,
            handlesEqual: { CFEqual($0, $1) }
        )
    }

    private func resolveFocusState(
        target: SelectableWindow,
        pinnedWindowElement: AXUIElement
    ) -> (Bool, String) {
        guard let frontApp = NSWorkspace.shared.frontmostApplication else {
            return (false, "")
        }
        let frontPid = frontApp.processIdentifier
        if frontPid != target.appPid {
            return (false, "app:\(frontPid)")
        }

        let frontAxApp = AXUIElementCreateApplication(frontPid)
        var focusedValue: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(
            frontAxApp,
            kAXFocusedWindowAttribute as CFString,
            &focusedValue
        )
        guard err == .success, let focusedRaw = focusedValue,
              CFGetTypeID(focusedRaw) == AXUIElementGetTypeID() else {
            return (false, "app:\(frontPid):none")
        }
        let focusedWin = focusedRaw as! AXUIElement

        if CFEqual(focusedWin, pinnedWindowElement) {
            return (true, target.windowId)
        }

        let focusedTitle = readStringAttribute(focusedWin, kAXTitleAttribute) ?? "other"
        return (false, "mac:\(frontPid):focused:\(focusedTitle)")
    }

    private func collectControls(
        element: AXUIElement,
        path: String,
        depth: Int,
        windowFrame: CGRect?,
        visited: inout Int,
        controls: inout [CueControl],
        elements: inout [String: AXUIElement]
    ) {
        if depth > Self.maxDepth
            || visited >= Self.maxVisitedNodes
            || controls.count >= Self.maxCollectedControls
        {
            return
        }
        visited += 1

        let role = readStringAttribute(element, kAXRoleAttribute) ?? ""
        if Self.skippedPrivateRoles.contains(role) {
            // Never inspect or descend into private/text-entry controls.
            return
        }

        let subrole = readStringAttribute(element, kAXSubroleAttribute) ?? ""
        let isPressableRole = Self.allowedRoles.contains(role) || subrole == "AXTabButton"

        if isPressableRole && supportsPressAction(element) {
            let label = readSafePublicLabel(element)
            if !label.isEmpty {
                let enabled = readBoolAttribute(element, kAXEnabledAttribute) ?? true
                let visible = isVisibleInWindow(element: element, windowFrame: windowFrame)
                let identifier = readStringAttribute(element, kAXIdentifierAttribute) ?? ""
                // Preserve the path when an app supplies a giant or multiline identifier.
                // Rust caps IDs at 160 scalars. The staged AX handle is verified separately.
                let detailed = "ax:\(role):\(identifier):\(path)"
                let controlId = identifier.isEmpty || detailed.unicodeScalars.count > 160 ||
                    identifier.rangeOfCharacter(from: .controlCharacters) != nil
                    ? "ax:\(role):\(path)" : detailed

                if elements[controlId] == nil {
                    controls.append(
                        CueControl(
                            id: controlId,
                            label: label,
                            role: role,
                            enabled: enabled,
                            visible: visible
                        )
                    )
                    elements[controlId] = element
                }
            }
        }

        var childrenValue: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenValue)
        guard err == .success, let children = childrenValue as? [AXUIElement] else {
            return
        }

        for (index, child) in children.enumerated() {
            if visited >= Self.maxVisitedNodes || controls.count >= Self.maxCollectedControls {
                break
            }
            collectControls(
                element: child,
                path: "\(path).\(index)",
                depth: depth + 1,
                windowFrame: windowFrame,
                visited: &visited,
                controls: &controls,
                elements: &elements
            )
        }
    }

    private func supportsPressAction(_ element: AXUIElement) -> Bool {
        var names: CFArray?
        let err = AXUIElementCopyActionNames(element, &names)
        guard err == .success, let list = names as? [String] else {
            return false
        }
        return list.contains(kAXPressAction as String)
    }

    private func readSafePublicLabel(_ element: AXUIElement) -> String {
        // Strictly read public button title or accessibility description only.
        // Never reads kAXValueAttribute.
        if let title = readStringAttribute(element, kAXTitleAttribute), !title.isEmpty {
            return sanitizeLabel(title)
        }
        if let desc = readStringAttribute(element, kAXDescriptionAttribute), !desc.isEmpty {
            return sanitizeLabel(desc)
        }
        return ""
    }

    private func sanitizeLabel(_ raw: String) -> String {
        let collapsed = raw
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return String(collapsed.prefix(120))
    }

    private func readStringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard err == .success, let str = value as? String else { return nil }
        return str
    }

    private func readBoolAttribute(_ element: AXUIElement, _ attribute: String) -> Bool? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard err == .success else { return nil }
        if let b = value as? Bool { return b }
        if let num = value as? NSNumber { return num.boolValue }
        return nil
    }

    private func readFrame(_ element: AXUIElement) -> CGRect? {
        var posVal: CFTypeRef?
        var sizeVal: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posVal) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeVal) == .success,
              let posRef = posVal,
              let sizeRef = sizeVal,
              CFGetTypeID(posRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID()
        else {
            return nil
        }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posRef as! AXValue, .cgPoint, &point),
              AXValueGetValue(sizeRef as! AXValue, .cgSize, &size)
        else {
            return nil
        }
        return CGRect(origin: point, size: size)
    }

    private func isVisibleInWindow(element: AXUIElement, windowFrame: CGRect?) -> Bool {
        if readBoolAttribute(element, kAXHiddenAttribute) == true {
            return false
        }
        guard let frame = readFrame(element) else {
            return true
        }
        if frame.width < 2 || frame.height < 2 {
            return false
        }
        if let winFrame = windowFrame {
            return winFrame.intersects(frame)
        }
        return true
    }
}
