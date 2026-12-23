# MiniBeach

Native Swift iPhone app that shows the live desktop of the owner's Mac mini and controls it from the phone. Personal use, installed from Xcode with a free Apple Account. See [README.md](README.md) for the current status and scope.

## Current state

In development, on `main`. The Xcode project `MiniBeach.xcodeproj` has an app target, a unit-test target (`MiniBeachTests`) and a UI-test target (`MiniBeachUITests`).

- The app's adapter is `MarionetteEngine`, over the Marionette AppleScreenSharing packages vendored under `Vendor/Marionette/` at a pinned commit (see `Vendor/Marionette/README.md` and `THIRD-PARTY-NOTICES.md`). Do not edit files under `Vendor/Marionette/Packages/`.
- The earlier adapter (`RootshellEngine`, `NetworkByteStream`, rootshell-vnc 0.1.61) is still in the tree and still compiles, but the app no longer creates it. Two live sign-ins with it failed. The owner has asked to leave it in place for now; remove it only when asked.
- The owner reports one hands-on run on a physical iPhone: signed in, clicked into TextEdit, typed a sentence and dragged the window. It was not instrumented. No latency, update rate or network condition has been measured, and no automated test touches a real Mac.
- Automatic reconnection is switched off (`RemoteSession(retryDelays: [])` in `MiniBeachApp`): every sign-in starts from a tap. Do not turn it back on without the owner's say.

Run the tests (unit and UI) with:

```sh
xcodebuild test -project MiniBeach.xcodeproj -scheme MiniBeach \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro Max'
```

Add `-only-testing:MiniBeachTests` or `-only-testing:MiniBeachUITests` to run one of them. The software-keyboard UI tests skip themselves when the Simulator does not show the software keyboard; they say so in the result.

The only app code that may know about the protocol library is the adapter in `MiniBeach/Engine/`. Everything else is written against `RemoteDesktopEngine`.

Test doubles:

- The fake engine lives in the unit-test target only.
- The app target has one offline mode for the UI tests (`MiniBeach/OfflineTest/`, `MiniBeach/Engine/OfflineStandIn.swift`). It is compiled only in Debug (`#if DEBUG`), does nothing unless the app is launched with the UI tests' launch argument, shows a permanent "offline test" label, and replaces only the library's back end. It must stay absent from Release builds; the shared scheme runs Release.
- Tests never connect to a real Mac or to port 5900. They use loopback listeners they create, stand-in back ends, or the host `offline.invalid`.

## Live connections

- Do not open any connection to the owner's Mac (Screen Sharing, port 5900) unless the owner is present and has agreed to that test.
- The desktop opens and input is enabled only after the library confirms that the Mac was authenticated (SRP) and the session is encrypted. If either cannot be confirmed: close, show a clear error, and do not retry or fall back.
- Ask before switching protocol library, changing any Mac setting, or installing a build on the owner's iPhone.

## Product rules

- The app, UI, session management, and input handling are Swift. SwiftUI for navigation, setup, and settings; a native rendering surface for the desktop. No website, WebView, or browser-based VNC client.
- No subscription, paid SDK, app account, cloud relay, or recurring hosting cost.
- No analytics, purchases, session recording, or features that were not asked for.
- Use the Mac's built-in Screen Sharing service if it meets the confirmed requirements.
- Use an established native protocol or codec library. Verify its API against its source before calling it, and pin a verified version or commit. Never invent SDK methods.
- Never write custom cryptography, and never fall back silently to an unauthenticated connection.
- Saving a password is opt-in and goes in the Keychain. Forgetting the Mac deletes it.
- Diagnostics stay on the device and hold timings and counts only. Never log passwords, typed text, or desktop images.
- Be exact about what encrypts the session. Signing in to the Mac and encrypting the desktop stream are separate properties.

## Reporting rules

- Keep "built", "tested in Simulator", and "tested on physical devices" as three separate claims.
- Report only timings that were measured, with device, resolution, and network conditions. Simulator numbers are never a stand-in for hardware latency.
- Do not present a simulated desktop or a frozen last frame as a working connection.

## Privacy

- Do not put passwords, keys, device identifiers, hostnames, or IP addresses of the owner's machines in code, tests, commits, or docs. Use placeholders such as `mac-mini.local`.
- Do not guess which connected device belongs to the owner.

## Commits

- All work happens on `main`. Do not create feature branches or worktrees for this project; commit directly to `main` and push `main`. The Marionette adapter was the one exception the owner asked for; its branch, `marionette-adapter`, was merged into `main` on 2026-12-23.
- Commit or push only when asked.
- Every commit message must be fully descriptive and cover everything in the commit:
  - A subject line that says what changed.
  - A body that lists each change, the reason for it, and any behaviour that is different afterwards.
  - Files added, removed, or renamed, when that is not obvious from the subject.
  - How it was verified (built, Simulator, physical device) or a plain statement that it was not.
  - Known gaps or follow-up work left out of the commit.
- Do not add a `Co-Authored-By` trailer, a "Generated with" line, or any other AI or tool attribution to commit messages or pull request descriptions. Abhishek Pattnaik is the sole author and receives full credit.
- Commit under the configured git identity. Do not change `user.name` or `user.email`.
- Keep `Package.resolved` committed so dependency versions stay pinned.
