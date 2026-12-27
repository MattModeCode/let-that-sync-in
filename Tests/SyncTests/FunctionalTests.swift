import XCTest

@testable import Sync

final class FunctionalTests: XCTestCase {
  // macOS can exclude the system temporary directory from FSEvents history.
  private let base = URL.currentDirectory().resolvingSymlinksInPath().appending(
    path: UUID().uuidString)
  private var source: URL { base.appending(path: "Source") }
  private var root: URL { base.appending(path: "Drive") }

  override func setUpWithError() throws {
    try fm.createDirectory(at: source, withIntermediateDirectories: true)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
  }

  override func tearDownWithError() throws { try fm.removeItem(at: base) }

  func testInvalidEventCursorsRequestFullScan() throws {
    for cursor in [UInt64(0), UInt64.max] {
      let scan = expectation(description: "Request full scan")
      scan.assertForOverFulfill = false
      let watcher = try Changes(url: source, since: cursor) { _, token, rescan in
        if rescan && token <= Changes.current { scan.fulfill() }
      }
      withExtendedLifetime(watcher) { wait(for: [scan], timeout: 5) }
    }
  }

  func testEventsReplayEditsMadeWhileOffline() throws {
    let cursor = Changes.current
    let file = source.appending(path: "offline.txt")
    try Data("offline".utf8).write(to: file)
    let replay = expectation(description: "Replay file event or request full scan")
    replay.assertForOverFulfill = false
    let watcher = try Changes(url: source, since: cursor) { paths, token, rescan in
      if rescan || (paths.contains(file.path) && token > cursor) { replay.fulfill() }
    }
    withExtendedLifetime(watcher) { wait(for: [replay], timeout: 10) }
  }
}

extension FunctionalTests {
  func testMultipleVersionsKeepOriginalPathsAndVerifiedHashes() throws {
    let relative = "Nested/été \"01\".txt"
    let file = source.appending(path: "original")
    let target = root.appending(path: relative)
    let versions = ["one", "two", "three"].map { Data($0.utf8) }
    var hashes = [String]()
    for version in versions {
      try version.write(to: file)
      let hash = try Transfer.copy(file, to: target, root: root)
      XCTAssertTrue(try Transfer.matches(file, target, hash: hash))
      hashes.append(hash)
    }
    XCTAssertEqual(try Data(contentsOf: target), versions.last)
    let state = root.appending(path: ".LetThatSyncIn")
    let history = try fm.contentsOfDirectory(
      at: state.appending(path: "History"), includingPropertiesForKeys: nil)
    let retained = try history.map { try Data(contentsOf: $0.appending(path: relative)) }
    XCTAssertEqual(Set(retained), Set(versions.dropLast()))
    let manifest = try Data(contentsOf: state.appending(path: "Manifest.ndjson"))
    let entries = try manifest.split(separator: 10).map {
      try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any])
    }
    XCTAssertEqual(entries.map { $0["sha256"] as? String }, hashes)
    XCTAssertTrue(entries.allSatisfy { $0["path"] as? String == relative })
  }
}

extension FunctionalTests {
  func testLiveFileEventsIncludeRenameAndRemoval() throws {
    let file = source.appending(path: "clip")
    let renamed = source.appending(path: "renamed")
    try Data("clip".utf8).write(to: file)
    let oldPath = expectation(description: "Old path invalidated")
    let newPath = expectation(description: "New path discovered")
    oldPath.assertForOverFulfill = false
    newPath.assertForOverFulfill = false
    let watcher = try Changes(url: source, since: Changes.current) { paths, _, _ in
      if paths.contains(file.path) { oldPath.fulfill() }
      if paths.contains(renamed.path) { newPath.fulfill() }
    }
    try fm.moveItem(at: file, to: renamed)
    withExtendedLifetime(watcher) { wait(for: [oldPath, newPath], timeout: 10) }
    let removed = expectation(description: "Deletion delivered")
    removed.assertForOverFulfill = false
    let deletionWatcher = try Changes(url: source, since: Changes.current) { paths, _, _ in
      if paths.contains(renamed.path) { removed.fulfill() }
    }
    try fm.removeItem(at: renamed)
    withExtendedLifetime(deletionWatcher) { wait(for: [removed], timeout: 10) }
  }
}

