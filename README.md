# MiniBeach

MiniBeach is a native Swift iPhone app for one job: open it, see the live desktop of your own Mac mini, and control that Mac from the phone. Tap, drag, scroll, and type on the Mac desktop over Wi-Fi or a private VPN, with no subscription.

## Status

**Planning. No app code exists yet.**

| Stage | State |
| --- | --- |
| Requirements brief | Written |
| Architecture and dependency evaluation | In progress |
| Scope questions (devices, displays, away-from-home access) | Waiting on answers |
| Xcode project | Not created |
| Built | No |
| Tested in Simulator | No |
| Tested on physical devices | No |

This README will be replaced with setup, signing, gesture, and limitation notes once the project is built and tested.

## What it is meant to do

- Connect to the Mac by hostname or IP address, or pick a nearby Mac found with Bonjour.
- Sign in to the Mac, show its live desktop, and send pointer and keyboard input.
- Use a relative trackpad by default: glide to move, tap to click, two-finger tap to right-click, two-finger swipe to scroll, long-press and move to drag.
- Offer a view-only mode that pans and zooms without sending mouse events.
- Type with the iOS keyboard, with an accessory row for Esc, Tab, arrows, and Mac modifiers.
- Show honest connection states: connecting, authenticating, waiting for the first frame, live, reconnecting, disconnected.

## Constraints

- Native Swift: SwiftUI for navigation, setup, and settings, and a native rendering surface for the desktop. Not a website, WebView, or browser-based VNC client.
- Personal use, installed from Xcode with a free Apple Account. The app must be reinstalled every seven days.
- No subscription, paid SDK, app account, cloud relay, or recurring hosting cost.
- No analytics, purchases, or session recording.
- Uses the Mac's built-in Screen Sharing service if it meets the confirmed requirements.
- Remembering a password is opt-in and uses the iOS Keychain. Forgetting the Mac removes it.
- Diagnostics stay on the device and record timings and counts only, never passwords, typed text, or desktop images.

## Not decided yet

- Which RFB/VNC client library to use, and the pinned version.
- Minimum iOS version.
- Whether away-from-home access is in scope from day one, and over which private VPN.
- Single or multiple Mac displays, and whether the Mac runs without a monitor.
- Whether signing in to the Mac also encrypts the desktop stream. These are separate properties and will be documented once verified against the chosen setup.

## Repository layout

Only this README and `.gitignore` for now. The Xcode project, tests, and third-party notices will be added when the build starts.
