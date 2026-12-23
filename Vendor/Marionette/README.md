# Vendored: Marionette's AppleScreenSharing package

Source code copied from a third-party project so that MiniBeach can build it as local Swift
packages. MiniBeach does not own this code. Do not edit files under `Packages/`; the only local
changes are the four manifest edits listed under "Local modifications".

| | |
|---|---|
| Upstream | https://github.com/TuringSoftware/Marionette |
| Pinned commit | `854290c3f68b9f6e46e73fc097eb10842d10f0ac` |
| Tag at that commit | `v1.0.1-1` |
| Date vendored | 2026-12-23 |
| libsrtp revision | `448c27f9d976330f42f000000d6a0719b63dd073` (cisco/libsrtp tag `v2.8.2`) |

## What was taken

Four package directories, kept side by side because their manifests refer to each other with
`../<name>` paths, plus two files from the upstream repository root.

| Path here | Upstream path | Contents |
|---|---|---|
| `Packages/AppleScreenSharing/` | `Packages/AppleScreenSharing/` | Targets `AppleScreenSharing`, `ARDProtocol`, `ARDCrypto`. 37 Swift sources, 2 string catalogs, `Package.swift`, `Package.resolved`. |
| `Packages/RemoteDesktopCore/` | `Packages/RemoteDesktopCore/` | Targets `RemoteDesktopCore`, `RemoteDesktopSimulated`, `RemoteDesktopConformance`. 19 Swift sources, 2 string catalogs, `Package.swift`. |
| `Packages/RemoteDesktopDecode/` | `Packages/RemoteDesktopDecode/` | Target `RemoteDesktopDecode`. 4 Swift sources, `Package.swift`. |
| `Packages/SwiftSRTP/` | `Packages/SwiftSRTP/` | Targets `SwiftSRTP`, `CLibSRTP`. 1 Swift source, 2 C headers, `Package.swift`, and the libsrtp subset below. |
| `LICENSE-APACHE` | `LICENSE-APACHE` | Unchanged. |
| `NOTICE` | `NOTICE` | Unchanged. |

This is the complete dependency graph of the `AppleScreenSharing` library product, read from the
manifests at the pinned commit:

```
AppleScreenSharing (package)
├── RemoteDesktopCore      path ../RemoteDesktopCore      (no dependencies)
├── RemoteDesktopDecode    path ../RemoteDesktopDecode    (no dependencies)
├── SwiftSRTP              path ../SwiftSRTP              (C target CLibSRTP compiles libsrtp)
└── BigInt                 https://github.com/attaswift/BigInt.git, from 5.7.0 (remote, not vendored)
```

The app links the products `AppleScreenSharing` and `RemoteDesktopCore`. The targets
`RemoteDesktopSimulated` and `RemoteDesktopConformance` are part of the `RemoteDesktopCore`
package directory and are on disk here, but no product that the app links depends on them, and the
build does not compile them.

### libsrtp

Upstream, `Packages/SwiftSRTP/Sources/CLibSRTP/libsrtp` is a git submodule of
https://github.com/cisco/libsrtp. The gitlink at the pinned Marionette commit is
`448c27f9d976330f42f000000d6a0719b63dd073`, which is what the tag `v2.8.2` points to. Here it is a
plain directory holding only the files that `Packages/SwiftSRTP/Package.swift` compiles or that
those files include, all unmodified:

- the 18 C sources named in the manifest's `sources:` list (`srtp/srtp.c` and 17 files under
  `crypto/cipher`, `crypto/hash`, `crypto/kernel`, `crypto/math`, `crypto/replay`);
- `crypto/cipher/cipher_test_cases.h` and `crypto/hash/auth_test_cases.h`, included by the two
  `*_test_cases.c` sources (these are libsrtp's built-in self-test vectors, not a test suite);
- all 21 headers in `crypto/include/` and the 3 headers in `include/` (`srtp.h`, `srtp_priv.h`,
  `stream_list_priv.h`);
- `LICENSE` and `README.md`.

libsrtp's `test/`, `fuzzer/`, `doc/`, `cmake/`, its autoconf, CMake and Meson files, and the
OpenSSL, NSS and mbedTLS variants of its ciphers were not copied. The build configuration header
is upstream Marionette's own `Sources/CLibSRTP/config/config.h` (internal AES-ICM and HMAC-SHA1
only).

## What was deliberately not taken