#if DEBUG
  extension FunctionalTests {
    private func worker(encrypted: Bool = true) throws -> Work {
      let volume = try Volume.fixture(root: root, encrypted: encrypted)
      let marker = UUID().uuidString
      try Data(marker.utf8).write(to: root.appending(path: ".LetThatSyncIn-ID"))
      let drive = Drive(id: volume.id, name: "Test", marker: marker)
      let route = Route(drive: volume.id, source: source.path, target: "Copy")
      return Work(
        route: route, drive: drive, volume: volume,
        db: try Catalog(base.appending(path: "index.sqlite"))
      ) { _, _ in }
    }

    func testFullScanThenSelectiveReplayAndDeletion() async throws {
      let work = try worker()
      let a = source.appending(path: "a")
      let b = source.appending(path: "ab")
      let copy = root.appending(path: "Copy/a")
      try Data("one".utf8).write(to: a)
      try Data("two".utf8).write(to: b)
      try await work.run(nil)
      let initial = try work.db.rows("ORDER BY path")
      XCTAssertEqual(initial.map(\.status), ["Verified", "Verified"])
      try await work.run(nil)
      XCTAssertEqual(try work.db.rows("ORDER BY path"), initial)
      try Data("changed".utf8).write(to: a)
      try Data("later".utf8).write(to: b)
      try await work.run([a.path, a.path])
      XCTAssertEqual(try Data(contentsOf: copy), Data("changed".utf8))
      XCTAssertEqual(try Data(contentsOf: root.appending(path: "Copy/ab")), Data("two".utf8))
      try fm.removeItem(at: a)
      try await work.run([a.path])
      XCTAssertEqual(try work.db.rows("ORDER BY path").map(\.status), ["Archived", "Verified"])
      XCTAssertEqual(try Data(contentsOf: copy), Data("changed".utf8))
      try await work.run(nil)
      XCTAssertEqual(try Data(contentsOf: root.appending(path: "Copy/ab")), Data("later".utf8))
    }

    private func files(_ folder: URL) throws -> Set<String> {
      Set(
        try fm.subpathsOfDirectory(atPath: folder.path).filter {
          var directory: ObjCBool = false
          return fm.fileExists(atPath: folder.appending(path: $0).path, isDirectory: &directory)
            && !directory.boolValue
        })
    }

    /// 0.2.1 and earlier copied one file from each subfolder and called the folder complete.
    func testEveryFileInEverySubfolderIsCopied() async throws {
      let work = try worker(encrypted: false)
      for folder in ["", "Trip/Photos", "Trip/Photos/Raw", "Trip/.ssh", "Event/Day 1"] {
        let url = source.appending(path: folder)
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        for i in 0..<9 { try Data("\(folder) \(i)".utf8).write(to: url.appending(path: "\(i)")) }
      }
      let expected = try files(source).filter { !$0.contains(".ssh") }
      XCTAssertEqual(mkfifo(source.appending(path: "Trip/pipe").path, 0o600), 0)
      XCTAssertEqual(expected.count, 36)
      do {
        try await work.run(nil)
        XCTFail("Expected the protected folder to be reported")
      } catch is Problem {}
      XCTAssertEqual(try files(root.appending(path: "Copy")), expected)
      XCTAssertEqual(Set(try work.db.rows().map(\.path)), expected)
      XCTAssertTrue(try work.db.rows().allSatisfy { $0.status == "Verified" })
    }

    /// Free up storage relies on this pass to notice copies that vanished from the drive.
    func testCheckWithoutCopyingFindsFilesMissingFromTheDrive() async throws {
      let work = try worker()
      let folder = source.appending(path: "Trip")
      try fm.createDirectory(at: folder, withIntermediateDirectories: false)
      for i in 0..<4 { try Data("\(i)".utf8).write(to: folder.appending(path: "\(i)")) }
      try await work.run(nil)
      let copy = root.appending(path: "Copy/Trip/2")
      try fm.removeItem(at: copy)
      var complete: Bool?
      let left = try await work.run(nil, copying: false) { complete = $0 }
      XCTAssertEqual(left, 1)
      XCTAssertEqual(complete, true)
      XCTAssertFalse(fm.fileExists(atPath: copy.path))
      XCTAssertEqual(
        try work.db.rows("ORDER BY path").map(\.status),
        ["Verified", "Verified", "Pending", "Verified"])
      try await work.run(nil)
      XCTAssertEqual(try Data(contentsOf: copy), Data("2".utf8))
    }

    func testPauseStopsMidCopyAndResumes() async throws {
      let base = try worker()
      for i in 0..<6 {
        try Data(repeating: UInt8(i), count: 24 << 20).write(to: source.appending(path: "\(i)"))
      }
      let started = expectation(description: "Copying")
      started.assertForOverFulfill = false
      let work = Work(route: base.route, drive: base.drive, volume: base.volume, db: base.db) {
        phase, _ in
        if phase == "Copying" { started.fulfill() }
      }
      let job = Task { try await work.run(nil) }
      await fulfillment(of: [started], timeout: 10)
      job.cancel()
      do {
        _ = try await job.value
        XCTFail("Expected the sync to stop")
      } catch is CancellationError {}
      let paused = Set(try work.db.rows().map(\.status))
      XCTAssertTrue(paused.contains("Pending"))
      XCTAssertTrue(paused.isSubset(of: ["Pending", "Verified"]))
      try await work.run(nil)
      XCTAssertEqual(try work.db.rows().map(\.status), Array(repeating: "Verified", count: 6))
      for i in 0..<6 {
        XCTAssertTrue(
          fm.contentsEqual(
            atPath: source.appending(path: "\(i)").path,
            andPath: root.appending(path: "Copy/\(i)").path))
      }
    }

    func testRejectReplacedDriveMarkerBeforeCopy() async throws {
      let work = try worker()
      XCTAssertTrue(work.valid)
      try Data(UUID().uuidString.utf8).write(to: root.appending(path: ".LetThatSyncIn-ID"))
      try Data("abc".utf8).write(to: source.appending(path: "a"))
      XCTAssertFalse(work.valid)
      do {
        try await work.run(nil)
        XCTFail("Expected drive identity failure")
      } catch is Problem {}
      XCTAssertTrue(try work.db.rows().isEmpty)
      XCTAssertFalse(fm.fileExists(atPath: root.appending(path: "Copy").path))
    }
  }
