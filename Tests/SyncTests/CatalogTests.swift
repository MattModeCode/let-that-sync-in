import XCTest

@testable import Sync

final class CatalogTests: XCTestCase {
  func testPersistence() throws {
    let folder = fm.temporaryDirectory.appending(path: UUID().uuidString)
    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: folder) }
    let path = folder.appending(path: "test.sqlite")
    let e = Entry(
      route: "one", path: "it’s 'quoted'", dest: "test", stamp: "s", hash: "h", bytes: 232,
      date: Date(), status: "Verified")
    try Catalog(path).put(e)
    let db = try Catalog(path)
    XCTAssertEqual(try db.rows("WHERE path=?", [e.path]).first?.bytes, 232)
    XCTAssertEqual(try db.rows("WHERE route=?", ["two"]).count, 0)
  }
  func testBoundaries() throws {
    let root = URL(fileURLWithPath: "/Volumes/Drive")
    XCTAssertThrowsError(try relative(URL(fileURLWithPath: "/Volumes/Drive fake/file"), root))
    XCTAssertThrowsError(try relative(root.appending(path: ".LetThatSyncIn/History"), root))
    XCTAssertTrue(overlaps("Examples", "examples/2026"))
    XCTAssertFalse(overlaps("Examples", "Examples2"))
  }
  func testDisposableTrash() throws {
    guard let mount = ProcessInfo.processInfo.environment["SYNC_FIXTURE_VOLUME"],
      mount.hasPrefix("/Volumes/LTSFixture.")
    else { throw XCTSkip("Requires disposable disk image") }
    let root = URL(fileURLWithPath: mount)
    let source = fm.temporaryDirectory.appending(path: "LTSFixture-" + UUID().uuidString)
    let dest = root.appending(path: source.lastPathComponent)
    let data = Data("disposable test file".utf8)
    try data.write(to: source, options: .withoutOverwriting)
    defer { try? fm.removeItem(at: source) }
    let hash = try Transfer.copy(source, to: dest, root: root)
    XCTAssertThrowsError(
      try Transfer.remove(source, backups: [dest], hash: hash, permanently: false, valid: { false })
    )
    try Data("corruption".utf8).write(to: dest)
    XCTAssertThrowsError(
      try Transfer.remove(source, backups: [dest], hash: hash, permanently: false))
    XCTAssertEqual(try Data(contentsOf: source), data)
    _ = try Transfer.copy(source, to: dest, root: root)
    try Transfer.remove(source, backups: [dest], hash: hash, permanently: false)
    XCTAssertFalse(fm.fileExists(atPath: source.path))
    XCTAssertEqual(try Data(contentsOf: dest), data)
  }
}

extension CatalogTests {
  func testPhotosAndSensitiveDescendants() {
    XCTAssertTrue(isPhotosPath("/Pictures/Family.photoslibrary/originals/00/img.jpg"))
    XCTAssertTrue(requiresProtection("/home/Library/Keychains/login.keychain-db"))
    XCTAssertTrue(requiresProtection("/home/.ssh/id_ed25519"))
    XCTAssertFalse(requiresProtection("/home/Movies/holiday.mp4"))
    let library = URL(fileURLWithPath: "/Pictures/Test.photoslibrary")
    XCTAssertTrue(PhotoEngine.belongs(library.appending(path: "originals/example"), to: library))
    XCTAssertFalse(
      PhotoEngine.belongs(
        URL(fileURLWithPath: library.path + " copy/originals/example"), to: library))
  }
}

extension CatalogTests {
  func testPhotoRemovalRequiresIntactArchiveAndStableLibrary() async throws {
    let archive = fm.temporaryDirectory.appending(path: UUID().uuidString)
    try fm.createDirectory(at: archive, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: archive) }
    let resource = archive.appending(path: "original")
    let source = archive.appending(path: "dummy-local-photo")
    try Data("abc".utf8).write(to: source)
    let hashes = ["original": "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"]
    func remove(_ online: Bool, _ unchanged: Bool) async throws {
      try await PhotoEngine.finishRemoval(
        archive: archive, hashes: hashes, active: { online }, unchanged: { unchanged }
      ) {
        try fm.removeItem(at: source)
      }
    }
    try Data("broken".utf8).write(to: resource)
    do {
      try await remove(true, true)
      XCTFail()
    } catch {}
    try Data("abc".utf8).write(to: resource)
    do {
      try await remove(false, true)
      XCTFail()
    } catch {}
    do {
      try await remove(true, false)
      XCTFail()
    } catch {}
    XCTAssertTrue(fm.fileExists(atPath: source.path))
    try await remove(true, true)
    XCTAssertFalse(fm.fileExists(atPath: source.path))
    XCTAssertEqual(try Data(contentsOf: resource), Data("abc".utf8))
  }
}
extension CatalogTests {
  func testEditedExportCannotReuseVerification() throws {
    let folder = fm.temporaryDirectory.appending(path: UUID().uuidString)
    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: folder) }
    let file = folder.appending(path: "clip.mp4")
    try Data("abc".utf8).write(to: file)
    let hash = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    let stamp = try fingerprint(file)
    XCTAssertTrue(try PhotoEngine.intact(file, in: folder, stamp: stamp, hash: hash))
    try Data().write(to: file)
    XCTAssertFalse(try PhotoEngine.intact(file, in: folder, stamp: stamp, hash: hash))
  }
}

extension CatalogTests {
  func testParallelMapStopsWithItsTask() async {
    let started = expectation(description: "Started")
    started.assertForOverFulfill = false
    let job = Task.detached {
      parallelMap(Array(0..<5000), skip: false) { _ in
        started.fulfill()
        usleep(5000)
        return true
      }
    }
    await fulfillment(of: [started], timeout: 10)
    job.cancel()
    let result = await job.value
    XCTAssertEqual(result.count, 5000)
    XCTAssertLessThan(result.filter { $0 }.count, 1000)
  }

  func testPrivateByDefault() throws {
    let initial = Settings()
    XCTAssertTrue(initial.drives.isEmpty)
    XCTAssertTrue(initial.routes.isEmpty)
    let home = fm.homeDirectoryForCurrentUser.path
    XCTAssertEqual(displayPath(home + "/Documents/Projects"), "~/Documents/Projects")
    XCTAssertEqual(displayPath(home + "-other"), home + "-other")
    XCTAssertFalse(
      String(decoding: try JSONEncoder().encode(initial), as: UTF8.self).contains(home))
  }
}
