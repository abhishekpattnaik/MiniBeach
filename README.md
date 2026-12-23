# MiniBeach

**Your Mac mini's desktop, on your iPhone.** MiniBeach is a native Swift app that shows the live screen of a Mac and lets you drive it with a touch trackpad and the iOS keyboard. It talks to the Screen Sharing service that already ships in macOS, so there is nothing to install on the Mac, no account, no relay server and no subscription.

It is a personal project built to a strict brief: prove the real connection first, never present a frozen picture as live, never call a connection encrypted unless the protocol says so, and measure latency instead of claiming it.

> **Status: in development.** The app builds and its unit tests pass in the iOS Simulator. The first live sign-in against a real Mac has not been run yet, so nothing below is claimed as working end to end. The [status table](#status) says exactly what is and is not verified.

## Contents

- [What it does](#what-it-does)
- [Status](#status)
- [Screenshots](#screenshots)
- [How it works](#how-it-works)
- [Life of a connection](#life-of-a-connection)
- [Security model](#security-model)
- [The pixel path](#the-pixel-path)
- [The input path](#the-input-path)
- [Coordinates: three spaces, one transform](#coordinates-three-spaces-one-transform)
- [Touch gestures](#touch-gestures)
- [Choosing the protocol library](#choosing-the-protocol-library)
- [Engineering decisions](#engineering-decisions)
- [Testing](#testing)
- [Project layout](#project-layout)
- [Build and run](#build-and-run)
- [Known limits and open questions](#known-limits-and-open-questions)
- [Dependencies and licences](#dependencies-and-licences)

## What it does

- **Connects** to a Mac by hostname or IP address, at home or over a private VPN. Nearby Macs can be found with Bonjour.
- **Signs in** with a Mac user account, using the mutually authenticated method the Mac offers.
- **Shows the desktop** fitted to the screen in portrait or landscape, with pinch-to-zoom around the fingers and one-tap Fit.
- **Controls the Mac** with a relative trackpad: glide to move, tap to click, two-finger tap to right-click, two-finger swipe to scroll, press-and-hold then move to drag.
- **Types** with the iOS keyboard, plus an accessory row for Esc, Tab, arrows and the four Mac modifiers with their held state shown.
- **Offers a view-only mode** where touches pan and zoom the picture and nothing is sent to the Mac.
- **Tells the truth about the connection**: connecting, signing in, waiting for the first frame, live, reconnecting and disconnected are separate states with separate UI.

What it deliberately leaves out: clipboard sync, audio, file transfer, hardware keyboard handling, multiple saved Macs, analytics, purchases and session recording.

## Status

| Area | Built | Unit-tested in Simulator | Verified against a real Mac | Verified on a physical iPhone |
| --- | :---: | :---: | :---: | :---: |
| Session state machine, bounded reconnect, stale-callback guard | Yes | Yes | No | No |
| Coordinate mapping (fit, zoom, pan, rotation, resolution change) | Yes | Yes | No | No |
| Input state, ordered release, input queue coalescing | Yes | Yes | No | No |
| Fail-closed opening (verified Mac + encrypted session required) | Yes | Yes | No | No |
| Metal renderer and display-link pacing | Yes | No (needs pixels) | No | No |
| Touch gesture layer and software keyboard | Yes | No (needs touches) | No | No |
| Screens: Home, Add Mac, sign-in, live desktop | Yes | No | No | No |
| Bonjour discovery | Written, not yet wired into Home | No | No | No |
| Protocol adapter (rootshell-vnc) | In progress | No | No | No |
| Latency measurements | Instrumented | Not applicable | No | No |

Measured so far, without sending any credentials: the target Mac (macOS 27.3) announces `RFB 003.889` and offers security types 30, 33, 36 and 35. The legacy VNC password (type 2) and "no authentication" (type 1) are not offered.

## Screenshots

Screenshots and a short screen recording will be added after the first successful session on a physical iPhone. None are shown before then, because a mock-up of a remote desktop is exactly what this project refuses to pass off as a result.

## How it works

The app is layered so that everything above one protocol boundary knows nothing about the VNC library, and everything the library needs is translated in a single adapter.

```mermaid
flowchart TB
    subgraph UI["SwiftUI: navigation, setup, status"]
        Home["HomeView<br/>My Mac"]
        Add["AddMacView"]
        Cred["CredentialSheet"]
        Screen["DesktopScreen<br/>toolbar and status cards"]
    end

    subgraph Desktop["UIKit: the live desktop"]
        VC["DesktopViewController"]
        Gest["TrackpadGestureView"]
        Keys["KeyboardInputView<br/>+ accessory row"]
        Metal["MetalDesktopView<br/>CAMetalLayer + display link"]
        Cursor["Pointer layer"]
    end

    subgraph Core["Session and input (main actor)"]
        Session["RemoteSession<br/>state, generations, retry"]
        Input["InputController<br/>held buttons and keys, viewport"]
    end

    subgraph Boundary["Engine boundary"]
        Proto[["RemoteDesktopEngine protocol"]]
        Mailbox[("FrameMailbox<br/>latest picture only")]
        Queue[("InputQueue<br/>coalescing")]
    end

    subgraph Engine["Adapter and library (off the main thread)"]
        Adapter["RootshellEngine adapter"]
        Lib["rootshell-vnc<br/>RFB protocol, sign-in, decoders"]
        Net["Network.framework TCP"]
    end

    Mac[("Mac mini<br/>Screen Sharing, TCP 5900")]

    Home --> Session
    Screen --> VC
    VC --> Gest & Keys & Metal & Cursor
    Gest --> Input
    Keys --> Input
    Input -->|events| Queue
    Session --> Proto
    Proto --> Adapter
    Adapter --> Lib --> Net <--> Mac
    Queue --> Adapter
    Adapter -->|surfaces| Mailbox
    Mailbox --> Metal
    Adapter -.->|status only| Session
    Session -.->|state| Screen
    Store["MacStore + Keychain"] --- Home
```

Two things are worth noticing in that picture:

1. **Pixels and status travel on different roads.** Pictures go from the decoder to the renderer through `FrameMailbox` and never touch the main thread or SwiftUI state. Only connection status is published to the UI.
2. **Input has its own road too.** Touches become events in `InputQueue`, and one dedicated sender in the adapter drains it. Input is never queued behind decoding or drawing.

## Life of a connection

`RemoteSession` owns one state value. Each state maps to different UI, so they are never merged.

```mermaid
stateDiagram-v2
    [*] --> Idle
    Idle --> Connecting: Connect
    Connecting --> Authenticating: handshake started
    Authenticating --> NeedsCredentials: no saved password
    NeedsCredentials --> Authenticating: user submits
    Authenticating --> NeedsCredentials: Mac rejected name or password
    Authenticating --> WaitingForFirstFrame: Mac verified and session encrypted
    WaitingForFirstFrame --> Live: first pixels arrive
    Live --> Reconnecting: connection dropped or app returned from background
    Reconnecting --> Live: pixels arrive again
    Reconnecting --> Disconnected: retries exhausted
    Connecting --> Disconnected: unreachable or Local Network denied
    Authenticating --> Disconnected: Mac not verified or session not encrypted
    Live --> Disconnected: user disconnects
    Disconnected --> Connecting: Retry
    Disconnected --> [*]
```

Rules that fall out of this design:

- **Signed in is not live.** "Waiting for the first frame" is its own state. The session becomes live only when pixels from the current connection have arrived.
- **A frozen frame is never shown as live.** While reconnecting, the last picture may stay on screen, but it is drawn dimmed under a "Reconnecting" card and input is not accepted.
- **A wrong password goes straight back to credential entry**, with the rejected credentials forgotten so they are never retried automatically.
- **An unreachable Mac offers Retry and Edit Address**, not a spinner.
- **Reconnect delays are bounded** (0.3 s, 1 s, 2 s, 4 s, 8 s). After the last one the app gives up and says so.

### The stale-callback guard

Every connection attempt gets a new generation number, a new engine instance, a new frame mailbox and a new input queue. Callbacks from the engine carry the generation they were created under and are dropped if a newer attempt has started.

```mermaid
sequenceDiagram
    participant S as RemoteSession
    participant E1 as Engine 1 (generation 1)
    participant E2 as Engine 2 (generation 2)

    S->>E1: start
    E1-->>S: live
    E1-->>S: connection lost
    Note over S: generation becomes 2
    S->>E2: start
    E1--)S: late "first frame"
    Note over S: generation 1 is not current, dropped
    E1--)S: late "authentication failed"
    Note over S: dropped
    E2-->>S: first frame
    Note over S: live, on the new connection
```

This is covered by a unit test that fires every kind of late callback from an old engine and checks that the new attempt's state, mailbox and protection status are untouched.

## Security model

Signing in to the Mac and encrypting the desktop stream are separate properties. MiniBeach treats them separately and reports each from what the library actually negotiated.

```mermaid
sequenceDiagram
    participant App as MiniBeach
    participant Mac as Mac Screen Sharing

    App->>Mac: TCP connect
    Mac-->>App: version and offered sign-in methods
    Note over App: only the mutually authenticated method is accepted
    App->>Mac: SRP sign-in (password never sent)
    Mac-->>App: proof that the Mac knows the password too
    alt Mac's proof does not verify
        App-xMac: close
        Note over App: "Couldn't verify the Mac", no retry
    end
    App->>Mac: request session encryption
    alt Mac does not encrypt the session
        App-xMac: close
        Note over App: "Session not encrypted", no retry
    end
    Note over App,Mac: both confirmed: desktop opens, input enabled
    Mac-->>App: encrypted desktop updates
    App->>Mac: encrypted pointer and key events
```

| Property | How it is established | What the app does if it cannot be confirmed |
| --- | --- | --- |
| The Mac knows your password, and you know it | SRP sign-in (security type 36). The password itself never crosses the network. | Closes the connection, shows "Couldn't verify the Mac". No weaker method is tried. |
| The desktop and keystrokes are encrypted | Apple's session encryption, reported by the library's live state after negotiation. | Closes the connection, shows "Session not encrypted". The desktop is never opened. |
| The password on the phone | Stored only if you opt in, in the iOS Keychain, device-only and readable only while unlocked. | Forgetting the Mac deletes it. |

Design points:

- **Fail closed, twice.** The adapter refuses to publish a picture before both conditions hold. The session then checks the same condition again before it enters the live state, so a mistake in one layer cannot by itself put an unprotected desktop on screen.
- **No silent fallback.** There is no "try a weaker sign-in" path and no automatic retry after a failed verification.
- **A private IP address is not encryption.** The app never labels a connection encrypted because of where it points. If a VPN is carrying the traffic, that is true but outside what the app can verify.
- **No home-grown cryptography.** All protocol cryptography lives in the library.
- **Private diagnostics.** Timings and counts only, kept in memory on the device. No passwords, typed text, key values, pointer positions or pixels.

## The pixel path

```mermaid
flowchart LR
    Net["Encoded update<br/>from the Mac"] --> Dec["Decode on one serial queue<br/>in protocol order"]
    Dec --> FB["Library framebuffer<br/>(the single authoritative copy)"]
    FB --> Sync["Copy changed rectangles<br/>into an idle surface"]
    Sync --> MB[("FrameMailbox<br/>holds 1 pending picture")]
    MB --> Tick{"Display link tick<br/>anything new?"}
    Tick -->|no, twice| Pause["Pause the display link"]
    Tick -->|yes| Tex["Zero-copy Metal texture<br/>over the IOSurface"]
    Tex --> Draw["Draw one quad, present"]
```

- **One authoritative framebuffer.** Every rectangle is applied in the order the server sent it. That ordering matters because some encodings carry compression state from one rectangle to the next.
- **Skip presentations, never updates.** The mailbox keeps only the newest picture. If the renderer is behind, older pictures are replaced before they are drawn, while the framebuffer has still received every update. A slow moment produces one fresh frame, not seconds of delayed playback.
- **No full-frame conversions.** The library hands out `IOSurface`s. Metal samples them directly, so there is no `CGImage` rebuild and no per-frame upload of a 33 MB 4K picture.
- **Bounded work.** At most one picture waits in the mailbox and at most one frame is in flight to the GPU.
- **Quiet when still.** The display link runs only while something changed. A static desktop costs no CPU or GPU on the phone.
- **Stale is visibly stale.** Whenever the session is not live, the renderer draws the last picture at reduced brightness.

## The input path

```mermaid
flowchart LR
    Touch["UITouch"] --> Rec["Gesture recognizers<br/>explicit ownership"]
    Rec --> IC["InputController<br/>intents: glide, click, drag, scroll, type"]
    IC --> St["InputState<br/>what is held down"]
    St --> Q[("InputQueue<br/>per connection")]
    Q --> Send["Single sender task"]
    Send --> Mac["Mac"]
    IC --> Ptr["Local pointer layer<br/>moves in the same frame"]
```

- **The pointer moves locally first.** The Mac sends the pointer shape separately from the desktop picture, so the app draws the pointer itself at the position it is sending. It follows the finger on the next display frame instead of waiting for the Mac to send back a picture, and there is only ever one pointer on screen.
- **Coalesce moves, never clicks.** While a network write is in progress, consecutive pointer moves collapse into the newest and scroll distances add up. Button changes and key events are never merged, dropped or reordered. Moves and button changes are separate event types precisely so that a move can never overwrite the position of a press.
- **Everything pressed is released.** All presses go through `InputState`, so the app can always produce the exact releases needed. On gesture cancellation, disconnect, app interruption or entering view-only mode it releases mouse buttons first and then keys, newest first, so a drag or a shortcut is never left half-finished on the Mac.
- **Input only while live.** Events are accepted only in the live state, so nothing is ever sent at a picture that is not the Mac's current desktop.
- **A new connection starts clean.** Each attempt gets a fresh queue, so input queued for one connection cannot be replayed into the next.

## Coordinates: three spaces, one transform

A touch has to cross three coordinate spaces before it means anything to the Mac:

| Space | Example | Notes |
| --- | --- | --- |
| View points | 440 x 956 | The iPhone view, in points |
| Visible window | zoom 3x, centred on (2136, 1008) | What part of the desktop is on screen |
| Framebuffer pixels | 3840 x 2160 | The Mac's full backing resolution, not its point size |

`ViewportTransform` stores only two things: **which desktop pixel is in the middle of the view**, and **a zoom factor relative to Fit**. Neither depends on the view's size, which is what makes the awkward cases simple:

- **Rotation or the keyboard appearing** changes the view size only. A fitted desktop stays fitted and a magnified one keeps the same centre.
- **Letterboxing** needs no special case. When the desktop is narrower than the view on an axis, the centre is pinned to the middle of the desktop on that axis, which leaves equal bars. A touch in a bar maps to "not on the desktop" instead of to an edge pixel.
- **Pinch** keeps the desktop point under the fingers fixed by solving for the new centre.
- **A Mac resolution change** rescales the centre proportionally, so the same region stays in view.
- **Reaching the whole desktop while zoomed** works because the viewport follows the remote pointer.

## Touch gestures

| Gesture | Trackpad mode | View-only mode |
| --- | --- | --- |
| One-finger glide | Move the Mac's pointer | Pan the magnified view |
| Tap | Click | Nothing |
| Two quick taps | Two clicks, which the Mac treats as a double-click | Nothing |
| Two-finger tap | Right-click | Nothing |
| Two-finger swipe | Scroll the Mac document | Pan the view |
| Press and hold, then move | Drag with the primary button held | Pan the view |
| Pinch | Zoom the view around the fingers | Zoom the view around the fingers |

Design notes:

- **The first click is immediate.** A tap is not made to wait and see whether a second tap follows. Every tap clicks at once, and two quick taps are two clicks.
- **Two fingers, one owner.** The first clear motion decides whether a two-finger gesture is a zoom or a scroll, and the other meaning is locked out until the fingers lift. A pinch can never scroll or click the Mac.
- **Toolbar taps never reach the Mac.** The toolbar is a separate layer above the gesture surface.
- **Slow is precise, fast is far.** Slow glides move the pointer the same on-screen distance as the finger; fast ones are amplified up to 3x. Zooming in automatically gives finer control.

## Choosing the protocol library

The library was chosen on evidence, not reputation. Each candidate was built with Xcode 27.3 for iOS, its API and licences were read from source at a pinned commit, and its handshake was run against the target Mac up to the point where a password would be needed. A second, independent pass then tried to refute each finding.

| Candidate | Licence | Builds for iOS | Mutual sign-in (SRP) | Session encryption | Outcome |
| --- | --- | :---: | :---: | :---: | --- |
| [rootshell-vnc](https://github.com/kitknox/rootshell-vnc) 0.1.61 | MIT | Yes | Yes | Yes | **Selected**, pending the live sign-in test. A normal pinned Swift package, so no third-party source lives in this repo. |
| Marionette (AppleScreenSharing package) | Apache-2.0 | Yes | Yes | Yes | Fallback. Stricter fail-closed flags, but it can only be used by copying several packages into the repo. |
| RoyalVNCKit 1.1.0 | MIT | Yes | No | No | Rejected. Archived upstream, no session encryption, and it prefers "no authentication" when a server offers it. |
| LibVNCClient | GPL-2.0 | No upstream support | No | No | Rejected on licence and iOS build effort. |

Things the evaluation turned up that shaped the design:

- **macOS 26.6 changed the classic sign-in to a 4096-bit key exchange**, which broke at least one well-known VNC viewer. The handshake against the target Mac confirmed those parameters.
- **The standard sign-in does not encrypt the session.** Only clients that speak Apple's extensions get an encrypted stream, which is why a generic VNC library was not enough.
- **The selected library's safest path is its least travelled one.** Left alone it prefers a weaker sign-in for Macs and treats encryption as best effort. MiniBeach pins the mutually authenticated method and enforces encryption itself.
- **Unoptimised big-number arithmetic is slow.** A 4096-bit exchange measured 27 s in a Debug build and 0.7 s in Release on the Mac, so the shared scheme runs the app in Release.

## Engineering decisions

| Decision | Why |
| --- | --- |
| Prove the connection before polishing the UI | A beautiful screen around a simulated desktop is not a deliverable. |
| One protocol boundary, one adapter | The session, renderer and input are testable without a network, and the library can be swapped. |
| A fresh engine, mailbox and queue per attempt | Stale callbacks and stale input cannot leak into a new connection. |
| `DispatchQueue.main.async` for engine callbacks, not `Task` | It guarantees callbacks run in the order they were issued. |
| Metal over `CGImage` | Zero-copy textures over the library's surfaces; pan and zoom never touch pixels. |
| Shader compiled at launch from source | The project builds on a stock Xcode without the separately downloaded Metal Toolchain component. |
| Own TCP transport under the library | Local Network denial can be reported precisely, dead connections are noticed in seconds, and system proxies are not followed. |
| SwiftUI for setup, UIKit for the desktop | Gesture ownership, the keyboard responder and the Metal layer need UIKit's control. |
| Release configuration for Run | The library's sign-in arithmetic is many times slower unoptimised. |
| Deterministic fake engine in tests only | Timing-sensitive session behaviour is tested exactly; the app itself always uses the real connection. |

## Testing

34 unit tests run in the iOS Simulator with Swift Testing. They cover the parts where a subtle mistake would be invisible until it bit:

- **Coordinate mapping** (15 tests): fit and letterboxing in both orientations, touches in letterbox bars, corner pixels, pinch anchoring, zoom limits, pan clamping, rotation while zoomed, a tap landing on the intended pixel after zoom and rotation, resolution change, and pointer clamping.
- **Input state and queue** (8 tests): release order of buttons and modifiers, idempotent presses, reset without sends, move coalescing that keeps the final position, no merging across clicks or keys, scroll distance accumulation, and keysym mapping.
- **Session** (11 tests): state progression, wrong password, unreachable host, the late callback after reconnect, bounded retries, release-before-stop on disconnect, no input unless live, view-only mode, background and foreground, and both fail-closed security cases.

What unit tests cannot show, and what is still owed:

| Check | Where it must run | State |
| --- | --- | --- |
| Real sign-in, first frame, click, type, drag | Simulator against the real Mac | Pending |
| Wrong credentials, lost connectivity, reconnect, lock screen | Simulator and iPhone against the real Mac | Pending |
| Touch-to-send-queue latency (p50, p95) | Physical iPhone only | Pending |
| Remote update rate at 3840 x 2160 | Physical iPhone, home Wi-Fi | Pending |
| Quiet desktop versus rapidly changing desktop: CPU and queue growth | Physical iPhone | Pending |
| Cellular over VPN | Physical iPhone | Pending |

Simulator numbers will never be reported as hardware latency, and a display link firing 120 times a second will never be reported as 120 remote frames per second. The Mac's update rate and the network decide what actually arrives.

## Project layout

```
MiniBeach.xcodeproj
Config/
  Shared.xcconfig            build settings shared by all targets
  Info.plist                 Bonjour service type, high refresh rate opt-in
MiniBeach/
  App/                       app entry point
  Screens/                   SwiftUI: Home, Add Mac, sign-in sheet, desktop screen
  Desktop/                   UIKit: desktop controller, gesture surface, keyboard view
  Session/                   RemoteSession: state, generations, retry
  Engine/                    protocol boundary and the library adapter
  Render/                    FrameMailbox, Metal renderer, display-link view
  Input/                     viewport transform, pointer, input state, queue, keysyms
  Discovery/                 Bonjour browser for nearby Macs
  Credentials/               Keychain storage
  Model/                     the saved Mac
  Diagnostics/               local timings and counters
MiniBeachTests/              unit tests and the fake engine
```

## Build and run

**Requirements:** Xcode 27.3, an iPhone on iOS 27, a Mac with Screen Sharing turned on, and an Apple Account (a free one is enough).

**On the Mac**

1. Open System Settings, then General, then Sharing.
2. Turn on Screen Sharing.
3. Select the info button next to it and check that your account is allowed.
4. Leave "VNC viewers may control screen with password" off. MiniBeach does not use it.

**In Xcode**

1. Open `MiniBeach.xcodeproj`. Swift packages resolve on first open.
2. Select the MiniBeach target, open Signing & Capabilities, and choose your Personal Team.
3. Pick your iPhone and press Run. The shared scheme runs the Release configuration on purpose.
4. On the iPhone, enable Developer Mode if asked and trust the developer certificate.

With a free Apple Account the app must be reinstalled from Xcode every seven days. If the profile lapses while you are away from the Mac, the app cannot be restored remotely.

**Tests**

```sh
xcodebuild test -project MiniBeach.xcodeproj -scheme MiniBeach \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro Max'
```

## Known limits and open questions

- **The first live sign-in has not been run.** Whether the mutually authenticated sign-in and session encryption work against macOS 27.3 with this library is the open compatibility question.
- **Speed at 4K is unmeasured.** The picture starts lossless at the Mac's full resolution. A lower-bandwidth adaptive mode exists in the protocol and will be offered only if measurements justify it.
- **The software keyboard sends characters, not keys.** There is no key-down/key-up pair, no key repeat, and non-ASCII characters depend on how the Mac maps them. The accessory row supplies the keys iOS does not have.
- **A locked Mac shows its lock screen** after sign-in; the Mac password is typed there as ordinary keystrokes.
- **With FileVault on, the Mac is unreachable after a restart** until someone unlocks the disk.
- **One display.** A Mac with several displays is outside the first release.
- **Headless Macs** are untested.

## Dependencies and licences

| Package | Licence | Role |
| --- | --- | --- |
| rootshell-vnc 0.1.61 | MIT | RFB protocol, Apple sign-in and session encryption, decoders |
| attaswift/BigInt | MIT | Big-number arithmetic used by the library's sign-in |
| apple/swift-nio, swift-nio-ssl, swift-nio-transport-services | Apache-2.0 | Required by the library's transport layer |
| apple/swift-atomics, swift-collections | Apache-2.0 with Swift exception | Transitive |

Exact versions are pinned in `Package.resolved`. Full notices will be added in a `THIRD-PARTY-NOTICES` file once the dependency graph is final.