| Upstream path | Why not |
|---|---|
| `Packages/SwiftVNCClient/` (with the LibVNCServer submodule) | GPL. It is the reason the upstream app as a whole is GPL-3.0-or-later. Not in the dependency graph of `AppleScreenSharing`. |
| `Packages/MarionetteKit/` | Depends on `SwiftVNCClient`, so it can only be used under the GPL. Not needed. |
| `Packages/RemoteDesktopTransport/`, `Packages/SwiftSSH2/` (libssh2 submodule), `Packages/COpenSSL/`, `ThirdParty/openssl` | SSH tunnelling and its OpenSSL and libssh2 builds. `AppleScreenSharing` uses `RemoteDesktopTransport` only in its tests. `COpenSSL` needs an `OpenSSL.xcframework` that is built by an upstream script and is not in the repository. The vendored packages therefore contain no concrete network transport; the app has to provide one through `RemoteDesktopCore`'s `TransportProvider`. |
| `Packages/RemoteDesktopInteraction/`, `Packages/RemoteDesktopMedia/` | Not in the dependency graph. One exception outside this directory: the app's own `MiniBeach/Engine/MarionetteInput.swift` reproduces the US-layout key table of `RemoteDesktopInteraction/KeyTranslator.swift` and adapts its key and shortcut rules. That file says so, and it is listed in `THIRD-PARTY-NOTICES.md`. |
| Every `Tests/` directory of the four vendored packages | Not needed to build the library. The upstream fixtures are sessions captured on the upstream authors' machines. |
| `App/`, `Tools/`, `Scripts/`, `Docs/`, `.github/`, `.agents/`, `.claude/`, `AGENTS.md`, `CLAUDE.md`, `CONTRIBUTING.md`, `project.yml`, `.env.example`, `.gitmodules`, `.gitignore`, root `README.md`, root `LICENSE` | The upstream app, tooling, CI configuration, agent instruction files and documentation. The root `LICENSE` is the GPL-3.0 text, which does not apply to the directories taken (see "Licences"). |

## Local modifications

Four files differ from the pinned commit. Each carries a comment near its top that says it was
changed by MiniBeach and why. No other file was changed; no source file was changed.

| File | Change |
|---|---|
| `Packages/AppleScreenSharing/Package.swift` | Removed the package dependency `.package(path: "../RemoteDesktopTransport")`, the target `ARDTestSupport` (its sources are in `Tests/`), and the test targets `ARDProtocolTests`, `ARDCryptoTests` and `AppleScreenSharingTests`. Added a 4-line comment. Products, library targets, their dependencies, settings and flags are untouched. |
| `Packages/RemoteDesktopCore/Package.swift` | Removed the test target `RemoteDesktopCoreTests`. Added a 3-line comment. |
| `Packages/RemoteDesktopDecode/Package.swift` | Removed the test target `RemoteDesktopDecodeTests`. Added a 4-line comment. |
| `Packages/SwiftSRTP/Package.swift` | Removed the test target `SwiftSRTPTests`. Added a 5-line comment. |

Structural differences that are not file edits:

- The four `Tests/` directories are absent.
- `Packages/SwiftSRTP/Sources/CLibSRTP/libsrtp/` is a subset of the libsrtp tree copied in as
  files, not a submodule (see "libsrtp").

`Packages/AppleScreenSharing/Package.resolved` is the upstream file, unchanged. Xcode ignores it;
the pins that apply to MiniBeach are in
`MiniBeach.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved`.

## Licences

The upstream repository's root `LICENSE` file is the GNU General Public License, version 3. The
directories vendored here are not under it. The upstream `README.md` at the pinned commit says, in
its "Licence" section:

> Marionette as a whole is licensed under the [GNU General Public License, version 3 or later](LICENSE),
> because it links LibVNCClient (GPL-2.0-or-later). Source that contains no GPL code, which includes
> every package under `Packages/` except `SwiftVNCClient`, is licensed under the
> [Apache License 2.0](LICENSE-APACHE). Each source file states its licence in an SPDX header.
> Third-party work is listed in [NOTICE](NOTICE).

Header audit of this directory on 2026-12-23, done by script over every file under `Packages/`:

- All 65 Swift files (61 sources and 4 manifests) and the 2 C headers written by upstream
  (`CLibSRTP/config/config.h`, `CLibSRTP/include/CLibSRTP.h`) start with
  `Copyright © 2026 Turing Software, LLC` and `SPDX-License-Identifier: Apache-2.0`. None has a
  different or a second SPDX identifier, and none mentions the GPL.
- All 44 libsrtp C files (18 `.c`, 26 `.h`) carry the libsrtp BSD 3-Clause text with a Cisco
  Systems copyright line; `include/stream_list_priv.h` adds a Dolby Laboratories copyright line
  under the same text.
- The 4 `Localizable.xcstrings` catalogs and `Packages/AppleScreenSharing/Package.resolved` are
  JSON and have no header. They belong to the Apache-2.0 packages they sit in.

| Part | Licence | Copyright | Full text |
|---|---|---|---|
| `Packages/AppleScreenSharing`, `RemoteDesktopCore`, `RemoteDesktopDecode`, `SwiftSRTP` (except `libsrtp/`) | Apache-2.0 | © 2026 Turing Software, LLC | `LICENSE-APACHE`; attributions in `NOTICE` |
| `Packages/SwiftSRTP/Sources/CLibSRTP/libsrtp/` | BSD-3-Clause | © 2001–2017 Cisco Systems, Inc. (and © 2022 Dolby Laboratories, Inc. for one header) | `LICENSES/libsrtp-LICENSE.txt`, also `libsrtp/LICENSE` |
| Portions adapted from rootshell-vnc | MIT | © 2026 Rootshell LLC, Kit Knox | `LICENSES/rootshell-vnc-LICENSE.txt` |
| Portions that follow remotex | MIT | © 2026 Andrew Chen | `LICENSES/remotex-LICENSE.txt` |
| BigInt (remote dependency, not vendored) | MIT | © 2016–2017 Károly Lőrentey | `LICENSES/BigInt-LICENSE.md` |

