import Foundation

struct SyntheticDemoControlState: Sendable {
    var id: String
    var label: String
    var role: String
    var enabled: Bool
    var visible: Bool
    var pressCount: Int
}

final class SyntheticDemoTarget {
    static let windowId = "demo:studio-release-desk"
    static let windowTitle = "Studio Release Desk"
    static let appName = "CueWindow Demo"

    private(set) var controls: [SyntheticDemoControlState] = []
    private(set) var windowFocused: Bool = true
    private(set) var frontmostWindowId: String = SyntheticDemoTarget.windowId
    private(set) var lastActionNote: String = "Synthetic demo ready (zero permissions required)."

    init() {
        reset()
    }

    var selectableWindow: SelectableWindow {
        SelectableWindow(
            windowId: Self.windowId,
            cgWindowNumber: 0,
            windowTitle: Self.windowTitle,
            appName: Self.appName,
            appPid: 0,
            bounds: CGRect(x: 0, y: 0, width: 480, height: 220),
            isDemo: true
        )
    }

    func reset() {
        controls = [
            SyntheticDemoControlState(
                id: "demo-btn-export",
                label: "Export Mix",
                role: "AXButton",
                enabled: true,
                visible: true,
                pressCount: 0
            ),
            SyntheticDemoControlState(
                id: "demo-btn-mute",
                label: "Mute Bus",
                role: "AXButton",
                enabled: true,
                visible: true,
                pressCount: 0
            ),
            SyntheticDemoControlState(
                id: "demo-btn-save",
                label: "Save Draft",
                role: "AXButton",
                enabled: true,
                visible: true,
                pressCount: 0
            ),
            SyntheticDemoControlState(
                id: "demo-chk-grid",
                label: "Toggle Grid",
                role: "AXCheckBox",
                enabled: true,
                visible: true,
                pressCount: 0
            ),
            SyntheticDemoControlState(
                id: "demo-btn-deploy",
                label: "Deploy Staging",
                role: "AXButton",
                enabled: true,
                visible: true,
                pressCount: 0
            ),
        ]
        windowFocused = true
        frontmostWindowId = Self.windowId
        lastActionNote = "Demo reset to clean default controls."
    }

    func captureSnapshot(nowMs: UInt64) -> ControlSnapshotPayload {
        ControlSnapshotPayload(
            windowId: Self.windowId,
            windowTitle: Self.windowTitle,
            appName: Self.appName,
            appPid: 0,
            windowFocused: windowFocused,
            frontmostWindowId: frontmostWindowId,
            controls: controls.map {
                CueControl(
                    id: $0.id,
                    label: $0.label,
                    role: $0.role,
                    enabled: $0.enabled,
                    visible: $0.visible
                )
            },
            capturedAtMs: nowMs
        )
    }

    func performSyntheticPress(controlId: String, expectedLabel: String) -> Result<String, CueHostError> {
        guard let idx = controls.firstIndex(where: { $0.id == controlId }) else {
            return .failure(CueHostError("Synthetic control '\(controlId)' no longer exists."))
        }
        guard controls[idx].visible, controls[idx].enabled else {
            return .failure(CueHostError("Synthetic control '\(controls[idx].label)' is not pressable."))
        }
        guard controls[idx].label == expectedLabel else {
            return .failure(CueHostError("Synthetic control label changed before press."))
        }
        controls[idx].pressCount += 1
        let msg = "Pressed '\(controls[idx].label)' (count: \(controls[idx].pressCount))."
        lastActionNote = msg
        return .success(msg)
    }

    func pressCount(for controlId: String) -> Int {
        controls.first(where: { $0.id == controlId })?.pressCount ?? 0
    }

    // MARK: - Safety Perturbation Helpers (for interactive demo and --self-test)

    @discardableResult
    func renameControl(id: String, to newLabel: String) -> Bool {
        guard let idx = controls.firstIndex(where: { $0.id == id }) else { return false }
        let old = controls[idx].label
        controls[idx].label = newLabel
        lastActionNote = "Perturbed demo: renamed '\(old)' -> '\(newLabel)'."
        return true
    }

    @discardableResult
    func replaceControlIdentity(id: String, newId: String) -> Bool {
        guard let idx = controls.firstIndex(where: { $0.id == id }) else { return false }
        controls[idx].id = newId
        lastActionNote = "Perturbed demo: replaced element identity for '\(controls[idx].label)'."
        return true
    }

    @discardableResult
    func setEnabled(id: String, enabled: Bool) -> Bool {
        guard let idx = controls.firstIndex(where: { $0.id == id }) else { return false }
        controls[idx].enabled = enabled
        lastActionNote = "Perturbed demo: '\(controls[idx].label)' enabled=\(enabled)."
        return true
    }

    @discardableResult
    func removeControl(id: String) -> Bool {
        guard let idx = controls.firstIndex(where: { $0.id == id }) else { return false }
        let removed = controls.remove(at: idx)
        lastActionNote = "Perturbed demo: removed '\(removed.label)'."
        return true
    }

    @discardableResult
    func addDuplicateLabel(fromId: String, newId: String) -> Bool {
        guard let source = controls.first(where: { $0.id == fromId }) else { return false }
        controls.append(
            SyntheticDemoControlState(
                id: newId,
                label: source.label,
                role: source.role,
                enabled: true,
                visible: true,
                pressCount: 0
            )
        )
        lastActionNote = "Perturbed demo: injected duplicate '\(source.label)' control."
        return true
    }

    func setFocusState(focused: Bool, frontmostWindowId: String? = nil) {
        self.windowFocused = focused
        if let override = frontmostWindowId {
            self.frontmostWindowId = override
        } else {
            self.frontmostWindowId = focused ? Self.windowId : ""
        }
        lastActionNote = focused
            ? "Demo window regained focus."
            : (self.frontmostWindowId.isEmpty
                ? "Perturbed demo: window lost focus."
                : "Perturbed demo: switched frontmost window to '\(self.frontmostWindowId)'.")
    }
}