#endif

#if DEBUG
  extension FunctionalTests {
    func testDiscoveryRejectsEveryDuplicateIdentity() throws {
      let duplicate = try Volume.fixture(root: root, encrypted: false)
      let distinct = try Volume.fixture(root: source, encrypted: true)
      XCTAssertEqual(Volume.unambiguous([duplicate, distinct, duplicate]).map(\.id), [distinct.id])
    }

    func testUnencryptedWorkerSkipsProtectedDescendants() async throws {
      let work = try worker(encrypted: false)
      let folder = source.appending(path: ".ssh")
      try fm.createDirectory(at: folder, withIntermediateDirectories: false)
      try Data("fixture".utf8).write(to: folder.appending(path: "private"))
      try Data("regular".utf8).write(to: source.appending(path: "plain"))
      do {
        try await work.run(nil)
        XCTFail("Expected protected path warning")
      } catch let error as Problem {
        XCTAssertTrue(error.localizedDescription.contains("Encryption required"))
      }
      XCTAssertEqual(try work.db.rows().map(\.path), ["plain"])
      XCTAssertFalse(fm.fileExists(atPath: root.appending(path: "Copy/.ssh").path))
      XCTAssertEqual(try Data(contentsOf: root.appending(path: "Copy/plain")), Data("regular".utf8))
    }
  }
#endif
