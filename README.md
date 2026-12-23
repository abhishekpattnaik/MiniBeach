# MiniBeach

**Your Mac mini's desktop, on your iPhone.** MiniBeach is a native Swift app that shows the live screen of a Mac and lets you drive it with a touch trackpad and the iOS keyboard. It talks to the Screen Sharing service that already ships in macOS, so there is nothing to install on the Mac, no account, no relay server and no subscription.

It is a personal project built to a strict brief: prove the real connection first, never present a frozen picture as live, never call a connection encrypted unless the protocol says so, and measure latency instead of claiming it.

> **Status: in use on the owner's iPhone, with measurements still owed.** On a physical iPhone the owner signed in to the Mac, clicked into a TextEdit document, typed a sentence and dragged the window. That run was reported by hand and was not instrumented: no latency, update rate or network conditions were recorded. The automated tests run offline in the iOS Simulator and never touch a Mac. The [status table](#status) keeps those claims apart.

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

- **Connects** to a Mac by hostname or IP address, at home or over a private VPN.
- **Signs in** with a Mac user account, using the mutually authenticated method the Mac offers.
- **Shows the desktop** fitted to the screen in portrait or landscape, with pinch-to-zoom around the fingers and one-tap Fit.
- **Controls the Mac** with a relative trackpad: glide to move, tap to click, two-finger tap to right-click, two-finger swipe to scroll, press-and-hold then move to drag.
- **Types** with the iOS keyboard, plus an accessory row for Esc, Tab, arrows and the four Mac modifiers with their held state shown.
- **Offers a view-only mode** where touches pan and zoom the picture and nothing is sent to the Mac.
- **Tells the truth about the connection**: connecting, signing in, waiting for the first frame, live and disconnected are separate states with separate UI.

What it deliberately leaves out: clipboard sync, audio, file transfer, hardware keyboard handling, multiple saved Macs, analytics, purchases and session recording.

## Status

Three kinds of claim are kept apart: what is **built**, what is **tested offline in the Simulator**, and what was **used against the real Mac from a physical iPhone**. The last column is the owner's report of one hands-on run, not an automated or measured result.

| Area | Built | Tested offline in Simulator | Real Mac, physical iPhone (owner-reported) |
| --- | :---: | :---: | --- |
| Protocol adapter (`MarionetteEngine`): sign-in, encryption check, pictures, input | Yes | Yes, against a stand-in back end and loopback listeners | Signed in and showed the live desktop |
| Touch trackpad and software keyboard | Yes | Yes, UI tests check the emitted key and pointer events | Clicked into TextEdit, typed a sentence, dragged a window |
| Metal renderer and display-link pacing | Yes | Draws the test pattern in UI tests; pixels are not checked | Desktop visible |
| Fail-closed opening (verified Mac and encrypted session required) | Yes | Yes, including the refusal paths | Sign-in succeeded; refusal paths not exercised live |
| One tap, one sign-in; no automatic retry | Yes | Yes, counted at a socket and at the library boundary | Not checked separately |
| Session state machine and stale-callback guard | Yes | Yes | Not checked separately |
| Coordinate mapping (fit, zoom, pan, rotation, resolution change) | Yes | Yes | Not checked separately |
| Input state, ordered release, input queue coalescing | Yes | Yes | Not checked separately |
| Automatic reconnect with bounded delays | Yes, switched off | Yes | Not used |
| Bonjour discovery of nearby Macs | Written, not wired into Home | No | No |
| Latency and update-rate measurements | Instrumented | Not applicable | Not measured |
| Cellular over a VPN | Not applicable | Not applicable | Not tested |

Measured without sending any credentials: the target Mac (macOS 27.3) announces `RFB 003.889` and offers security types 30, 33, 36 and 35. The legacy VNC password (type 2) and "no authentication" (type 1) are not offered.

## Screenshots

| Home | Desktop, view only | Keyboard and modifier row |
| :---: | :---: | :---: |
| <img src="docs/screenshots/home.png" width="230" alt="Home screen with one saved Mac and a Connect button"> | <img src="docs/screenshots/desktop-view-only.png" width="230" alt="Desktop screen in view-only mode with the toolbar"> | <img src="docs/screenshots/desktop-keyboard.png" width="230" alt="Desktop above the iOS keyboard with the accessory row, Command held"> |

