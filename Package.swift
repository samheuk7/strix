// swift-tools-version: 6.0
//
// Test-only package. The app itself is still built by build.sh (swiftc, no SwiftPM).
// This manifest compiles the game-free subtitle core straight from Sources/App so it can be
// unit-tested with `swift test`, without UI, mpv, whisper or any other runtime dependency.
//
// To put another file under test, add it to `coreSources` below. It must only depend on
// Foundation/Apple frameworks and on files already listed here.

import Foundation
import PackageDescription

let coreSources = [
    "Localization.swift",
    "MediaExtensions.swift",
    "SoundTags.swift",
    "LiveSubtitle.swift",
    "Subtitles.swift",
    "SubtitleText.swift",
    "SubtitleDraft.swift",
    "SubtitleEditing.swift",
    "CutTimeline.swift",
    "AppRelease.swift",
    "Whisper/TranscriptTypes.swift",
    "Whisper/TranscriptPostProcessor.swift",
    "Whisper/TranscriptQuality.swift",
    "Database.swift",
    "LibraryBackup.swift",
    "LibraryIndex.swift",
    "TranscriptSearch.swift",
    "JobModels.swift",
    "FolderOps.swift",
    "PaneSize.swift",
    "InspectorLayout.swift",
    "ScreenTextPlacement.swift",
]

// The other app files share Sources/App but aren't part of this test target: list them as excluded
// so SwiftPM doesn't warn about "unhandled files". (If the folder can't be read, nothing is excluded: only the warning comes back.)
let appDirectory = Context.packageDirectory + "/Sources/App"
let notUnderTest = ((FileManager.default.enumerator(atPath: appDirectory)?.allObjects as? [String]) ?? [])
    .filter { [".swift", ".c", ".h"].contains(where: $0.hasSuffix) && !coreSources.contains($0) }

let package = Package(
    name: "StrixCore",
    platforms: [.macOS(.v15)],
    targets: [
        .target(
            name: "StrixCore",
            path: "Sources/App",
            exclude: notUnderTest,
            sources: coreSources,
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "StrixCoreTests",
            dependencies: ["StrixCore"],
            path: "Tests/StrixCoreTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
