# Third-party notices

Third-party code that is compiled into the MiniBeach app on the `marionette-adapter` branch, as of
2026-12-23. Versions of remote packages are the pins in
`MiniBeach.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved`.

## Vendored in this repository

Details, the list of local changes and the licence audit are in
[Vendor/Marionette/README.md](Vendor/Marionette/README.md).

| Component | Version | Licence | Full text |
|---|---|---|---|
| Marionette packages `AppleScreenSharing` (targets `AppleScreenSharing`, `ARDProtocol`, `ARDCrypto`), `RemoteDesktopCore`, `RemoteDesktopDecode`, `SwiftSRTP`. © 2026 Turing Software, LLC. https://github.com/TuringSoftware/Marionette | commit `854290c3f68b9f6e46e73fc097eb10842d10f0ac` (tag `v1.0.1-1`), with four manifests modified | Apache-2.0 | `Vendor/Marionette/LICENSE-APACHE`, notices in `Vendor/Marionette/NOTICE` |
| Portions of those packages adapted from rootshell-vnc. © 2026 Rootshell LLC, Kit Knox. https://github.com/kitknox/rootshell-vnc | not recorded by Marionette | MIT | `Vendor/Marionette/LICENSES/rootshell-vnc-LICENSE.txt` |
| Portions of those packages that follow remotex. © 2026 Andrew Chen. https://github.com/andrewtheguy/remotex | not recorded by Marionette | MIT | `Vendor/Marionette/LICENSES/remotex-LICENSE.txt` |
| libsrtp, compiled by `SwiftSRTP`. © 2001–2017 Cisco Systems, Inc. https://github.com/cisco/libsrtp | `v2.8.2`, commit `448c27f9d976330f42f000000d6a0719b63dd073`, unmodified subset | BSD-3-Clause | `Vendor/Marionette/LICENSES/libsrtp-LICENSE.txt` |

The upstream Marionette repository as a whole is GPL-3.0-or-later because of a VNC package that
MiniBeach does not use and has not copied. Its README states that the packages listed above are
Apache-2.0, and each of their source files says so in an SPDX header.

## Reproduced or adapted in MiniBeach's own source

One app source file contains material from a Marionette file that is not vendored.

| MiniBeach file | What, and from where | Version | Licence | Full text |
|---|---|---|---|---|
| `MiniBeach/Engine/MarionetteInput.swift` | The US-layout key table (`MarionetteKeyMapper.usLayout`) is reproduced, with one row added, from `Packages/RemoteDesktopInteraction/Sources/RemoteDesktopInteraction/KeyTranslator.swift` lines 134–144. The key and shortcut rules of `MarionetteKeyMapper` are adapted from lines 57–120 of the same file. © 2026 Turing Software, LLC. https://github.com/TuringSoftware/Marionette | commit `854290c3f68b9f6e46e73fc097eb10842d10f0ac` (tag `v1.0.1-1`) | Apache-2.0 | `Vendor/Marionette/LICENSE-APACHE`, notices in `Vendor/Marionette/NOTICE` |

The rest of the `RemoteDesktopInteraction` package is not copied. The file's own comment names the
source, the copyright holder and the licence. If `Vendor/Marionette` is ever removed, the
Apache-2.0 text has to stay in the repository for this file.

## Fetched by Swift Package Manager

These are not stored in this repository. Each licence text is the named file in the package's own
repository at the pinned revision; a copy is kept here only where the last column says so.

| Component | Version | Revision | Licence | Full text |
|---|---|---|---|---|
| BigInt. © 2016–2017 Károly Lőrentey. https://github.com/attaswift/BigInt | 5.7.0 | `e07e00fa1fd435143a2dcf8b7eec9a7710b2fdfe` | MIT | `LICENSE.md` upstream; copy in `Vendor/Marionette/LICENSES/BigInt-LICENSE.md` |
| rootshell-vnc (products `RFBProtocol`, `RFBTransport`, `RFBRendering`). © 2026 Rootshell LLC, Kit Knox. https://github.com/kitknox/rootshell-vnc | 0.1.61 | `c05a8abdd1758eb1f6cc9620a22ae4811d2de9a4` | MIT | `LICENSE` upstream; identical copy in `Vendor/Marionette/LICENSES/rootshell-vnc-LICENSE.txt` |
| swift-nio. https://github.com/apple/swift-nio | 2.106.1 | `ba59188d8fe2b3ae302e70d8836c62a0d50fc38d` | Apache-2.0 | `LICENSE.txt` and `NOTICE.txt` upstream |
| swift-nio-ssl, which contains BoringSSL. https://github.com/apple/swift-nio-ssl | 2.39.1 | `9a4d939cb1e6870fcf16a0d447e243b0aaf9aa60` | Apache-2.0; BoringSSL is described in its `NOTICE.txt` as "Combination ISC and OpenSSL license" | `LICENSE.txt` and `NOTICE.txt` upstream |
| swift-nio-transport-services. https://github.com/apple/swift-nio-transport-services | 1.28.1 | `5a9a588ad2b5cb6d563e97ba5640b0ef817eb911` | Apache-2.0 | `LICENSE.txt` upstream |
| swift-atomics. https://github.com/apple/swift-atomics | 1.3.1 | `0442cb5a3f98ab802acb777929fdb446bda11a34` | Apache-2.0 with Runtime Library Exception | `LICENSE.txt` upstream |
| swift-collections. https://github.com/apple/swift-collections | 1.7.8 | `c423e344e9d88520855da70b8e51c38624895e8b` | Apache-2.0 with Runtime Library Exception | `LICENSE.txt` upstream |
| swift-system. https://github.com/apple/swift-system | 1.9.1 | `97add3185a407c9c2a8b5a09578c49bda2706dba` | Apache-2.0 with Runtime Library Exception | `LICENSE.txt` upstream |

Notes:

- BigInt is used by both the Marionette packages (requirement: from 5.7.0) and rootshell-vnc
  (requirement: from 5.3.0). One version, 5.7.0, is resolved and compiled once.
- rootshell-vnc and the six packages below it in the table are present only because the previous
  adapter is still linked. Nothing else needs them. They go away when that adapter is removed.
- swift-system is pinned because swift-nio declares it, but none of its targets was compiled in the
  app builds of 2026-12-23.
- The app shows no acknowledgements screen yet. The licence texts above are in the source tree,
  not in the built app.
