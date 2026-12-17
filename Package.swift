// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "NoteSticks",
    platforms: [.macOS(.v13)],
    targets: [
        // Storage only: no AppKit, so it is testable on its own.
        .target(name: "NoteSticksCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "NoteSticks", dependencies: ["NoteSticksCore"]),
        .testTarget(name: "NoteSticksCoreTests", dependencies: ["NoteSticksCore"]),
    ]
)