| Connection lost | Protection line and Disconnect |
| :---: | :---: |
| <img src="docs/screenshots/connection-lost.png" width="230" alt="Connection lost card with a Reconnect button over a dimmed picture"> | <img src="docs/screenshots/more-menu.png" width="230" alt="More menu showing the stream protection line and Disconnect"> |

<img src="docs/screenshots/desktop-landscape.png" width="620" alt="Desktop fitted in landscape with the toolbar">

**What these are.** Home is the normal app. The other five are the real app UI running in its debug-only offline test mode in the Simulator, which draws a synthetic test pattern and labels itself "OFFLINE TEST" on every screen. They show the layout, toolbar, keyboard row and status cards. They are not pictures of a connection to a Mac and are not offered as evidence of one. No image of a real desktop is published here, on purpose: a remote desktop screenshot is a screenshot of someone's computer.

## How it works

The app is layered so that everything above one protocol boundary knows nothing about the protocol library, and everything the library needs is translated in a single adapter.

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
        Session["RemoteSession<br/>state, generations"]
        Input["InputController<br/>held buttons and keys, viewport"]
    end

    subgraph Boundary["Engine boundary"]
        Proto[["RemoteDesktopEngine protocol"]]
        Mailbox[("FrameMailbox<br/>latest picture only")]
        Queue[("InputQueue<br/>coalescing")]
    end

    subgraph Engine["Adapter and library (off the main thread)"]
        Adapter["MarionetteEngine adapter<br/>+ key and pointer mapping"]
        Lib["Marionette AppleScreenSharing<br/>vendored: protocol, sign-in,<br/>encryption, decoders"]
        Net["MarionetteTransport<br/>Network.framework TCP"]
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

1. **Pixels and status travel on different roads.** Pictures go from the library to the renderer through `FrameMailbox` and never touch the main thread or SwiftUI state. Only connection status is published to the UI.
2. **Input has its own road too.** Touches become events in `InputQueue`, and one dedicated sender in the adapter drains it. Input is never queued behind decoding or drawing.

## Life of a connection

`RemoteSession` owns one state value. Each state maps to different UI, so they are never merged.

```mermaid
stateDiagram-v2
    [*] --> Idle
    Idle --> Connecting: tap Connect
    Connecting --> NeedsCredentials: no saved password
    NeedsCredentials --> Authenticating: tap Sign In
    Connecting --> Authenticating: saved password
    Authenticating --> NeedsCredentials: Mac rejected name or password
    Authenticating --> WaitingForFirstFrame: Mac verified and session encrypted
    WaitingForFirstFrame --> Live: first pixels arrive
    Live --> Disconnected: connection dropped, app left the foreground, or Disconnect
    Connecting --> Disconnected: unreachable or Local Network denied
    Authenticating --> Disconnected: Mac not verified or session not encrypted
    Disconnected --> Connecting: tap Retry or Reconnect
    Disconnected --> [*]
```

Rules that fall out of this design:

- **Signed in is not live.** "Waiting for the first frame" is its own state. The session becomes live only when pixels from the current connection have arrived.
- **A frozen frame is never shown as live.** Whenever the session is not live, the last picture is drawn dimmed under a status card and input is not accepted.
- **Every sign-in starts from a tap.** Connect, Sign In, Retry and Reconnect each start exactly one attempt. A dropped desktop, a refused password or a return from the background never signs in again by itself. A second tap while an attempt is under way is ignored.
- **A wrong password goes straight back to credential entry**, with the rejected credentials forgotten.
- **An unreachable Mac offers Retry and Edit Address**, not a spinner.

Automatic reconnection with bounded delays (0.3 s, 1 s, 2 s, 4 s, 8 s) is written and unit-tested, and is currently switched off. Each reconnection is a new sign-in with the password held in memory, and that stays a deliberate action until the connection has been measured on real networks.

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
    App->>Mac: start session encryption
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
| The desktop and keystrokes are encrypted | Apple's session encryption (AES-128 records), reported by the library's live state after negotiation. | Closes the connection, shows "Session not encrypted". The desktop is never opened. |
| The password on the phone | Stored only if you opt in, in the iOS Keychain, device-only and readable only while unlocked. | Forgetting the Mac deletes it. |

Design points:

- **Fail closed, twice.** The adapter asks the library for server authentication and encryption as fixed requirements, then re-reads both results before it publishes a picture or sends any input. The session checks the same condition again before it enters the live state, so a mistake in one layer cannot by itself put an unprotected desktop on screen.
- **No silent fallback.** There is no "try a weaker sign-in" path, no unencrypted mode and no automatic retry after a failed verification.
- **One sign-in per tap.** The library would ask for the password up to three times on one connection; the adapter answers once and declines the rest.
- **A private IP address is not encryption.** The app never labels a connection encrypted because of where it points. If a VPN is carrying the traffic, that is true but outside what the app can verify.
- **No home-grown cryptography.** All protocol cryptography lives in the library, and its sign-in code is used unmodified.
- **Private diagnostics.** Timings and counts only, kept in memory on the device. No passwords, typed text, key values, pointer positions or pixels.

What crosses the network before encryption starts, read from the library's source and not from a packet capture: the protocol version, the choice of sign-in method, the account name inside the first SRP message, the viewer's name and description, and any status notice the Mac sends before its key update. The password, the desktop picture and all input do not.

## The pixel path

```mermaid
flowchart LR
    Net["Encrypted update<br/>from the Mac"] --> Dec["Library decodes<br/>in protocol order"]
    Dec --> FB["Library framebuffer<br/>(the single authoritative copy)"]
    FB --> Snap["Snapshot into a pooled<br/>IOSurface (pool of 3)"]
    Snap --> MB[("FrameMailbox<br/>holds 1 pending picture")]
    MB --> Tick{"Display link tick<br/>anything new?"}
    Tick -->|no, twice| Pause["Pause the display link"]
    Tick -->|yes| Tex["Zero-copy Metal texture<br/>over the IOSurface"]
    Tex --> Draw["Draw one quad, present"]
```

- **One authoritative framebuffer.** Every rectangle is applied in the order the server sent it. That ordering matters because some encodings carry compression state from one rectangle to the next.
- **Skip presentations, never updates.** The mailbox keeps only the newest picture. If the renderer is behind, older pictures are replaced before they are drawn, while the framebuffer has still received every update. A slow moment produces one fresh frame, not seconds of delayed playback.
- **No full-frame conversions.** The library hands out `IOSurface`-backed buffers and the adapter passes them on without copying. Metal samples them directly, so there is no `CGImage` rebuild and no per-frame upload of a 33 MB 4K picture.
- **Bounded work.** The library's pool holds three surfaces, at most one picture waits in the mailbox, and at most one frame is in flight to the GPU. A surface the app still holds cannot be handed out again.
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
    Send --> Map["Key and pointer mapping<br/>to the library's events"]
    Map --> Mac["Mac"]
    IC --> Ptr["Local pointer layer<br/>moves in the same frame"]
