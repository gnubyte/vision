# assets

`screenshot.png` is referenced from the top of the project README, and `screenshots/` holds the
other scenes it links to (the chat with the plan panel, the setup wizard, Settings ▸ AI Models).
`logo/` holds the app icon (`AppIcon.icns`), the in-app logo (`logo.png`), and the source artwork `logo-source.png`
(both are made from it by `scripts/make-icons.py` in vision-windows, which writes the Windows and macOS icons together);
`bundle.sh` copies the first two into the app bundle. The iPhone app's icon
(`iOS/Vision/Assets.xcassets/AppIcon.appiconset/icon-1024.png`) is the same artwork cropped to its square, full-bleed
and opaque, since iOS rounds the corners itself.

## Regenerating the screenshots (the easy way)

The app ships a snapshot mode that needs no permission at all — it captures its own windows with
ScreenCaptureKit and never touches your settings, chats or Keychain:

```bash
.build/debug/Vision --snapshot /tmp/vision-shots            # every scene
.build/debug/Vision --snapshot /tmp/vision-shots --snapshot-scenes chat,code
```

`chat`, `code`, `code-agent` (code mode with no file open), `prompt-history`, `setup` and `settings-models`
— and `settings-models-subagents` (subagents on the primary's own provider), `settings-models-single` (one model
in the list), `code-focus` (code mode as it opens: the conversation alone), `code-vscode` (the VS Code layout),
`chat-steering` (messages sent while the agent works, one read and one waiting), `composer-history`
(⌃↑ walking earlier prompts), `goal-clip` (a finished goal's video in the chat), `plan-line` (a long job at work, with the step it is on above the composer) and
`plan-done` (the same job finished) — come out as 2x PNGs, over a made-up workspace
(the seeded "ledger" project). `cp /tmp/vision-shots/code.png assets/screenshot.png` and copy the
others into `assets/screenshots/`. `--snapshot-live <aws-profile>` first runs a real agent turn and
seeds the chat from what happened (see `assets/screenshots/seed-from-live-run.py`).

## Regenerating a screenshot by hand

Programmatic capture does work, as long as the process holding the Screen Recording permission is the
one calling it. Capture the app's own window by id rather than the whole screen:

```swift
// shot.swift — swift shot.swift assets/screenshot.png
import CoreGraphics
import Foundation

let target = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "shot.png"
guard let infos = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                             kCGNullWindowID) as? [[String: Any]] else { exit(1) }
for info in infos {
    guard (info[kCGWindowOwnerName as String] as? String) == "Vision",
          let bounds = info[kCGWindowBounds as String] as? [String: Any],
          let width = bounds["Width"] as? Double, width > 400,
          let number = info[kCGWindowNumber as String] as? UInt32 else { continue }
    let capture = Process()
    capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    capture.arguments = ["-x", "-o", "-l", String(number), target]
    try capture.run(); capture.waitUntilExit()
    exit(capture.terminationStatus)
}
exit(1)
```

`-l <windowid>` captures just that window, `-o` drops the drop shadow, `-x` silences the shutter.

What does *not* work, and why: `cacheDisplay` and `CALayer.render(in:)` come back blank because
SwiftUI content is drawn by the compositor rather than into layer backing stores, and `ImageRenderer`
refuses `NavigationSplitView` offscreen. If `screencapture` returns an empty image, the calling
process has not been granted Screen Recording — grant it in System Settings ▸ Privacy & Security.

The manual route still works too: focus the window, press ⇧⌘4 then Space, click the window, and move
the file from your Desktop.
