// swift-tools-version: 6.2
// Copyright © 2026 Turing Software, LLC
// SPDX-License-Identifier: Apache-2.0
//
// Modified by MiniBeach on 2026-12-23 (Apache-2.0 section 4b): removed the RemoteDesktopCoreTests
// test target, because the Tests directory is not vendored. Nothing else in this file was changed.

import PackageDescription

let package = Package(
    name: "RemoteDesktopCore",
    defaultLocalization: "en",
    platforms: [.iOS(.v26), .macOS(.v26), .visionOS(.v26)],
    products: [
        .library(name: "RemoteDesktopCore", targets: ["RemoteDesktopCore"]),
        .library(name: "RemoteDesktopSimulated", targets: ["RemoteDesktopSimulated"]),
        .library(name: "RemoteDesktopConformance", targets: ["RemoteDesktopConformance"]),
    ],
    targets: [
        .target(name: "RemoteDesktopCore", resources: [.process("Resources")]),
        .target(name: "RemoteDesktopSimulated", dependencies: ["RemoteDesktopCore"], resources: [.process("Resources")]),
        .target(name: "RemoteDesktopConformance", dependencies: ["RemoteDesktopCore"]),
    ],
    swiftLanguageModes: [.v6]
)