```

- **The pointer moves locally first.** The Mac sends the pointer shape separately from the desktop picture, so the app draws the pointer itself at the position it is sending. It follows the finger on the next display frame instead of waiting for the Mac to send back a picture, and there is only ever one pointer on screen.
- **Coalesce moves, never clicks.** While a network write is in progress, consecutive pointer moves collapse into the newest and scroll distances add up. Button changes and key events are never merged, dropped or reordered. Moves and button changes are separate event types precisely so that a move can never overwrite the position of a press.
- **Everything pressed is released.** All presses go through `InputState`, so the app can always produce the exact releases needed. On gesture cancellation, disconnect, app interruption or entering view-only mode it releases mouse buttons first and then keys, newest first, so a drag or a shortcut is never left half-finished on the Mac.
- **Input only while live.** Events are accepted only in the live state, so nothing is ever sent at a picture that is not the Mac's current desktop.
- **A new connection starts clean.** Each attempt gets a fresh queue, so input queued for one connection cannot be replayed into the next.
- **Keys are mapped in one place.** Named keys and modifiers go to the library as physical keys, US-layout characters as a key with its character, and everything else as text.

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

The library was chosen on evidence, and the first choice turned out to be wrong. Each candidate was built with Xcode 27.3 for iOS, its API and licences were read from source at a pinned commit, and its handshake was run against the target Mac up to the point where a password would be needed. Then the real sign-in decided.

| Candidate | Licence | Builds for iOS | Mutual sign-in (SRP) | Session encryption | Outcome |
| --- | --- | :---: | :---: | :---: | --- |
| [Marionette](https://github.com/TuringSoftware/Marionette) AppleScreenSharing package, commit `854290c` | Apache-2.0 | Yes | Yes | Yes | **In use.** Vendored at a pinned commit. The owner's hands-on sign-in to macOS 27.3 succeeded with it. |
| [rootshell-vnc](https://github.com/kitknox/rootshell-vnc) 0.1.61 | MIT | Yes | Yes | Yes | Tried first. Two live sign-ins failed against macOS 27.3. |
| RoyalVNCKit 1.1.0 | MIT | Yes | No | No | Rejected. Archived upstream, no session encryption, and it prefers "no authentication" when a server offers it. |
| LibVNCClient | GPL-2.0 | No upstream support | No | No | Rejected on licence and iOS build effort. |

What the two failed sign-ins showed, from the Mac's own log:

1. **First attempt: the Mac closed the connection during sign-in.** It read the sign-in method and the first SRP message as two separate arrivals and rejected the second. TCP is a byte stream, so that should not matter, but this Mac expected them together. Joining the two writes was tried as a compatibility experiment.
2. **Second attempt: the Mac read both, then could not find the account.** The likely cause, from comparing the two libraries' sign-in messages, is how the first SRP message names the account. That is inside the library's sign-in code, which this project does not modify, so the library was replaced instead.

Other things the evaluation turned up that shaped the design:

- **macOS 26.6 changed the classic sign-in to a 4096-bit key exchange**, which broke at least one well-known VNC viewer. The handshake against the target Mac confirmed those parameters.
- **The standard sign-in does not encrypt the session.** Only clients that speak Apple's extensions get an encrypted stream, which is why a generic VNC library was not enough.
- **The safest path is opt-in.** The library's authentication and encryption requirements default to off. MiniBeach turns both on and never tells the library it is inside a tunnel, which would switch the encryption requirement off again.
- **Vendoring was the only way to use it.** The upstream repository as a whole is GPL-3.0 because of a package MiniBeach does not use, while the packages used here are Apache-2.0. Only those were copied, with their licence texts, and nothing GPL is in this repository.
- **Unoptimised big-number arithmetic is slow.** A 4096-bit exchange measured 27 s in a Debug build and 0.7 s in Release on the Mac, so the shared scheme runs the app in Release.

## Engineering decisions

| Decision | Why |
| --- | --- |
| Prove the connection before polishing the UI | A beautiful screen around a simulated desktop is not a deliverable. |
| One protocol boundary, one adapter | The session, renderer and input are testable without a network, and the library could be swapped when the first one failed. |
| A fresh engine, mailbox and queue per attempt | Stale callbacks and stale input cannot leak into a new connection. |
| `DispatchQueue.main.async` for engine callbacks, not `Task` | It guarantees callbacks run in the order they were issued. |
| Metal over `CGImage` | Zero-copy textures over the library's surfaces; pan and zoom never touch pixels. |
| Shader compiled at launch from source | The project builds on a stock Xcode without the separately downloaded Metal Toolchain component. |
| Own TCP transport under the library | Local Network denial can be reported precisely, system proxies are not followed, and one engine can open only one stream, so a refused sign-in cannot be followed by a second connection. |
| Library vendored at a pinned commit, unmodified | Its build flags need local packages, its repository root is GPL, and a pin means the sign-in code that was tested is the code that ships. |
| Every sign-in starts from a tap | A reconnection is a sign-in with a stored password. Until real-network behaviour is measured, the app does not do that unasked. |
| SwiftUI for setup, UIKit for the desktop | Gesture ownership, the keyboard responder and the Metal layer need UIKit's control. |
| Release configuration for Run | The library's sign-in arithmetic is many times slower unoptimised. |
| Test doubles kept out of the shipped app | The fake engine lives in the unit-test target. The offline mode the UI tests use is compiled only into Debug builds, and the Release binary was inspected to confirm it contains none of it. |

## Testing

166 automated tests run in the iOS Simulator: 146 unit tests (Swift Testing) and 20 UI tests (XCTest). None of them connects to a Mac. They use loopback listeners they create themselves, stand-ins for the library's back end, or the unresolvable host `offline.invalid`.

Last full run, on this source tree, in the iPhone 18 Pro Max Simulator on iOS 27.3: 162 passed, 0 failed, 4 skipped. The four skipped are the UI tests that tap the on-screen software keyboard, which skip themselves when the Simulator does not show it; the same checks passed through XCUITest's text entry, and all 20 ran in a UI-only run.

**Unit tests**

- **Coordinate mapping** (15): fit and letterboxing in both orientations, touches in letterbox bars, corner pixels, pinch anchoring, zoom limits, pan clamping, rotation while zoomed, a tap landing on the intended pixel after zoom and rotation, resolution change, and pointer clamping.
- **Input state and queue** (8): release order of buttons and modifiers, idempotent presses, reset without sends, move coalescing that keeps the final position, no merging across clicks or keys, scroll accumulation, and keysym mapping.
- **Session** (21): state progression, wrong password, unreachable host, the late callback after reconnect, bounded retries, release-before-stop on disconnect and on leaving the foreground, no input unless live, view-only mode, both fail-closed cases, ignored double taps, and forgetting credentials.
- **Adapter** (54): key and shortcut mapping checked against the library's own keysym tables, pointer and scroll mapping, the one-answer prompt policy, failure mapping by stage, the transport's contract, and the pointer image.
- **Adapter with the library** (25): the options the engine hands the library, the re-check of "authenticated" and "encrypted", the real library against loopback listeners that must be refused (a non-Mac, a server offering only a weaker sign-in), time limits, and display changes.
- **One tap, one sign-in** (18): the app's own session with the real adapter and library against a loopback listener that counts connections. One tap gives one connection; the count stays at one through quiet periods and a background trip; one more tap gives exactly two.
- **Earlier adapter** (5): the write-joining experiment kept with the old adapter.

**UI tests**

These drive the real app (its gesture recognisers, keyboard view, session and adapter) in an offline mode that replaces only the library's back end, and check the events that come out, in order.

- **Pointer** (4): tap is one press and one release at one position; a two-finger tap is one secondary click; glide moves with no button; press-hold-and-move drags with the primary button held and releases it.
- **Keyboard** (9): a sentence with capitals, digits and punctuation; Return, Backspace, Tab, Esc and an arrow; a Command shortcut with the modifier down before the key and released after; latched Shift. Each runs twice, once by tapping the on-screen keys and once through XCUITest's text entry.
- **Releases on interruption** (5): a drag or held modifier is released before the session closes on Disconnect, on switching to view only, and on leaving the foreground.
- **View only** (1): taps, drags and typing send nothing.
- **Sign-in count** (1): through the real Connect and Reconnect buttons, with a dropped session and a background trip in between.

The tests that carry a requirement were each run once against a deliberately broken implementation, to confirm that they fail when the thing they check is wrong. Three such checks did not produce a failure and are recorded as limits of those tests, not hidden.

What these tests show is which events MiniBeach emits and hands to the library. They do not show that a Mac received them. That came from the hands-on run, and the checks still owed are below.

| Check | Where it must run | State |
| --- | --- | --- |
| Sign-in, live desktop, click, type, drag | Physical iPhone against the real Mac | Done once by hand, owner-reported |
| The protection line on a live session | Physical iPhone | Not recorded |
| Wrong credentials, lost connectivity, reconnect, lock screen | Physical iPhone against the real Mac | Pending |
| Touch-to-send-queue latency (p50, p95) | Physical iPhone only | Pending |
| Remote update rate at 3840 x 2160 | Physical iPhone, home Wi-Fi | Pending |
| Quiet desktop versus rapidly changing desktop: CPU and queue growth | Physical iPhone | Pending |
| Cellular over a VPN, and where that tunnel ends | Physical iPhone | Pending |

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
  Session/                   RemoteSession: state, generations, sign-in policy
  Engine/                    protocol boundary, the Marionette adapter, transport, key mapping
  Render/                    FrameMailbox, Metal renderer, display-link view
  Input/                     viewport transform, pointer, input state, queue, keysyms
  Discovery/                 Bonjour browser for nearby Macs
  Credentials/               Keychain storage
  Model/                     the saved Mac
  Diagnostics/               local timings and counters
  OfflineTest/               Debug-only offline mode used by the UI tests
MiniBeachTests/              unit tests and the fake engine
MiniBeachUITests/            UI tests, run against the offline mode
Vendor/Marionette/           the vendored library, its licences and provenance
docs/screenshots/            the images in this README
THIRD-PARTY-NOTICES.md       every third-party component and its licence
```

