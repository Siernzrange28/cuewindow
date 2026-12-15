# CueWindow

**macOS · Source alpha · MIT**

Pick a window, find a button by name, and change your mind before anything gets pressed. CueWindow follows the buttons that a Mac app exposes through Accessibility. Type a command or opt in to on-device speech. Each proposed press needs a separate confirmation.

## Try the demo first

Build from the repository root on macOS 14 or later with a current Rust toolchain (including rustfmt and Clippy), Make and the Swift compiler from Xcode or its Command Line Tools. On Mac, `make test` also builds the app and runs its synthetic self-test.

```sh
make test
open build/CueWindow.app
```

Select **Synthetic Demo** and click **Start Observing**. Type each command and click **Run**. This path needs no Accessibility, Microphone or Speech Recognition permission. The controls are simulated, so no files are exported or saved.

1. Enter `press Export Mix`. Check that **Export Mix** is pending.
2. Enter `instead Save Draft`. The proposal should change to **Save Draft**.
3. Click **Cancel**. The proposal should disappear. Neither button should have fired.
4. Enter `press Toggle Grid` and click **Confirm Single Press**. Check for a single simulated press.
5. Enter `press Export Mix` again and click **Rename Target**. In this demo only, try to confirm if the proposal is still visible. The renamed button must stay at zero presses.
6. Click **Stop Observing**. Use **Reset Demo** to restore the controls before repeating the test.

## Commands

| Command | What to expect |
| --- | --- |
| `list` | See the available controls. |
| `show <label>` | Find buttons that match a name. |
| `press <label>` | Preview a single proposed press. Check the full label. |
| `instead <other label>` | Replace the proposal before confirming. |
| `cancel` or `stop` | Discard the pending press. |

Use a button name in place of each placeholder. An exact match takes priority over partial matches. A tie at the best match level blocks the press. Pending actions expire after 15 seconds.

Saying `stop` or entering `cancel` discards a pending press. Click **Stop Observing** to end the session and turn off the microphone. Neither action can undo a press already sent to another app.

## Before using a real window

Click **Refresh**, pick a window, then click **Start Observing**. Keep that window in front while using the floating panel. Voice input is optional. The command words are in English.

* **Window access.** macOS grants [Accessibility access](https://support.apple.com/guide/mac-help/allow-accessibility-apps-to-access-your-mac-mh43185/mac) at the app level. The picker enumerates window metadata. CueWindow limits its control search to the window you choose. Treat the permission as sensitive. Window names and button labels can contain private text and may appear in the panel's recent activity. Quit the app to clear in-memory history.
* **Voice.** Typed commands work independently. Speech requires microphone and speech permissions, plus [on-device recognition support](https://developer.apple.com/documentation/speech/sfspeechrecognizer/supportsondevicerecognition). CueWindow requires [local recognition](https://developer.apple.com/documentation/speech/sfspeechrecognitionrequest/requiresondevicerecognition) and offers no cloud fallback.
* **Scope.** CueWindow reads accessible labels on a timer. It has no screenshot analysis, OCR, general-purpose agent, shell commands or keyboard recording. Custom-drawn controls, large control trees and brief changes between refreshes may be missed.
* **Confirmation.** Start with a reversible action in a disposable window. Check the app, window and full button name before confirming. A successful Accessibility request alone cannot prove the target app produced the result you expected.

## Review the same steps together

From the repository root after building, run the visual walkthrough. Use a new folder each time.

```sh
build/CueWindow.app/Contents/MacOS/CueWindow --demo-walkthrough build/first-walk
open build/first-walk
```

Compare the numbered PNGs at the default and smallest panel sizes. They show the app's own offscreen AppKit views with simulated controls. The walkthrough uses the panel's buttons and text field, without reading the desktop or starting the microphone.

| Checkpoint | What to look for |
| --- | --- |
| Replace | The proposed action changes to **Save Draft** everywhere. Neither action has fired. |
| Cancel | The confirmation disappears. All press counts are still zero. |
| Confirm | Only **Toggle Grid** counts one press. The same proposal cannot be confirmed again. |
| Rename | The press is rejected and the panel explains why. |
| Stop | Observation ends and no confirmation remains. |

If you spot a problem, note the step number, panel size, expected outcome and what appeared. The automated checks can pass even when a label is hard to read or the next step is unclear.

## What still needs a hands-on test

The synthetic window lets you try matching, replacement, cancellation and one-time confirmation. It cannot measure microphone accuracy, physical focus changes or third-party app behavior. For a first live check, choose a harmless button, stage a press, switch away from the target, then verify the pending action is gone. If it stays armed, stop the session and report the app and macOS version without sharing personal window titles, screenshots or speech.

## Development

The Rust library handles command parsing, label matching and pending actions. A native Swift host connects it to AppKit, Accessibility and Speech. The core can be checked without macOS.

```sh
cargo fmt --check
cargo test --locked --offline
cargo clippy --locked --offline --all-targets -- -D warnings
```

This is a source release. Build it locally. No prebuilt or notarized app is included.

[MIT license](LICENSE)
