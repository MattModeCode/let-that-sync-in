import XCTest

@testable import Sync

final class LibraryTests: XCTestCase {
  private func entry(
    _ route: String, _ path: String, _ status: String = "Verified", hash: String = "h"
  )
    -> Entry
  {
    Entry(
      route: route, path: path, dest: "Copy/" + path,
      stamp: "1:2:timespec(tv_sec: 1700000000, tv_nsec: 0):x|y", hash: hash, bytes: 10,
      date: Date(), status: status)
  }
  private let drives = [
    Drive(id: "one", name: "Seagate", marker: ""), Drive(id: "two", name: "T7", marker: ""),
  ]
  private func routes(_ source: String) -> [Route] {
    drives.map { Route(id: "r-" + $0.id, drive: $0.id, source: source, target: "Copy") }
  }

  func testLegacyStampsLoseTheDeviceNumberOnce() throws {
    let file = fm.temporaryDirectory.appending(path: UUID().uuidString + ".sqlite")
    defer { try? fm.removeItem(at: file) }
    var e = entry("r", "a")
    e.stamp = "167:11:22:t(a: 1):t(b: 2)|240:33:44:t(a: 3):t(b: 4)"
    do {
      let db = try Catalog(file)
      try db.put(e)
      try db.run("PRAGMA user_version=0")
    }
    for _ in 0..<2 {
      XCTAssertEqual(
        try Catalog(file).rows().first?.stamp, "11:22:t(a: 1):t(b: 2)|33:44:t(a: 3):t(b: 4)")
    }
  }

  @MainActor func testOnlyFilesOnEveryChosenDriveAreOffered() {
    let library = Library()
    let source = "/Users/example/Photos"
    let routes = routes(source)
    library.update(Settings(drives: drives, routes: routes), [])
    library.required = ["one", "two"]
    library.cleaning = true
    let rows = [
      entry("r-one", "2024/both.jpg"), entry("r-two", "2024/both.jpg"),
      entry("r-one", "2024/single.jpg"),
      entry("r-one", "2024/differs.jpg"), entry("r-two", "2024/differs.jpg", hash: "other"),
      entry("r-one", "2024/pending.jpg"), entry("r-two", "2024/pending.jpg", "Pending"),
      entry("r-one", "2024/gone.jpg", "Archived"), entry("r-two", "2024/gone.jpg", "Archived"),
      entry("r-one", "2024/.ssh/key"), entry("r-two", "2024/.ssh/key"),
    ]
    library.items = Library.build(rows, routes)
    let named = Dictionary(uniqueKeysWithValues: library.items.map { ($0.name, $0) })
    // Drives are offline here, so even a complete file is held back.
    XCTAssertEqual(library.blocker(named["both.jpg"]!), "T7 is disconnected")
    XCTAssertEqual(library.blocker(named["single.jpg"]!), "Not on T7")
    XCTAssertEqual(library.blocker(named["pending.jpg"]!), "Not on T7")
    XCTAssertEqual(library.blocker(named["key"]!), "Protected")
    XCTAssertFalse(named["gone.jpg"]!.onMac)
    XCTAssertEqual(named["both.jpg"]!.copies.count, 2)
    XCTAssertTrue(library.ready.isEmpty)
    XCTAssertEqual(named["both.jpg"]!.date.timeIntervalSince1970, 1_700_000_000)
  }

