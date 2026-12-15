import AppKit
import Foundation

/// Solid opaque root view that explicitly fills `NSColor.windowBackgroundColor`
/// in the active appearance so both live windows and offscreen `cacheDisplay`
/// captures render crisp surfaces and readable text in Light and Dark Mode.
final class SolidBackgroundView: NSView {
    override var isOpaque: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        dirtyRect.fill()
    }
}

final class CuePanel: NSPanel {
    var onEscapeCancel: (() -> Void)?

    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onEscapeCancel?()
    }
}

@MainActor
final class CueWindowController: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    static let defaultWindowSize = NSSize(width: 680, height: 760)
    static let minimumWindowSize = NSSize(width: 600, height: 680)

    let demoOnly: Bool

    private let bridge: RustBridge
    let demoTarget = SyntheticDemoTarget()
    private let axInspector = AXWindowInspector()
    private let voiceController = OnDeviceVoiceController()

    let panel: CuePanel
    private var selectableWindows: [SelectableWindow] = []
    private var selectedWindow: SelectableWindow
    private(set) var latestStatus: CueEngineStatus?
    private var lastLiveWindowElement: AXUIElement?
    private var lastLiveElements: [String: AXUIElement] = [:]

    private var refreshTimer: Timer?
    private var countdownTimer: Timer?

    // MARK: - Header UI
    private let statusPill = NSTextField(labelWithString: "STOPPED")
    let startStopButton = NSButton(title: "Start Observing", target: nil, action: nil)
    let voiceButton = NSButton(title: "Voice: Off", target: nil, action: nil)

    // MARK: - Target Picker UI
    let targetPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let refreshWindowsButton = NSButton(title: "Refresh", target: nil, action: nil)
    let axGrantButton = NSButton(title: "Accessibility…", target: nil, action: nil)
    private let targetMetaLabel = NSTextField(labelWithString: "")

    // MARK: - Command Bar UI
    let commandField = NSTextField()
    let runCommandButton = NSButton(title: "Run", target: nil, action: nil)
    let feedbackLabel = NSTextField(labelWithString: "Select a window and click Start Observing. Typed commands always work.")

    // MARK: - Pending Confirmation Card
    let pendingCard = NSBox()
    private let pendingHeadlineLabel = NSTextField(labelWithString: "")
    private let pendingDetailLabel = NSTextField(labelWithString: "")
    private let pendingCountdownLabel = NSTextField(labelWithString: "")
    let confirmPressButton = NSButton(title: "Confirm Single Press", target: nil, action: nil)
    let cancelPendingButton = NSButton(title: "Cancel (Esc)", target: nil, action: nil)

    // MARK: - Observed Controls List
    private let controlsHeaderLabel = NSTextField(labelWithString: "Observed Controls (0)")
    private let controlsTable = NSTableView()

    // MARK: - Synthetic Demo Surface
    let demoBox = NSBox()
    private let demoButtonsStack = NSStackView()
    private let demoStatusLabel = NSTextField(labelWithString: "")
    let demoRenameButton = NSButton(title: "Rename Target", target: nil, action: nil)
    let demoDisableButton = NSButton(title: "Disable Target", target: nil, action: nil)
    let demoLoseFocusButton = NSButton(title: "Lose Focus", target: nil, action: nil)
    let demoSwitchWindowButton = NSButton(title: "Switch Window", target: nil, action: nil)
    let demoDuplicateLabelButton = NSButton(title: "Duplicate Label", target: nil, action: nil)
    let demoResetButton = NSButton(title: "Reset Demo", target: nil, action: nil)

    // MARK: - Audit Log
    let logTextView = NSTextView(frame: NSRect(x: 0, y: 0, width: 560, height: 76))

    init(demoOnly: Bool = false) {
        self.demoOnly = demoOnly
        do {
            self.bridge = try RustBridge(confirmationTtlMs: 15_000)
        } catch {
            fatalError("Unable to initialize CueWindow Rust core: \(error)")
        }

        self.selectedWindow = demoTarget.selectableWindow
        self.panel = CuePanel(
            contentRect: NSRect(origin: .zero, size: Self.defaultWindowSize),
            styleMask: [.titled, .closable, .resizable, .nonactivatingPanel, .utilityWindow],
            backing: .buffered,
            defer: false
        )

        super.init()

        configurePanel()
        buildUI()
        wireVoiceCallbacks()
        reloadWindowList()
        renderCurrentState()
    }

    func show() {
        guard !demoOnly else { return }
        panel.center()
        panel.orderFrontRegardless()
    }

    func shutdownEverything() {
        stopTimers()
        if !demoOnly {
            voiceController.stop(statusNote: "Voice off")
        }
        axInspector.clearPins()
        lastLiveWindowElement = nil
        lastLiveElements = [:]
        _ = try? bridge.stopSession(nowMs: monotonicNowMs())
    }

    /// Returns all currently visible interactive controls for layout/QA verification.
    func visibleActionControls() -> [(name: String, view: NSView)] {
        var items: [(String, NSView)] = [
            ("startStopButton", startStopButton),
            ("voiceButton", voiceButton),
            ("targetPopup", targetPopup),
            ("refreshWindowsButton", refreshWindowsButton),
            ("commandField", commandField),
            ("runCommandButton", runCommandButton),
        ]
        if !axGrantButton.isHidden {
            items.append(("axGrantButton", axGrantButton))
        }
        if !pendingCard.isHidden {
            items.append(("confirmPressButton", confirmPressButton))
            items.append(("cancelPendingButton", cancelPendingButton))
        }
        if !demoBox.isHidden {
            items.append(("demoRenameButton", demoRenameButton))
            items.append(("demoDisableButton", demoDisableButton))
            items.append(("demoLoseFocusButton", demoLoseFocusButton))
            items.append(("demoSwitchWindowButton", demoSwitchWindowButton))
            items.append(("demoDuplicateLabelButton", demoDuplicateLabelButton))
            items.append(("demoResetButton", demoResetButton))
        }
        return items
    }

    // MARK: - Window Setup

    private func configurePanel() {
        panel.title = "CueWindow"
        panel.isOpaque = true
        panel.backgroundColor = .windowBackgroundColor
        if demoOnly {
            panel.appearance = NSAppearance(named: .darkAqua)
        }
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.becomesKeyOnlyIfNeeded = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentMinSize = Self.minimumWindowSize
        panel.delegate = self
        panel.onEscapeCancel = { [weak self] in
            self?.handleCancelAction(reason: "escape key")
        }

        let bg = SolidBackgroundView(frame: NSRect(origin: .zero, size: Self.defaultWindowSize))
        bg.autoresizingMask = [.width, .height]
        panel.contentView = bg
    }

    func windowWillClose(_ notification: Notification) {
        shutdownEverything()
    }

    // MARK: - UI Construction

    private func configureSingleLineTruncatingLabel(_ field: NSTextField) {
        field.maximumNumberOfLines = 1
        field.lineBreakMode = .byTruncatingTail
        field.cell?.truncatesLastVisibleLine = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    private func buildUI() {
        guard let contentView = panel.contentView else { return }

        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 8
        root.edgeInsets = NSEdgeInsets(top: 12, left: 16, bottom: 12, right: 16)
        root.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(root)

        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: contentView.topAnchor),
            root.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            root.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
        ])

        // 1. Header row
        let headerRow = NSStackView()
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 14

        let titleLabel = NSTextField(labelWithString: "CueWindow")
        titleLabel.font = NSFont.systemFont(ofSize: 16, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)

        statusPill.font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .bold)
        statusPill.alignment = .center
        statusPill.wantsLayer = true
        statusPill.layer?.cornerRadius = 5
        statusPill.layer?.masksToBounds = true
        statusPill.setContentHuggingPriority(.required, for: .horizontal)
        statusPill.widthAnchor.constraint(greaterThanOrEqualToConstant: 126).isActive = true

        let headerSpacer = NSView()
        headerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        startStopButton.bezelStyle = .rounded
        startStopButton.refusesFirstResponder = true
        startStopButton.setContentHuggingPriority(.required, for: .horizontal)
        startStopButton.target = self
        startStopButton.action = #selector(toggleSessionClicked)

        voiceButton.bezelStyle = .rounded
        voiceButton.refusesFirstResponder = true
        voiceButton.setContentHuggingPriority(.required, for: .horizontal)
        voiceButton.target = self
        voiceButton.action = #selector(toggleVoiceClicked)

        headerRow.addArrangedSubview(titleLabel)
        headerRow.addArrangedSubview(statusPill)
        headerRow.addArrangedSubview(headerSpacer)
        headerRow.addArrangedSubview(voiceButton)
        headerRow.addArrangedSubview(startStopButton)
        root.addArrangedSubview(headerRow)
        headerRow.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -32).isActive = true

        // 2. Target selection row
        let targetRow = NSStackView()
        targetRow.orientation = .horizontal
        targetRow.alignment = .centerY
        targetRow.spacing = 14
        targetRow.detachesHiddenViews = true

        let targetCaption = NSTextField(labelWithString: "Target:")
        targetCaption.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        targetCaption.textColor = .secondaryLabelColor
        targetCaption.setContentHuggingPriority(.required, for: .horizontal)

        targetPopup.refusesFirstResponder = true
        targetPopup.target = self
        targetPopup.action = #selector(targetSelectionChanged)
        targetPopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        targetPopup.setContentHuggingPriority(.fittingSizeCompression, for: .horizontal)

        refreshWindowsButton.bezelStyle = .rounded
        refreshWindowsButton.refusesFirstResponder = true
        refreshWindowsButton.setContentHuggingPriority(.required, for: .horizontal)
        refreshWindowsButton.target = self
        refreshWindowsButton.action = #selector(refreshWindowsClicked)

        axGrantButton.bezelStyle = .rounded
        axGrantButton.refusesFirstResponder = true
        axGrantButton.setContentHuggingPriority(.required, for: .horizontal)
        axGrantButton.target = self
        axGrantButton.action = #selector(requestAccessibilityClicked)
        axGrantButton.isHidden = true

        targetRow.addArrangedSubview(targetCaption)
        targetRow.addArrangedSubview(targetPopup)
        targetRow.addArrangedSubview(refreshWindowsButton)
        targetRow.addArrangedSubview(axGrantButton)
        root.addArrangedSubview(targetRow)
        targetRow.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -32).isActive = true

        targetMetaLabel.font = NSFont.systemFont(ofSize: 11)
        targetMetaLabel.textColor = .secondaryLabelColor
        configureSingleLineTruncatingLabel(targetMetaLabel)
        root.addArrangedSubview(targetMetaLabel)
        targetMetaLabel.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -32).isActive = true

        // 3. Command input row
        let cmdRow = NSStackView()
        cmdRow.orientation = .horizontal
        cmdRow.alignment = .centerY
        cmdRow.spacing = 14

        commandField.placeholderString = "show <label> · press <label> · instead <label> · list · stop"
        commandField.font = NSFont.systemFont(ofSize: 13)
        commandField.delegate = self
        commandField.target = self
        commandField.action = #selector(runTypedCommandClicked)
        commandField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        commandField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        runCommandButton.bezelStyle = .rounded
        runCommandButton.refusesFirstResponder = true
        runCommandButton.setContentHuggingPriority(.required, for: .horizontal)
        runCommandButton.target = self
        runCommandButton.action = #selector(runTypedCommandClicked)

        cmdRow.addArrangedSubview(commandField)
        cmdRow.addArrangedSubview(runCommandButton)
        root.addArrangedSubview(cmdRow)
        cmdRow.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -32).isActive = true

        feedbackLabel.font = NSFont.systemFont(ofSize: 11.5)
        feedbackLabel.textColor = .secondaryLabelColor
        configureSingleLineTruncatingLabel(feedbackLabel)
        root.addArrangedSubview(feedbackLabel)
        feedbackLabel.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -32).isActive = true

        // 4. Pending confirmation card (physical confirmation ONLY; refusesFirstResponder keeps target focus)
        pendingCard.boxType = .custom
        pendingCard.titlePosition = .noTitle
        pendingCard.cornerRadius = 8
        pendingCard.borderWidth = 1.5
        pendingCard.borderColor = NSColor.systemOrange
        pendingCard.fillColor = NSColor.systemOrange.withAlphaComponent(0.15)
        pendingCard.contentViewMargins = NSSize(width: 10, height: 8)
        pendingCard.isHidden = true

        let pendingStack = NSStackView()
        pendingStack.orientation = .vertical
        pendingStack.alignment = .leading
        pendingStack.spacing = 5
        pendingStack.translatesAutoresizingMaskIntoConstraints = false

        let pendingTop = NSStackView()
        pendingTop.orientation = .horizontal
        pendingTop.alignment = .centerY
        pendingTop.spacing = 8

        pendingHeadlineLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        pendingHeadlineLabel.textColor = .labelColor
        configureSingleLineTruncatingLabel(pendingHeadlineLabel)

        pendingCountdownLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        pendingCountdownLabel.textColor = .systemOrange
        pendingCountdownLabel.setContentHuggingPriority(.required, for: .horizontal)

        let pendingSpacer = NSView()
        pendingSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        pendingTop.addArrangedSubview(pendingHeadlineLabel)
        pendingTop.addArrangedSubview(pendingSpacer)
        pendingTop.addArrangedSubview(pendingCountdownLabel)

        pendingDetailLabel.font = NSFont.systemFont(ofSize: 11)
        pendingDetailLabel.textColor = .secondaryLabelColor
        configureSingleLineTruncatingLabel(pendingDetailLabel)

        let pendingActions = NSStackView()
        pendingActions.orientation = .horizontal
        pendingActions.spacing = 14

        confirmPressButton.bezelStyle = .rounded
        confirmPressButton.contentTintColor = .systemOrange
        confirmPressButton.refusesFirstResponder = true
        confirmPressButton.target = self
        confirmPressButton.action = #selector(confirmPressClicked)

        cancelPendingButton.bezelStyle = .rounded
        cancelPendingButton.refusesFirstResponder = true
        cancelPendingButton.target = self
        cancelPendingButton.action = #selector(cancelPendingClicked)

        pendingActions.addArrangedSubview(confirmPressButton)
        pendingActions.addArrangedSubview(cancelPendingButton)

        pendingStack.addArrangedSubview(pendingTop)
        pendingStack.addArrangedSubview(pendingDetailLabel)
        pendingStack.addArrangedSubview(pendingActions)

        if let cardContent = pendingCard.contentView {
            cardContent.addSubview(pendingStack)
            NSLayoutConstraint.activate([
                pendingStack.topAnchor.constraint(equalTo: cardContent.topAnchor),
                pendingStack.leadingAnchor.constraint(equalTo: cardContent.leadingAnchor),
                pendingStack.trailingAnchor.constraint(equalTo: cardContent.trailingAnchor),
                pendingStack.bottomAnchor.constraint(equalTo: cardContent.bottomAnchor),
                pendingTop.widthAnchor.constraint(equalTo: pendingStack.widthAnchor),
                pendingDetailLabel.widthAnchor.constraint(equalTo: pendingStack.widthAnchor),
            ])
        }
        root.addArrangedSubview(pendingCard)
        pendingCard.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -32).isActive = true

        // 5. Observed controls table
        controlsHeaderLabel.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        controlsHeaderLabel.textColor = .labelColor
        configureSingleLineTruncatingLabel(controlsHeaderLabel)
        root.addArrangedSubview(controlsHeaderLabel)

        let labelCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("label"))
        labelCol.title = "Visible Control"
        labelCol.width = 270
        controlsTable.addTableColumn(labelCol)

        let roleCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("role"))
        roleCol.title = "Role"
        roleCol.width = 110
        controlsTable.addTableColumn(roleCol)

        let stateCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("state"))
        stateCol.title = "State"
        stateCol.width = 140
        controlsTable.addTableColumn(stateCol)

        controlsTable.dataSource = self
        controlsTable.delegate = self
        controlsTable.usesAlternatingRowBackgroundColors = true
        controlsTable.rowHeight = 22
        controlsTable.allowsMultipleSelection = false
        controlsTable.refusesFirstResponder = true

        let tableScroll = NSScrollView()
        tableScroll.documentView = controlsTable
        tableScroll.hasVerticalScroller = true
        tableScroll.borderType = .bezelBorder
        tableScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 136).isActive = true
        tableScroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        root.addArrangedSubview(tableScroll)
        tableScroll.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -32).isActive = true

        // 6. Built-in Synthetic Demo Surface (zero permissions)
        buildDemoSurface()
        root.addArrangedSubview(demoBox)
        demoBox.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -32).isActive = true

        // 7. Compact audit log
        let logHeader = NSTextField(labelWithString: "Decision & Safety Log")
        logHeader.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        logHeader.textColor = .secondaryLabelColor
        root.addArrangedSubview(logHeader)

        logTextView.isEditable = false
        logTextView.isSelectable = true
        logTextView.isRichText = false
        logTextView.drawsBackground = true
        logTextView.backgroundColor = NSColor.textBackgroundColor
        logTextView.font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
        logTextView.textColor = NSColor.labelColor
        logTextView.textContainerInset = NSSize(width: 6, height: 6)
        logTextView.minSize = NSSize(width: 0, height: 74)
        logTextView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        logTextView.isVerticallyResizable = true
        logTextView.isHorizontallyResizable = false
        logTextView.autoresizingMask = [.width]
        logTextView.textContainer?.widthTracksTextView = true
        logTextView.textContainer?.containerSize = NSSize(width: 560, height: CGFloat.greatestFiniteMagnitude)

        let logScroll = NSScrollView()
        logScroll.documentView = logTextView
        logScroll.hasVerticalScroller = true
        logScroll.borderType = .bezelBorder
        logScroll.heightAnchor.constraint(equalToConstant: 76).isActive = true
        root.addArrangedSubview(logScroll)
        logScroll.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -32).isActive = true
    }

    private func buildDemoSurface() {
        demoBox.boxType = .custom
        demoBox.titlePosition = .noTitle
        demoBox.cornerRadius = 8
        demoBox.borderWidth = 1
        demoBox.borderColor = NSColor.separatorColor
        demoBox.fillColor = NSColor.controlBackgroundColor
        demoBox.contentViewMargins = NSSize(width: 10, height: 8)

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false

        let header = NSTextField(labelWithString: "In-App Synthetic Demo — Studio Release Desk (Zero Permissions)")
        header.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        header.textColor = .labelColor
        configureSingleLineTruncatingLabel(header)

        demoButtonsStack.orientation = .horizontal
        demoButtonsStack.alignment = .centerY
        demoButtonsStack.spacing = 6
        demoButtonsStack.distribution = .fillEqually

        let perturbRow1 = NSStackView()
        perturbRow1.orientation = .horizontal
        perturbRow1.spacing = 10
        perturbRow1.distribution = .fillEqually

        let perturbRow2 = NSStackView()
        perturbRow2.orientation = .horizontal
        perturbRow2.spacing = 10
        perturbRow2.distribution = .fillEqually

        let row1Buttons: [(NSButton, Selector)] = [
            (demoRenameButton, #selector(demoRenameTargetClicked)),
            (demoDisableButton, #selector(demoDisableTargetClicked)),
            (demoLoseFocusButton, #selector(demoLoseFocusClicked)),
        ]
        let row2Buttons: [(NSButton, Selector)] = [
            (demoSwitchWindowButton, #selector(demoSwitchWindowClicked)),
            (demoDuplicateLabelButton, #selector(demoDuplicateLabelClicked)),
            (demoResetButton, #selector(demoResetClicked)),
        ]

        for (btn, sel) in row1Buttons {
            configureSmallDemoButton(btn, action: sel)
            perturbRow1.addArrangedSubview(btn)
        }
        for (btn, sel) in row2Buttons {
            configureSmallDemoButton(btn, action: sel)
            perturbRow2.addArrangedSubview(btn)
        }

        demoStatusLabel.font = NSFont.systemFont(ofSize: 11)
        demoStatusLabel.textColor = .secondaryLabelColor
        configureSingleLineTruncatingLabel(demoStatusLabel)

        stack.addArrangedSubview(header)
        stack.addArrangedSubview(demoButtonsStack)
        stack.addArrangedSubview(perturbRow1)
        stack.addArrangedSubview(perturbRow2)
        stack.addArrangedSubview(demoStatusLabel)

        if let boxContent = demoBox.contentView {
            boxContent.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.topAnchor.constraint(equalTo: boxContent.topAnchor),
                stack.leadingAnchor.constraint(equalTo: boxContent.leadingAnchor),
                stack.trailingAnchor.constraint(equalTo: boxContent.trailingAnchor),
                stack.bottomAnchor.constraint(equalTo: boxContent.bottomAnchor),
                header.widthAnchor.constraint(equalTo: stack.widthAnchor),
                demoButtonsStack.widthAnchor.constraint(equalTo: stack.widthAnchor),
                demoButtonsStack.heightAnchor.constraint(equalToConstant: 44),
                perturbRow1.widthAnchor.constraint(equalTo: stack.widthAnchor),
                perturbRow2.widthAnchor.constraint(equalTo: stack.widthAnchor),
                demoStatusLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            ])
        }
    }

    private func configureSmallDemoButton(_ btn: NSButton, action: Selector) {
        btn.bezelStyle = .rounded
        btn.controlSize = .small
        btn.refusesFirstResponder = true
        btn.font = NSFont.systemFont(ofSize: 11)
        btn.target = self
        btn.action = action
    }

    // MARK: - Voice Callbacks

    private func wireVoiceCallbacks() {
        voiceController.onPartialTranscript = { [weak self] partial in
            guard let self else { return }
            self.feedbackLabel.stringValue = "Voice (partial): \(partial)"
            let now = monotonicNowMs()
            if let decision = try? self.bridge.ingestPartialTranscript(partial, nowMs: now),
               decision.kind == "cancelled"
            {
                self.axInspector.clearStagedControlPin()
                self.feedbackLabel.stringValue = "Interrupted by voice: \(decision.reason ?? "cancelled")"
                self.renderCurrentState()
            }
        }

        voiceController.onFinalTranscript = { [weak self] finalText in
            guard let self else { return }
            self.processCommand(finalText, source: .voiceFinal)
        }

        voiceController.onStateChanged = { [weak self] listening, note in
            guard let self else { return }
            self.voiceButton.title = listening ? "Voice: On" : (self.voiceController.isActive ? "Cancel Voice" : "Voice: Off")
            self.feedbackLabel.stringValue = note
            self.renderCurrentState()
        }
    }

    // MARK: - Actions

    @objc private func toggleSessionClicked() {
        let now = monotonicNowMs()
        if latestStatus?.running == true {
            stopTimers()
            if !demoOnly {
                voiceController.stop(statusNote: "Session stopped — microphone off.")
            }
            axInspector.clearPins()
            lastLiveWindowElement = nil
            lastLiveElements = [:]
            latestStatus = try? bridge.stopSession(nowMs: now)
            feedbackLabel.stringValue = "Observation stopped. No active target."
            renderCurrentState()
            return
        }

        if !selectedWindow.isDemo {
            guard !demoOnly else {
                feedbackLabel.stringValue = "Demo-only mode cannot observe live windows."
                return
            }
            guard axInspector.isAccessibilityTrusted(prompt: false) else {
                feedbackLabel.stringValue = "Accessibility permission is needed for live macOS windows. Click Accessibility… or use Synthetic Demo."
                axGrantButton.isHidden = false
                return
            }

            switch axInspector.pinTargetWindow(for: selectedWindow) {
            case .success(let pinnedWindow):
                lastLiveWindowElement = pinnedWindow
            case .failure(let err):
                feedbackLabel.stringValue = "Cannot pin selected window (\(err)). Refresh window list and try again."
                return
            }
        } else {
            axInspector.clearPins()
        }

        latestStatus = try? bridge.startSession(target: selectedWindow, nowMs: now)
        performRefreshTick(forceRender: true)
        guard latestStatus?.running == true else { return }
        if !demoOnly {
            startTimers()
        }
        feedbackLabel.stringValue = "Observing \(selectedWindow.displayName)."
        renderCurrentState()
    }

    @objc private func toggleVoiceClicked() {
        guard !demoOnly else {
            feedbackLabel.stringValue = "Voice capture is disabled in demo-only walkthrough mode."
            return
        }
        if voiceController.isActive {
            voiceController.stop(statusNote: "Voice turned off.")
        } else if latestStatus?.running != true {
            feedbackLabel.stringValue = "Start observing a window before turning on voice."
        } else {
            voiceController.startOptIn()
        }
    }

    @objc private func refreshWindowsClicked() {
        reloadWindowList()
    }

    @objc private func requestAccessibilityClicked() {
        guard !demoOnly else { return }
        let trusted = axInspector.isAccessibilityTrusted(prompt: true)
        feedbackLabel.stringValue = trusted
            ? "Accessibility permission is granted."
            : "Enable CueWindow in System Settings > Privacy & Security > Accessibility."
        renderCurrentState()
    }

    @objc private func targetSelectionChanged() {
        let idx = targetPopup.indexOfSelectedItem
        guard idx >= 0 && idx < selectableWindows.count else { return }
        let chosen = selectableWindows[idx]
        guard chosen != selectedWindow else { return }

        let wasRunning = (latestStatus?.running == true)
        selectedWindow = chosen
        if wasRunning {
            stopTimers()
            if !demoOnly {
                voiceController.stop(statusNote: "Target changed — session stopped.")
            }
            axInspector.clearPins()
            lastLiveWindowElement = nil
            lastLiveElements = [:]
            latestStatus = try? bridge.stopSession(nowMs: monotonicNowMs())
            feedbackLabel.stringValue = "Selected \(chosen.displayName). Click Start Observing to begin."
        }
        renderCurrentState()
    }

    @objc private func runTypedCommandClicked() {
        let raw = commandField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        commandField.stringValue = ""
        panel.makeFirstResponder(nil)
        processCommand(raw, source: .typed)
    }

    @objc private func confirmPressClicked() {
        guard let pending = latestStatus?.pending else {
            feedbackLabel.stringValue = "No pending action to confirm."
            return
        }

        let now = monotonicNowMs()
        let snapshotForRust: ControlSnapshotPayload
        var verifiedLiveWindow: AXUIElement?
        var verifiedLiveElement: AXUIElement?

        if selectedWindow.isDemo || demoOnly {
            snapshotForRust = demoTarget.captureSnapshot(nowMs: now)
        } else {
            let freshLive = axInspector.captureSnapshot(for: selectedWindow, nowMs: now)
            let pinCheck = axInspector.verifyStagedPinForConfirmation(
                requestId: pending.requestId,
                expectedControlId: pending.controlId,
                freshResult: freshLive
            )
            snapshotForRust = pinCheck.snapshotForRust
            verifiedLiveWindow = freshLive.windowElement
            verifiedLiveElement = pinCheck.verifiedElement
        }

        axInspector.clearStagedControlPin()

        guard let decision = try? bridge.confirmPress(
            requestId: pending.requestId,
            freshSnapshot: snapshotForRust,
            nowMs: now
        ) else {
            feedbackLabel.stringValue = "Rust core failed to evaluate confirmation."
            return
        }

        switch decision.kind {
        case "execute_press":
            guard let controlId = decision.controlId,
                  let controlLabel = decision.controlLabel
            else {
                feedbackLabel.stringValue = "Malformed execute_press decision."
                renderCurrentState()
                return
            }

            if selectedWindow.isDemo || demoOnly {
                switch demoTarget.performSyntheticPress(controlId: controlId, expectedLabel: controlLabel) {
                case .success(let msg):
                    feedbackLabel.stringValue = "Confirmed & executed (Demo): \(msg)"
                case .failure(let err):
                    feedbackLabel.stringValue = "Demo execution aborted: \(err)"
                }
            } else {
                guard let winEl = verifiedLiveWindow, let el = verifiedLiveElement else {
                    feedbackLabel.stringValue = "Pinned AX element unavailable at press time; aborted."
                    renderCurrentState()
                    return
                }
                switch axInspector.performSinglePress(
                    for: selectedWindow,
                    windowElement: winEl,
                    element: el,
                    expectedLabel: controlLabel
                ) {
                case .success(let msg):
                    feedbackLabel.stringValue = "Confirmed & executed: \(msg)"
                case .failure(let err):
                    feedbackLabel.stringValue = "Live AXPress aborted: \(err)"
                }
            }

        case "rejected":
            if decision.reason == "control_label_changed" {
                feedbackLabel.stringValue = "Button renamed. No press sent. (control_label_changed)"
            } else {
                feedbackLabel.stringValue = "Rejected (\(decision.reason ?? "invalid")): \(decision.message ?? "Stale target.")"
            }

        default:
            feedbackLabel.stringValue = decision.message ?? "Confirmation did not execute."
        }

        renderCurrentState()
    }

    @objc private func cancelPendingClicked() {
        handleCancelAction(reason: "cancel button")
    }

    // MARK: - Synthetic Demo Perturbation Buttons

    @objc private func demoRenameTargetClicked() {
        let targetId = latestStatus?.pending?.controlId ?? "demo-btn-export"
        demoTarget.renameControl(id: targetId, to: "Archive Permanently")
        feedbackLabel.stringValue = demoTarget.lastActionNote + " Click Confirm Press to verify rejection."
        renderDemoSurface()
    }

    @objc private func demoDisableTargetClicked() {
        let targetId = latestStatus?.pending?.controlId ?? "demo-btn-mute"
        demoTarget.setEnabled(id: targetId, enabled: false)
        feedbackLabel.stringValue = demoTarget.lastActionNote + " Click Confirm Press to verify rejection."
        renderDemoSurface()
    }

    @objc private func demoLoseFocusClicked() {
        demoTarget.setFocusState(focused: false, frontmostWindowId: "")
        feedbackLabel.stringValue = demoTarget.lastActionNote + " Click Confirm Press to verify rejection."
        renderDemoSurface()
    }

    @objc private func demoSwitchWindowClicked() {
        demoTarget.setFocusState(focused: false, frontmostWindowId: "other:notes-window")
        feedbackLabel.stringValue = demoTarget.lastActionNote + " Click Confirm Press to verify rejection."
        renderDemoSurface()
    }

    @objc private func demoDuplicateLabelClicked() {
        let targetId = latestStatus?.pending?.controlId ?? "demo-btn-save"
        demoTarget.addDuplicateLabel(fromId: targetId, newId: "demo-dup-\(monotonicNowMs())")
        feedbackLabel.stringValue = demoTarget.lastActionNote + " Click Confirm Press to verify ambiguity rejection."
        renderDemoSurface()
    }

    @objc private func demoResetClicked() {
        demoTarget.reset()
        if latestStatus?.running == true && selectedWindow.isDemo {
            performRefreshTick(forceRender: true)
        }
        feedbackLabel.stringValue = demoTarget.lastActionNote
        renderCurrentState()
    }

    // MARK: - Command Handling & Polling

    private func processCommand(_ text: String, source: CueCommandSource) {
        let now = monotonicNowMs()
        if latestStatus?.running == true {
            performRefreshTick(forceRender: false)
        }
        guard let decision = try? bridge.submitCommand(text, source: source, nowMs: now) else {
            feedbackLabel.stringValue = "Failed to evaluate command in Rust core."
            return
        }

        switch decision.kind {
        case "highlighted":
            let count = decision.matches?.count ?? 0
            feedbackLabel.stringValue = "Highlighted \(count) control(s) matching '\(decision.query ?? "")'."
        case "listed":
            let count = decision.controls?.count ?? 0
            feedbackLabel.stringValue = "Listed \(count) visible control(s)."
        case "pending_created":
            axInspector.clearStagedControlPin()
            if let pending = decision.pending {
                if !selectedWindow.isDemo && !demoOnly {
                    if let winEl = lastLiveWindowElement,
                       let ctrlEl = lastLiveElements[pending.controlId]
                    {
                        axInspector.pinStagedControl(
                            requestId: pending.requestId,
                            controlId: pending.controlId,
                            windowElement: winEl,
                            controlElement: ctrlEl
                        )
                    } else {
                        _ = try? bridge.cancel(reason: "missing live AX handle", nowMs: monotonicNowMs())
                        feedbackLabel.stringValue = "Unable to pin live AX handle for '\(pending.controlLabel)'; cancelled."
                        renderCurrentState()
                        return
                    }
                }
                let prefix = decision.replacedRequestId != nil ? "Redirected" : "Staged"
                feedbackLabel.stringValue = "\(prefix): press '\(pending.controlLabel)' — click Confirm Single Press to execute."
            }
        case "cancelled":
            axInspector.clearStagedControlPin()
            feedbackLabel.stringValue = "Cancelled (\(decision.reason ?? "user request"))."
        case "rejected":
            feedbackLabel.stringValue = "Rejected (\(decision.reason ?? "error")): \(decision.message ?? "")"
        default:
            feedbackLabel.stringValue = decision.message ?? ""
        }

        renderCurrentState()
    }

    private func handleCancelAction(reason: String) {
        axInspector.clearStagedControlPin()
        _ = try? bridge.cancel(reason: reason, nowMs: monotonicNowMs())
        feedbackLabel.stringValue = "Cancelled (\(reason))."
        renderCurrentState()
    }

    private func startTimers() {
        stopTimers()
        let interval: TimeInterval = selectedWindow.isDemo ? 1.5 : 0.65
        refreshTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.performRefreshTick(forceRender: false)
            }
        }
        countdownTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updatePendingCountdownOnly()
            }
        }
    }

    private func stopTimers() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        countdownTimer?.invalidate()
        countdownTimer = nil
    }

    private func performRefreshTick(forceRender: Bool) {
        guard latestStatus?.running == true else { return }
        let now = monotonicNowMs()
        let payload: ControlSnapshotPayload

        if selectedWindow.isDemo || demoOnly {
            payload = demoTarget.captureSnapshot(nowMs: now)
        } else {
            let live = axInspector.captureSnapshot(for: selectedWindow, nowMs: now)
            guard live.bindingError == nil else {
                shutdownEverything()
                feedbackLabel.stringValue = "Window unavailable. Observation stopped. Refresh and select the window again."
                renderCurrentState()
                return
            }
            payload = live.payload
            lastLiveWindowElement = live.windowElement
            lastLiveElements = live.elementsByControlId
        }

        if let diff = try? bridge.ingestSnapshot(payload) {
            if diff.pendingInvalidated {
                axInspector.clearStagedControlPin()
                feedbackLabel.stringValue = "Pending press auto-cancelled: \(diff.invalidationReason ?? "target changed")."
                renderCurrentState()
            } else if diff.changed || forceRender {
                renderCurrentState()
            }
        }
    }

    private func reloadWindowList() {
        var windows = [demoTarget.selectableWindow]
        if !demoOnly {
            windows.append(contentsOf: axInspector.listSelectableWindows())
        }
        updateWindowList(windows)
    }

    /// A missing target ends its session. Never transfer observation to the fallback entry.
    func updateWindowList(_ windows: [SelectableWindow]) {
        guard let fallback = windows.first, fallback.isDemo else { return }
        selectableWindows = windows

        targetPopup.removeAllItems()
        for win in windows {
            // NSPopUpButton coalesces equal titles. Two untitled windows from one app
            // must keep distinct menu positions, including when titles are unavailable.
            let label = win.isDemo ? win.displayName : "#\(win.cgWindowNumber) · \(win.displayName)"
            targetPopup.addItem(withTitle: label)
        }

        if let idx = windows.firstIndex(where: { $0.windowId == selectedWindow.windowId }) {
            targetPopup.selectItem(at: idx)
            selectedWindow = windows[idx]
        } else {
            shutdownEverything()
            targetPopup.selectItem(at: 0)
            selectedWindow = fallback
            feedbackLabel.stringValue = "The selected window disappeared. Observation stopped."
        }

        renderCurrentState()
    }

    // MARK: - Rendering

    private func renderCurrentState() {
        let now = monotonicNowMs()
        latestStatus = try? bridge.status(nowMs: now)

        let running = latestStatus?.running ?? false
        let pending = latestStatus?.pending
        if pending == nil { axInspector.clearStagedControlPin() }

        startStopButton.title = running ? "Stop Observing" : "Start Observing"

        if pending != nil {
            statusPill.stringValue = "AWAITING CONFIRM"
            statusPill.textColor = .white
            statusPill.layer?.backgroundColor = NSColor.systemOrange.cgColor
        } else if running && voiceController.isListening {
            statusPill.stringValue = "OBSERVING · VOICE"
            statusPill.textColor = .white
            statusPill.layer?.backgroundColor = NSColor.systemBlue.cgColor
        } else if running {
            statusPill.stringValue = "OBSERVING"
            statusPill.textColor = .white
            statusPill.layer?.backgroundColor = NSColor.systemGreen.cgColor
        } else {
            statusPill.stringValue = "STOPPED"
            statusPill.textColor = .secondaryLabelColor
            statusPill.layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
        }

        let axTrusted = demoOnly ? false : axInspector.isAccessibilityTrusted(prompt: false)
        axGrantButton.isHidden = demoOnly || selectedWindow.isDemo || axTrusted

        if selectedWindow.isDemo {
            targetMetaLabel.stringValue = "Zero-permission synthetic window · rev \(latestStatus?.snapshotRevision ?? 0) · focus: \(demoTarget.windowFocused ? "active" : "lost")"
        } else {
            let focusStr = (latestStatus?.windowFocused == true) ? "focused" : "unfocused"
            let axStr = axTrusted ? "AX pinned" : "AX permission needed"
            targetMetaLabel.stringValue = "Live window PID \(selectedWindow.appPid) #\(selectedWindow.cgWindowNumber) · \(axStr) · rev \(latestStatus?.snapshotRevision ?? 0) · \(focusStr)"
        }

        if let pending = pending {
            pendingCard.isHidden = false
            pendingHeadlineLabel.stringValue = "Press \"\(pending.controlLabel)\" (\(pending.controlRole))?"
            pendingDetailLabel.stringValue = "Window: \(pending.windowTitle) · Req #\(pending.requestId) · Rechecked live before single AXPress"
            let secs = Double(latestStatus?.pendingRemainingMs ?? 0) / 1000.0
            pendingCountdownLabel.stringValue = String(format: "%.1fs left", secs)
        } else {
            pendingCard.isHidden = true
        }

        let visibleCount = latestStatus?.visibleControlCount ?? 0
        controlsHeaderLabel.stringValue = "Observed Visible Controls (\(visibleCount))"
        controlsTable.reloadData()

        demoBox.isHidden = !selectedWindow.isDemo
        if selectedWindow.isDemo {
            renderDemoSurface()
        }

        let events = latestStatus?.recentEvents ?? []
        let lines = events.suffix(20).reversed().map { event in
            "[\(event.kind)] \(event.summary)"
        }
        let logContent = lines.isEmpty
            ? "[ready] Waiting for Start Observing."
            : lines.joined(separator: "\n")
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular),
            .foregroundColor: NSColor.labelColor,
        ]
        logTextView.textStorage?.setAttributedString(NSAttributedString(string: logContent, attributes: attrs))
    }

    private func updatePendingCountdownOnly() {
        guard latestStatus?.pending != nil else { return }
        let now = monotonicNowMs()
        latestStatus = try? bridge.status(nowMs: now)
        if let status = latestStatus, status.pending != nil {
            let secs = Double(status.pendingRemainingMs) / 1000.0
            pendingCountdownLabel.stringValue = String(format: "%.1fs left", secs)
        } else {
            axInspector.clearStagedControlPin()
            renderCurrentState()
        }
    }

    private func renderDemoSurface() {
        for view in demoButtonsStack.arrangedSubviews {
            demoButtonsStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        let highlighted = Set(latestStatus?.highlightedControlIds ?? [])
        let pendingId = latestStatus?.pending?.controlId

        for ctrl in demoTarget.controls {
            let card = NSBox()
            card.boxType = .custom
            card.titlePosition = .noTitle
            card.cornerRadius = 6
            card.borderWidth = (ctrl.id == pendingId || highlighted.contains(ctrl.id)) ? 2.0 : 1.0
            if ctrl.id == pendingId {
                card.borderColor = .systemOrange
                card.fillColor = NSColor.systemOrange.withAlphaComponent(0.18)
            } else if highlighted.contains(ctrl.id) {
                card.borderColor = .systemBlue
                card.fillColor = NSColor.systemBlue.withAlphaComponent(0.18)
            } else {
                card.borderColor = .separatorColor
                card.fillColor = NSColor.windowBackgroundColor
            }
            card.contentViewMargins = NSSize(width: 6, height: 5)
            card.heightAnchor.constraint(equalToConstant: 44).isActive = true

            let inner = NSStackView()
            inner.orientation = .vertical
            inner.alignment = .centerX
            inner.spacing = 2
            inner.translatesAutoresizingMaskIntoConstraints = false

            let name = NSTextField(labelWithString: ctrl.label)
            name.font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
            name.textColor = ctrl.enabled ? .labelColor : .tertiaryLabelColor
            name.alignment = .center
            name.maximumNumberOfLines = 2
            name.lineBreakMode = .byWordWrapping
            name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            name.toolTip = ctrl.label

            let meta = NSTextField(
                labelWithString: ctrl.enabled ? "Presses: \(ctrl.pressCount)" : "Disabled"
            )
            meta.font = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .regular)
            meta.textColor = ctrl.enabled ? .secondaryLabelColor : .systemRed
            meta.alignment = .center
            configureSingleLineTruncatingLabel(meta)

            inner.addArrangedSubview(name)
            inner.addArrangedSubview(meta)

            if let cardView = card.contentView {
                cardView.addSubview(inner)
                NSLayoutConstraint.activate([
                    inner.centerYAnchor.constraint(equalTo: cardView.centerYAnchor),
                    inner.leadingAnchor.constraint(equalTo: cardView.leadingAnchor),
                    inner.trailingAnchor.constraint(equalTo: cardView.trailingAnchor),
                    name.widthAnchor.constraint(equalTo: inner.widthAnchor),
                    meta.widthAnchor.constraint(equalTo: inner.widthAnchor),
                ])
            }
            demoButtonsStack.addArrangedSubview(card)
        }

        demoStatusLabel.stringValue = demoTarget.lastActionNote
    }

    // MARK: - NSTableViewDataSource / Delegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        latestStatus?.controls.count ?? 0
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let controls = latestStatus?.controls, row < controls.count else { return nil }
        let ctrl = controls[row]
        let highlighted = latestStatus?.highlightedControlIds.contains(ctrl.id) ?? false
        let isPending = (latestStatus?.pending?.controlId == ctrl.id)

        let id = tableColumn?.identifier ?? NSUserInterfaceItemIdentifier("cell")
        let cell = (tableView.makeView(withIdentifier: id, owner: self) as? NSTextField)
            ?? NSTextField(labelWithString: "")
        cell.identifier = id
        cell.lineBreakMode = .byTruncatingTail

        switch id.rawValue {
        case "label":
            let marker = isPending ? "● " : (highlighted ? "▸ " : "")
            cell.stringValue = "\(marker)\(ctrl.label)"
            cell.font = NSFont.systemFont(ofSize: 12, weight: (isPending || highlighted) ? .semibold : .regular)
            cell.textColor = isPending ? .systemOrange : (highlighted ? .systemBlue : .labelColor)
        case "role":
            cell.stringValue = ctrl.role
            cell.font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
            cell.textColor = .secondaryLabelColor
        case "state":
            if isPending {
                cell.stringValue = "Pending Confirm"
                cell.textColor = .systemOrange
            } else if !ctrl.visible {
                cell.stringValue = "Hidden"
                cell.textColor = .tertiaryLabelColor
            } else if !ctrl.enabled {
                cell.stringValue = "Disabled"
                cell.textColor = .systemRed
            } else if highlighted {
                cell.stringValue = "Highlighted"
                cell.textColor = .systemBlue
            } else {
                cell.stringValue = "Ready"
                cell.textColor = .secondaryLabelColor
            }
            cell.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        default:
            cell.stringValue = ""
        }
        return cell
    }
}
