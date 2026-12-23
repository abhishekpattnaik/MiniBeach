# MiniBeach

Native Swift iPhone app that shows the live desktop of the owner's Mac mini and controls it from the phone. Personal use, installed from Xcode with a free Apple Account. See [README.md](README.md) for the current status and scope.

## Current state

Planning. There is no Xcode project, no dependency, and no build or test command yet. Update this file when those exist; do not describe commands or folders that have not been created.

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

- All work happens on `main`. Do not create feature branches or worktrees for this project; commit directly to `main` and push `main`.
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