  #if DEBUG
    @MainActor func testBrowsingAndSelectingTwentyThousandFiles() throws {
      let root = fm.temporaryDirectory
      let volumes = try drives.map { _ in try Volume.fixture(root: root, encrypted: true) }
      let drives = zip(self.drives, volumes).map {
        Drive(id: $1.id, name: $0.name, marker: "")
      }
      let source = "/Users/example/Photos"
      let routes = zip(["r-one", "r-two"], drives).map {
        Route(id: $0, drive: $1.id, source: source, target: "Copy")
      }
      let library = Library()
      library.update(Settings(drives: drives, routes: routes), volumes)
      library.required = Set(drives.map(\.id))
      library.cleaning = true
      let rows = (0..<20_000).flatMap { i in
        ["r-one", "r-two"].map { entry($0, "\(2000 + i % 20)/\(i % 12)/IMG_\(i).HEIC") }
      }
      let start = Date()
      library.items = Library.build(rows, routes)
      library.folder = source
      // Catalogue rows alone are not enough. The drives must have been compared first.
      XCTAssertTrue(library.ready.isEmpty)
      XCTAssertEqual(library.blocker(library.items[0]), "Not checked yet")
      library.cover(["r-one": true], ["r-two": "Checking the drive"])
      XCTAssertTrue(library.ready.isEmpty)
      XCTAssertEqual(library.blocker(library.items[0]), "Checking the drive")
      library.cover(["r-one": true, "r-two": false], [:])
      XCTAssertEqual(library.ready.count, 20_000)
      XCTAssertFalse(library.folders.contains(where: \.complete))
      library.cover(["r-one": true, "r-two": true], [:])
      XCTAssertTrue(library.folders.allSatisfy(\.complete))
      XCTAssertEqual(library.folders.count, 20)
      XCTAssertEqual(library.folders.map(\.count).reduce(0, +), 20_000)
      library.selection = Set(library.ready)
      XCTAssertEqual(library.selection.count, 20_000)
      XCTAssertEqual(library.selectedBytes, 200_000)
      library.folder = source + "/2003"
      XCTAssertTrue(library.folders.allSatisfy { library.picked[$0.id] == $0.count })
      library.search = "img_19983"
      XCTAssertEqual(library.files.map(\.name), ["IMG_19983.HEIC"])
      print("20,000 files:", Date().timeIntervalSince(start), "seconds")
      // A disconnected drive withdraws everything that depends on it.
      library.update(Settings(drives: drives, routes: routes), [volumes[0]])
      XCTAssertTrue(library.selection.isEmpty)
    }
  #endif
}

final class MirrorTests: XCTestCase {
  func testInterruptedPhotosAttemptKeepsFinishedFiles() async throws {
    let base = URL.currentDirectory().resolvingSymlinksInPath().appending(path: UUID().uuidString)
    defer { try? fm.removeItem(at: base) }
    let library = base.appending(path: "Test.photoslibrary")
    let root = base.appending(path: "Drive")
    let target = root.appending(path: "generation/Library.photoslibrary")
    try fm.createDirectory(
      at: library.appending(path: "database"), withIntermediateDirectories: true)
    try fm.createDirectory(
      at: library.appending(path: "originals"), withIntermediateDirectories: true)
    try fm.createDirectory(at: target, withIntermediateDirectories: true)
    let database = library.appending(path: "database/Photos.sqlite")
    try Data("one".utf8).write(to: database)
    for i in 0..<40 {
      try Data("photo \(i)".utf8).write(to: library.appending(path: "originals/\(i).heic"))
    }
    func attempt() async throws -> (Int64, [String: PhotoEngine.Copy]) {
      let lock = NSLock()
      var copied: Int64 = 0
      let result = try await PhotoEngine.mirror(
        library, try PhotoEngine.inventory(library), to: target,
        seed: root.appending(path: "none"), root: root, width: 4, trusted: { _ in nil },
        valid: { true }
      ) { phase, n in
        if phase == "Copying" { lock.withLock { copied += n } }
      }
      return (copied, result)
    }
    let first = try await attempt()
    XCTAssertGreaterThan(first.0, 3)
    let repeated = try await attempt()
    XCTAssertEqual(repeated.0, 0)
    // What macOS does in the background: rewrite the database, drop one file, add another.
    try Data("two!".utf8).write(to: database)
    try fm.removeItem(at: library.appending(path: "originals/3.heic"))
    try fm.removeItem(at: library.appending(path: "originals/4.heic"))
    try Data("new".utf8).write(to: library.appending(path: "originals/new.heic"))
    let second = try await attempt()
    XCTAssertEqual(second.0, 7)
    XCTAssertEqual(
      Set(try PhotoEngine.inventory(target).keys), Set(try PhotoEngine.inventory(library).keys))
    XCTAssertEqual(
      try Data(contentsOf: target.appending(path: "database/Photos.sqlite")), Data("two!".utf8))
    // Damage on the drive is noticed and repaired from the Mac.
    try Data("broken!".utf8).write(to: target.appending(path: "originals/7.heic"))
    _ = try await attempt()
    XCTAssertEqual(
      try Data(contentsOf: target.appending(path: "originals/7.heic")), Data("photo 7".utf8))
  }
  func testCloningLeavesTheSourceStampAlone() throws {
    let file = URL.currentDirectory().appending(path: UUID().uuidString)
    let copy = URL.currentDirectory().appending(path: UUID().uuidString)
    defer { for u in [file, copy] { try? fm.removeItem(at: u) } }
    try Data("abc".utf8).write(to: file)
    let stamp = try fingerprint(file)
    XCTAssertEqual(clonefile(file.path, copy.path, UInt32(CLONE_NOFOLLOW)), 0)
    XCTAssertEqual(try fingerprint(file), stamp)
  }
}

