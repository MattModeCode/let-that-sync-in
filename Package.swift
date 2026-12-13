// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "LetThatSyncIn", platforms: [.macOS(.v15)],
  targets: [
    .executableTarget(name: "Sync", linkerSettings: [.linkedLibrary("sqlite3")]),
    .testTarget(name: "SyncTests", dependencies: ["Sync"]),
  ], swiftLanguageModes: [.v5])