## Build and run

**Requirements:** Xcode 27.3, an iPhone on iOS 27, a Mac with Screen Sharing turned on, and an Apple Account (a free one is enough).

**On the Mac**

1. Open System Settings, then General, then Sharing.
2. Turn on Screen Sharing.
3. Select the info button next to it and check that your account is allowed.
4. Leave "VNC viewers may control screen with password" off. MiniBeach does not use it.

**In Xcode**

1. Open `MiniBeach.xcodeproj`. Swift packages resolve on first open; the protocol library is already in `Vendor/`.
2. Select the MiniBeach target, open Signing & Capabilities, and choose your Personal Team.
3. Pick your iPhone and press Run. The shared scheme runs the Release configuration on purpose.
4. On the iPhone, enable Developer Mode if asked and trust the developer certificate.

Sign in with your Mac account's short name and its password. With a free Apple Account the app must be reinstalled from Xcode every seven days. If the profile lapses while you are away from the Mac, the app cannot be restored remotely.

In the Simulator the app starts in view-only mode. The Simulator runs on a Mac, usually the Mac being controlled, and input sent to that Mac comes straight back into the Simulator window.

**Tests**

```sh
xcodebuild test -project MiniBeach.xcodeproj -scheme MiniBeach \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro Max'
```

Add `-only-testing:MiniBeachTests` or `-only-testing:MiniBeachUITests` to run one set.