#if DEBUG
  /// Needs two disposable disk images. Run fixture-test.sh.
  final class CleanupTests: XCTestCase {
    func testRemovalNeedsAMatchingCopyOnEveryChosenDrive() async throws {
      let mounts = (ProcessInfo.processInfo.environment["SYNC_FIXTURE_VOLUMES"] ?? "")
        .split(separator: ":").map(String.init)
      guard mounts.count == 2, mounts.allSatisfy({ $0.hasPrefix("/Volumes/LTSFixture.") }) else {
        throw XCTSkip("Requires disposable disk images")
      }
      let base = URL.currentDirectory().resolvingSymlinksInPath().appending(path: UUID().uuidString)
      try fm.createDirectory(at: base, withIntermediateDirectories: false)
      defer { try? fm.removeItem(at: base) }
      let db = try Catalog(fm.temporaryDirectory.appending(path: UUID().uuidString + ".sqlite"))
      for name in ["good", "damaged", "edited"] {
        try Data((name + " file").utf8).write(to: base.appending(path: name))
      }
      var targets = [(drive: Drive, volume: Volume)]()
      var routes = [String: Route]()
      for mount in mounts {
        let volume = try Volume.fixture(root: URL(fileURLWithPath: mount), encrypted: true)
        let marker = UUID().uuidString
        try Data(marker.utf8).write(to: volume.root.appending(path: ".LetThatSyncIn-ID"))
        let drive = Drive(id: volume.id, name: volume.name, marker: marker)
        let route = Route(drive: drive.id, source: base.path, target: "Copy")
        try await Work(route: route, drive: drive, volume: volume, db: db) { _, _ in }.run(nil)
        targets.append((drive, volume))
        routes[route.id] = route
      }
      var items = Dictionary(
        uniqueKeysWithValues: Library.build(try db.rows(), Array(routes.values)).map {
          ($0.name, $0)
        })
      XCTAssertEqual(items["good"]?.copies.count, 2)
      for target in targets { XCTAssertNoThrow(try Cleanup.flush(target.volume)) }
      func remove(_ name: String, valid: Bool = true) throws {
        try Cleanup.remove(
          items[name]!, targets: targets, routes: routes, permanently: true, valid: { valid })
      }
      func exists(_ name: String) -> Bool { fm.fileExists(atPath: base.appending(path: name).path) }

      XCTAssertThrowsError(try remove("good", valid: false))
      XCTAssertTrue(exists("good"))

      // Same size, date and catalogue stamp as before, but one drive's bytes are wrong.
      let copy = targets[1].volume.root.appending(path: "Copy/damaged")
      try Data("DAMAGED file".prefix(12).utf8).write(to: copy)
      XCTAssertThrowsError(try remove("damaged"))
      let i = try XCTUnwrap(
        items["damaged"]!.copies.firstIndex { routes[$0.route]!.drive == targets[1].drive.id })
      items["damaged"]!.copies[i].stamp =
        try fingerprint(base.appending(path: "damaged")) + "|" + fingerprint(copy)
      XCTAssertThrowsError(try remove("damaged"))
      XCTAssertTrue(exists("damaged"))

      try Data("edited later".utf8).write(to: base.appending(path: "edited"))
      XCTAssertThrowsError(try remove("edited"))
      XCTAssertTrue(exists("edited"))

      try remove("good")
      XCTAssertFalse(exists("good"))
      for target in targets {
        XCTAssertEqual(
          try Data(contentsOf: target.volume.root.appending(path: "Copy/good")),
          Data("good file".utf8))
      }
    }
  }

  /// Needs a disposable disk image. Run fixture-test.sh.
  final class EjectTests: XCTestCase {
    private func diskutil(_ arguments: String...) throws -> Int32 {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
      process.arguments = arguments
      try process.run()
      process.waitUntilExit()
      return process.terminationStatus
    }
    @MainActor private func wait(_ why: String, _ done: () -> Bool) async throws {
      for _ in 0..<150 where !done() { try await Task.sleep(for: .milliseconds(100)) }
      XCTAssertTrue(done(), why)
    }

    @MainActor func testReleasedDriveUnmountsWithoutForce() async throws {
      guard let mount = ProcessInfo.processInfo.environment["SYNC_FIXTURE_VOLUME"],
        mount.hasPrefix("/Volumes/LTSFixture.")
      else { throw XCTSkip("Requires a disposable disk image") }
      let base = URL.currentDirectory().resolvingSymlinksInPath().appending(path: UUID().uuidString)
      let source = base.appending(path: "Source")
      try fm.createDirectory(at: source, withIntermediateDirectories: true)
      defer { try? fm.removeItem(at: base) }
      for i in 0..<400 {
        try Data(repeating: UInt8(i % 251), count: 64 << 10).write(
          to: source.appending(path: "\(i)"))
      }
      let volume = try Volume.fixture(root: URL(fileURLWithPath: mount), encrypted: true)
      let marker = UUID().uuidString
      try Data(marker.utf8).write(to: volume.root.appending(path: ".LetThatSyncIn-ID"))
      let route = Route(drive: volume.id, source: source.path, target: "Eject")
      defer { UserDefaults.standard.removeObject(forKey: route.id) }
      let settings = Settings(
        drives: [Drive(id: volume.id, name: "Test", marker: marker)], routes: [route])
      try JSONEncoder().encode(settings).write(to: base.appending(path: "Settings.json"))

      let model = Model(folder: base)
      // Discovery ignores disk images, so hand the volume over until the job picks it up.
      try await wait("Sync starts") {
        model.volumes = [volume]
        model.pump()
        return model.meters[route.id] != nil
      }
      model.toggleEject()
      XCTAssertTrue(model.volumes.isEmpty)
      XCTAssertEqual(model.released.map(\.id), [volume.id])
      try await wait("Everything stops") { model.openers[volume.id] == [] }
      XCTAssertNil(model.meters[route.id])
      model.pump()
      XCTAssertNil(model.meters[route.id], "A released drive must not start syncing again")

      // Another program holding a file is named, and only until it lets go.
      model.toggleEject()
      XCTAssertTrue(model.released.isEmpty)
      let tail = Process()
      tail.executableURL = URL(fileURLWithPath: "/usr/bin/tail")
      tail.arguments = ["-f", volume.root.appending(path: ".LetThatSyncIn-ID").path]
      tail.standardOutput = FileHandle.nullDevice
      try tail.run()
      defer { if tail.isRunning { tail.terminate() } }
      try await wait("tail opens the file") { volume.openers().contains(tail.processIdentifier) }
      try await Task.sleep(for: .seconds(2))  // Let discovery finish before setting volumes.
      model.volumes = [volume]
      model.toggleEject()
      try await wait("The other program is named") { model.openers[volume.id] == ["tail"] }
      XCTAssertNotEqual(try diskutil("unmount", mount), 0)
      tail.terminate()
      try await wait("The drive is free") { model.openers[volume.id] == [] }

      XCTAssertEqual(try diskutil("unmount", mount), 0)
      defer { _ = try? diskutil("mount", volume.name) }
      model.refresh()
      XCTAssertTrue(model.released.isEmpty, "An ejected drive syncs normally when it returns")
    }
  }
#endif
