import AppKit
import Foundation

// Headless self-test runs before touching AppKit, AX, Speech, or Microphone APIs.
if CommandLine.arguments.contains("--self-test") {
    let code = SelfTestRunner.run()
    exit(code)
}

// Offscreen visual QA walkthrough: synthetic demo ONLY, prohibited activation policy,
// never orders window front, never enumerates live windows or touches AX/mic/speech.
if CommandLine.arguments.contains("--demo-walkthrough") {
    guard CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--demo-walkthrough" else {
        fputs("Usage: CueWindow --demo-walkthrough <new-output-directory>\n", stderr)
        exit(2)
    }
    let outputDir = CommandLine.arguments[2]
    let code = MainActor.assumeIsolated {
        DemoWalkthroughRunner.run(outputDirectoryPath: outputDir)
    }
    exit(code)
}

@MainActor
final class CueWindowAppDelegate: NSObject, NSApplicationDelegate {
    private var controller: CueWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        installStandardMenus()
        let windowController = CueWindowController()
        self.controller = windowController
        windowController.show()
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller?.shutdownEverything()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    private func installStandardMenus() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu(title: "CueWindow")
        appMenu.addItem(
            withTitle: "Quit CueWindow",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appMenuItem.submenu = appMenu

        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu

        NSApp.mainMenu = mainMenu
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let delegate = CueWindowAppDelegate()
    app.delegate = delegate
    app.run()
}
