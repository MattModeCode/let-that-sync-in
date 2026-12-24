import XCTest

@testable import Sync

final class TransferTests: XCTestCase {
  private let fm = FileManager.default
  private var base: URL!
  private var source: URL { base.appendingPathComponent("file") }
  private var root: URL { base.appendingPathComponent("drive") }
  private var dest: URL { root.appendingPathComponent("folder/file") }
  override func setUpWithError() throws {
    base = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    try Data("hello".utf8).write(to: source)
  }
  override func tearDownWithError() throws { try fm.removeItem(at: base) }
  func testCopyAdoptHistory() throws {
    let hash = try Transfer.copy(source, to: dest, root: root)
    XCTAssertTrue(try Transfer.matches(source, dest, hash: hash))
    XCTAssertEqual(try Transfer.copy(source, to: dest, root: root), hash)
    try Data("world".utf8).write(to: source)
    let hash2 = try Transfer.copy(source, to: dest, root: root)
    XCTAssertNotEqual(hash, hash2)
    let history = root.appendingPathComponent(".LetThatSyncIn/History")
    let versions = try fm.contentsOfDirectory(at: history, includingPropertiesForKeys: nil)
    XCTAssertEqual(versions.count, 1)
    XCTAssertEqual(
      try Data(contentsOf: XCTUnwrap(versions.first).appendingPathComponent("folder/file")),
      Data("hello".utf8))
    try fm.removeItem(at: source)
    XCTAssertEqual(try Data(contentsOf: dest), Data("world".utf8))
  }
  func testInterruptResumeAndCorruption() throws {
    try Data(repeating: 41, count: 5 << 20).write(to: source)
    var online = true
    XCTAssertThrowsError(
      try Transfer.copy(source, to: dest, root: root, valid: { online }) { _, _ in online = false })
    XCTAssertFalse(fm.fileExists(atPath: dest.path))
    var copied: Int64 = 0
    let hash = try Transfer.copy(
      source, to: dest, root: root,
      progress: { phase, n in
        if phase == "Copying" { copied += n }
      })
    XCTAssertEqual(copied, 1 << 20)
    try Data(repeating: 42, count: 5 << 20).write(to: dest)
    XCTAssertFalse(try Transfer.matches(source, dest, hash: hash))
    XCTAssertThrowsError(
      try Transfer.remove(source, backups: [dest], hash: hash, permanently: true))
    XCTAssertTrue(fm.fileExists(atPath: source.path))
  }
  func testCopyDanglingLinkAsLink() throws {
    let link = base.appendingPathComponent("link")
    try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "../missing")
    _ = try Transfer.copy(link, to: dest, root: root)
    XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: dest.path), "../missing")
  }
  func testCorruptedCheckpoint() throws {
    try Data(repeating: 7, count: 6 << 20).write(to: source)
    var valid = true
    XCTAssertThrowsError(
      try Transfer.copy(source, to: dest, root: root, valid: { valid }) { _, _ in valid = false })
    let staging = root.appendingPathComponent(".LetThatSyncIn/Staging")
    let partial = try XCTUnwrap(
      fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil).first {
        $0.pathExtension == "partial"
      })
    try Data("corrupted".utf8).write(to: partial)
    let hash = try Transfer.copy(source, to: dest, root: root)
    XCTAssertTrue(try Transfer.matches(source, dest, hash: hash))
  }
  func testUnsafeTargetsAndMutations() throws {
    let outside = base.appendingPathComponent("escape")
    XCTAssertThrowsError(try Transfer.copy(source, to: outside, root: root))
    let folder = dest.deletingLastPathComponent()
    try fm.createSymbolicLink(at: folder, withDestinationURL: base)
    XCTAssertThrowsError(try Transfer.copy(source, to: dest, root: root))
    try fm.removeItem(at: folder)
    XCTAssertThrowsError(
      try Transfer.copy(
        source, to: dest, root: root,
        progress: { _, _ in
          try? Data("changed".utf8).write(to: self.source, options: .atomic)
        }))
    XCTAssertFalse(fm.fileExists(atPath: dest.path))
  }
}

extension TransferTests {
  func testSystemManagedQuarantineAndUserMetadata() throws {
    func attribute(_ url: URL, _ name: String, _ value: String) throws {
      let rc = value.withCString { setxattr(url.path, name, $0, value.utf8.count, 0, 0) }
      guard rc == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
    let key = "com.apple.quarantine"
    let tag = "app.letthatsyncin.fixture"
    let hash = try Transfer.copy(source, to: dest, root: root)
    try attribute(source, key, "0281;675b0100;Fixture;" + UUID().uuidString)
    XCTAssertFalse(try Transfer.matches(source, dest, hash: hash))
    try attribute(dest, key, "0081;675b0100;Fixture;" + UUID().uuidString)
    XCTAssertTrue(try Transfer.matches(source, dest, hash: hash))
    try attribute(source, tag, "original")
    XCTAssertFalse(try Transfer.matches(source, dest, hash: hash))
    XCTAssertEqual(try Transfer.copy(source, to: dest, root: root), hash)
    XCTAssertTrue(try Transfer.matches(source, dest, hash: hash))
    try attribute(dest, tag, "modified")
    XCTAssertFalse(try Transfer.matches(source, dest, hash: hash))
  }
}

extension TransferTests {
  func testParallelFirstCopiesToANewDrive() throws {
    for round in 0..<60 {
      let drive = base.appendingPathComponent("drive-\(round)")
      try fm.createDirectory(at: drive, withIntermediateDirectories: false)
      let source = source
      let problems = parallelMap(Array(0..<16)) { i -> String? in
        do {
          _ = try Transfer.copy(source, to: drive.appendingPathComponent("a/\(i)"), root: drive)
          return nil
        } catch { return "\(error)" }
      }
      XCTAssertEqual(problems.compactMap { $0 }, [])
    }
  }
}