### MIT-derived portions

Upstream's `NOTICE` attributes parts of these packages to two MIT-licensed projects, and the files
concerned say so in a comment, but upstream does not ship the MIT permission text. The MIT licence
requires that text to accompany copies, so MiniBeach adds it in `LICENSES/`. The files under
`Packages/` that carry such an attribution are:

- rootshell-vnc: `AppleScreenSharing/Sources/ARDProtocol/ReceiveBandwidthEstimator.swift` (a port),
  `Curtain.swift`, `ReorderBuffer.swift`, `RTP.swift` (`MediaControlInfo`), and
  `RemoteDesktopDecode/Sources/RemoteDesktopDecode/DecodeStallDetector.swift`.
- remotex: `AppleScreenSharing/Sources/ARDProtocol/AdaptiveTiles.swift`, `MediaNegotiation.swift`
  and `RTP.swift`.

`NOTICE` also lists libssh2, OpenSSL and LibVNCServer, and some rootshell-vnc-derived parts (the
SOCKS5 connect path, the SSH tunnel window, clipboard type mapping, audio jitter-buffer timing,
the estimator's test vectors) that live in upstream packages or tests which are not vendored
here. The file is kept whole and unchanged.

### Where the added licence texts came from

| File | Source | Revision |
|---|---|---|
| `LICENSES/rootshell-vnc-LICENSE.txt` | `LICENSE` in https://github.com/kitknox/rootshell-vnc | tag `v0.1.61`, commit `c05a8abdd1758eb1f6cc9620a22ae4811d2de9a4`. Identical at the default branch head on 2026-12-23, commit `c1ee708b713276442f88edeacf84f5c97ed68f80`. |
| `LICENSES/remotex-LICENSE.txt` | `LICENSE` in https://github.com/andrewtheguy/remotex | default branch head on 2026-12-23, commit `15280874c2c666db3c1b81e2e9a108cc50a2816c` |
| `LICENSES/BigInt-LICENSE.md` | `LICENSE.md` in https://github.com/attaswift/BigInt | tag `v5.7.0`, commit `e07e00fa1fd435143a2dcf8b7eec9a7710b2fdfe` |
| `LICENSES/libsrtp-LICENSE.txt` | `LICENSE` in https://github.com/cisco/libsrtp | tag `v2.8.2`, commit `448c27f9d976330f42f000000d6a0719b63dd073` |

Upstream does not record which revisions of rootshell-vnc and remotex it worked from. The MIT text
is the same in every revision checked; only the revision the copy was fetched from is recorded.

## How it is built

`MiniBeach.xcodeproj` refers to `Packages/AppleScreenSharing` and `Packages/RemoteDesktopCore` as
local packages. They have to be local path packages: `ARDProtocol` and `ARDCrypto` set
`unsafeFlags(["-O"])`, which SwiftPM refuses in a package fetched by URL. BigInt is fetched by
SwiftPM and pinned in the project's `Package.resolved`.

## How to re-vendor

1. Choose the new upstream commit. Read the upstream `README.md` licence section, `NOTICE` and the
   four manifests again: the dependency graph or the licence statement may have changed.
2. From a clone of upstream at that commit, export the tracked files (this leaves out `.git`,
   build output and submodule contents):

   ```sh
   git archive <commit> Packages/AppleScreenSharing Packages/RemoteDesktopCore \
       Packages/RemoteDesktopDecode Packages/SwiftSRTP LICENSE-APACHE NOTICE | tar -x -C <scratch>
   ```

3. Read the libsrtp revision from the gitlink and fetch exactly that commit:

   ```sh
   git ls-tree <commit> Packages/SwiftSRTP/Sources/CLibSRTP/libsrtp
   git init libsrtp && cd libsrtp
   git remote add origin https://github.com/cisco/libsrtp.git
   git fetch --depth 1 origin <libsrtp commit> && git checkout FETCH_HEAD
   ```

   Copy the files named in the `sources:` list of `Packages/SwiftSRTP/Package.swift`, every header
   they include from `include/`, `crypto/include/` and their own directories, and `LICENSE` and
   `README.md`.
4. Delete the four `Tests/` directories. Replace `Vendor/Marionette/Packages/` with the result and
   replace `LICENSE-APACHE` and `NOTICE`.
5. Reapply the four manifest edits listed under "Local modifications", each with its comment.
6. Run the header audit again: every Swift file must carry `SPDX-License-Identifier: Apache-2.0`.
   Stop if any file is GPL or has no clear licence.
7. Check `LICENSES/` against the new `NOTICE` and update this file: commit, tag, date, libsrtp
   revision, file counts.
8. Build the app and run the unit tests.