## Known limits and open questions

- **Nothing has been measured.** The hands-on run showed that the app works; it produced no latency, update-rate or CPU figures. Speed at 4K is unknown. The picture starts lossless at the Mac's full resolution, and a lower-bandwidth mode will be offered only if measurements justify it.
- **Network coverage is thin.** The network used in the hands-on run was not recorded. Cellular over a VPN is untested, and so is a Mac that has to wake from sleep.
- **Reconnection is manual.** A dropped desktop shows a card with a Reconnect button. Leaving the app closes the session.
- **The password stays in memory after a session ends** until Close, Cancel or a new Connect, so Reconnect signs in without asking again. It is written to the Keychain only if you opt in.
- **The earlier adapter is still in the tree.** `RootshellEngine`, its transport and the rootshell-vnc package still compile and are linked, but the app never creates that engine. They are due for removal.
- **Nearby Macs are not listed yet.** The Bonjour browser is written but not wired into Home, so a Mac is added by name or address.
- **No key repeat.** The software keyboard sends each character once, and characters outside the US layout are sent as text, so how the Mac maps them depends on the Mac.
- **A locked Mac shows its lock screen** after sign-in; the Mac password is typed there as ordinary keystrokes.
- **With FileVault on, the Mac is unreachable after a restart** until someone unlocks the disk.
- **One display.** A Mac with several displays is untested. The app is built to show and control the main display only.
- **Headless Macs** are untested.

## Dependencies and licences

| Component | Licence | Role |
| --- | --- | --- |
| Marionette packages AppleScreenSharing, RemoteDesktopCore, RemoteDesktopDecode, SwiftSRTP (vendored, commit `854290c`) | Apache-2.0 | Screen Sharing protocol, SRP sign-in, session encryption, decoders |
| libsrtp v2.8.2 (vendored subset, compiled by SwiftSRTP) | BSD-3-Clause | Linked by the library for a media mode that MiniBeach does not enable |
| attaswift/BigInt 5.7.0 | MIT | Big-number arithmetic used by the library's sign-in |
| rootshell-vnc 0.1.61, with apple/swift-nio, swift-nio-ssl, swift-nio-transport-services, swift-atomics and swift-collections | MIT; Apache-2.0 | The earlier adapter and its dependencies, still linked and unused, due for removal |

Portions of the Marionette packages derive from rootshell-vnc and remotex, both MIT; their licence texts are kept with the vendored code. One app file, `MiniBeach/Engine/MarionetteInput.swift`, reproduces a key table from a Marionette file that is not vendored, under Apache-2.0.

Full details, revisions and where each licence text lives are in [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md) and [Vendor/Marionette/README.md](Vendor/Marionette/README.md). Remote package versions are pinned in `Package.resolved`.
