import CryptoKit
import Darwin
import Foundation

/// Never follow file symlinks. Keep the destination directory descriptors open throughout
/// a transfer so losing the volume cannot redirect writes to the startup disk.
enum Transfer {
  private static let block = 4 * 1024 * 1024
  private static let state = ".LetThatSyncIn"

  private static func failure(_ message: String) -> Error {
    NSError(domain: "Transfer", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
  }
  private static func systemError() -> Error { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
  private static func check(_ valid: () -> Bool) throws {
    guard valid() else { throw failure("Transfer paused. Reconnect the original drive to resume.") }
  }
  private static func hex(_ bytes: SHA256.Digest) -> String {
    bytes.map { String(format: "%02x", $0) }.joined()
  }
  private static func stamp(_ fd: Int32) throws -> stat {
    var info = stat()
    guard fstat(fd, &info) == 0 else { throw systemError() }
    return info
  }
  private static func same(_ a: stat, _ b: stat) -> Bool {
    a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_size == b.st_size
      && a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec
      && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec
      && a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec
      && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec
  }
  private static func unchanged(_ url: URL, _ initial: stat) throws {
    var info = stat()
    guard lstat(url.path, &info) == 0, same(initial, info) else {
      throw failure("File changed during verification. Retry when it is stable.")
    }
  }
  private static func physical(_ path: String) -> String {
    // Foundation strips /private from these two standard macOS aliases.
    (path.hasPrefix("/var/") || path.hasPrefix("/tmp/")) ? "/private" + path : path
  }
  private static func file(_ parent: Int32, _ name: String, _ flags: Int32, device: dev_t? = nil)
    throws -> FileHandle
  {
    var fd: Int32 = -1
    // macOS can report ENOENT when two threads create the same file at the same moment.
    for _ in 0..<(flags & O_CREAT == 0 ? 1 : 10) {
      fd = openat(parent, physical(name), flags | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC, 0o600)
      if fd >= 0 || errno != ENOENT { break }
    }
    guard fd >= 0 else { throw systemError() }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    let info = try stamp(fd)
    guard info.st_mode & S_IFMT == S_IFREG, device == nil || device == info.st_dev,
      flags & O_CREAT == 0 || info.st_nlink == 1
    else { throw failure("Unsafe or unsupported file.") }
    return handle
  }
  private static func directory(_ base: Int32, _ paths: [String], _ device: dev_t) throws -> Int32 {
    var parent = dup(base)
    guard parent >= 0 else { throw systemError() }
    do {
      for name in paths {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else {
          throw failure("Invalid directory.")
        }
        if mkdirat(parent, name, 0o700) != 0 && errno != EEXIST { throw systemError() }
        let child = openat(parent, name, O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard child >= 0 else { throw systemError() }
        close(parent)
        parent = child
        guard try stamp(parent).st_dev == device else { throw failure("Unexpected nested volume.") }
      }
      return parent
    } catch {
      close(parent)
      throw error
    }
  }

  /// Makes the next read come from the drive. F_NOCACHE alone still returns pages already in memory.
  static func uncache(_ file: FileHandle) throws {
    let fd = file.fileDescriptor
    _ = fcntl(fd, F_NOCACHE, 1)
    let size = Int(try stamp(fd).st_size)
    guard size > 0 else { return }
    guard let map = mmap(nil, size, PROT_READ, MAP_SHARED, fd, 0), map != MAP_FAILED else {
      throw systemError()
    }
    defer { munmap(map, size) }
    guard msync(map, size, MS_SYNC | MS_INVALIDATE) == 0 else { throw systemError() }
  }
  private static func digest(
    _ file: FileHandle, _ valid: () -> Bool, _ progress: (String, Int64) -> Void
  ) throws -> String {
    try file.seek(toOffset: 0)
    var hash = SHA256()
    while true {
      try check(valid)
      guard let data = try file.read(upToCount: block), !data.isEmpty else { break }
      hash.update(data: data)
      progress("Verifying", Int64(data.count))
    }
    return hex(hash.finalize())
  }

  // Verify resource forks and user metadata as well as the file's data fork.
  private static func metadataMatches(_ a: Int32, _ b: Int32) throws -> Bool {
    let size = flistxattr(a, nil, 0, 0)
    if size < 0 && errno == ENOTSUP { return true }
    guard size >= 0 else { throw systemError() }
    if size == 0 { return true }
    var names = [CChar](repeating: 0, count: size)
    guard flistxattr(a, &names, size, 0) == size else {
      throw failure("Metadata changed while copying.")
    }
    for part in names.split(separator: 0) {
      let name = String(cString: Array(part) + [0])
      if ["com.apple.decmpfs", "com.apple.provenance", "com.apple.macl"].contains(name) {
        continue
      }
      // macOS rewrites quarantine event IDs and flags per copy. Never clear
      // quarantine, and refuse adoption if it disappeared on the destination.
      if name == "com.apple.quarantine" {
        guard fgetxattr(b, name, nil, 0, 0, 0) > 0 else { return false }
        continue
      }
      let count = fgetxattr(a, name, nil, 0, 0, 0)
      guard count >= 0 else { throw systemError() }
      guard fgetxattr(b, name, nil, 0, 0, 0) == count else { return false }
      var offset = 0
      while offset < count {
        let n = min(block, count - offset)
        var left = [UInt8](repeating: 0, count: n)
        var right = left
        guard let pos = UInt32(exactly: offset),
          fgetxattr(a, name, &left, n, pos, 0) == n,
          fgetxattr(b, name, &right, n, pos, 0) == n, left == right
        else { return false }
        offset += n
      }
    }
    return true
  }

  static func copy(
    _ source: URL, to destination: URL, root: URL, valid: () -> Bool = { true },
    progress: (String, Int64) -> Void = { _, _ in }
  ) throws -> String {
    try check(valid)
    let base = root.standardizedFileURL
    let dest = destination.standardizedFileURL
    guard dest.path.hasPrefix(base.path + "/"), dest.path != source.standardizedFileURL.path else {
      throw failure("Destination is outside the selected drive or overlaps the source.")
    }
    let parts = Array(dest.pathComponents.dropFirst(base.pathComponents.count))
    guard let name = parts.last, parts.first?.lowercased() != state.lowercased() else {
      throw failure("Reserved destination.")
    }
    let drive = open(physical(base.path), O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
    guard drive >= 0 else { throw systemError() }
    defer { close(drive) }
    let device = try stamp(drive).st_dev
    let target = try directory(drive, Array(parts.dropLast()), device)
    defer { close(target) }
    var old = stat()
    let existing = fstatat(target, name, &old, AT_SYMLINK_NOFOLLOW) == 0
    if !existing && errno != ENOENT { throw systemError() }
    func record(_ hash: String, kind: String = "file") throws -> String {
      let dir = try directory(drive, [state], device)
      defer { close(dir) }
      let manifest = try file(dir, "Manifest.ndjson", O_CREAT | O_WRONLY | O_APPEND, device: device)
      let line = try JSONSerialization.data(withJSONObject: [
        "path": parts.joined(separator: "/"), "kind": kind,
        "sha256": hash, "verified": Date().timeIntervalSince1970,
      ])
      try manifest.write(contentsOf: line + Data([10]))
      return hash
    }
    func preserve() throws {
      let history = try directory(
        drive, [state, "History", UUID().uuidString] + parts.dropLast(), device)
      defer { close(history) }
      try unchanged(dest, old)
      guard renameatx_np(target, name, history, name, UInt32(RENAME_EXCL)) == 0 else {
        throw systemError()
      }
    }
    var link = stat()
    guard lstat(source.path, &link) == 0 else { throw systemError() }
    if link.st_mode & S_IFMT == S_IFLNK {
      let fm = FileManager.default
      let path = try fm.destinationOfSymbolicLink(atPath: source.path)
      let hash = hex(SHA256.hash(data: Data(path.utf8)))
      if existing {
        guard old.st_mode & S_IFMT == S_IFLNK else {
          throw failure("Existing file conflicts with a link.")
        }
        if try fm.destinationOfSymbolicLink(atPath: dest.path) == path {
          try unchanged(source, link)
          try unchanged(dest, old)
          return try record(hash, kind: "link")
        }
        try preserve()
      }
      try check(valid)
      guard symlinkat(path, target, name) == 0 else { throw systemError() }
      try unchanged(source, link)
      guard try fm.destinationOfSymbolicLink(atPath: dest.path) == path else {
        throw failure("Link verification failed.")
      }
      return try record(hash, kind: "link")
    }
    let input = try file(AT_FDCWD, source.standardizedFileURL.path, O_RDONLY)
    let src = try stamp(input.fileDescriptor)
    var cloneSource: FileHandle?
    if existing {
      guard old.st_mode & S_IFMT == S_IFREG, old.st_dev == device, !same(src, old) else {
        throw failure("Destination is not an independent regular file.")
      }
      if old.st_size == src.st_size {
        let copy = try file(target, name, O_RDONLY, device: device)
        let hash = try digest(input, valid, progress)
        let identical = try digest(copy, valid, progress) == hash
        if identical { cloneSource = copy }
        if identical, try metadataMatches(input.fileDescriptor, copy.fileDescriptor) {
          try unchanged(source, src)
          try unchanged(dest, old)
          try check(valid)
          return try record(hash)
        }
        try input.seek(toOffset: 0)
      }
    }
    let staging = try directory(drive, [state, "Staging"], device)
    defer { close(staging) }
    let key = hex(SHA256.hash(data: Data(parts.joined(separator: "/").utf8)))
    let temp = key + ".partial"
    let journal = key + ".chunks"
    // Reuse existing APFS blocks when rsync omitted attributes. Resume still checks every byte.
    if let cloneSource { _ = fclonefileat(cloneSource.fileDescriptor, staging, temp, 0) }
    let output = try file(staging, temp, O_CREAT | O_RDWR, device: device)
    let fd = output.fileDescriptor
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw systemError() }
    let chunks = try file(staging, journal, O_CREAT | O_RDWR, device: device)
    let previous = try stamp(fd)
    guard try stamp(chunks.fileDescriptor).st_ino != previous.st_ino else {
      throw failure("Invalid checkpoint.")
    }
    var offset: UInt64 = 0
    var hash = SHA256()
    var resume = previous.st_size > 0
    var index: UInt64 = 0
    while true {
      try check(valid)
      guard let data = try input.read(upToCount: block), !data.isEmpty else { break }
      hash.update(data: data)
      let checksum = Data(SHA256.hash(data: data))
      if resume {
        let recorded = try chunks.read(upToCount: 32)
        let partial = try output.read(upToCount: data.count)
        resume = (recorded == checksum || cloneSource != nil) && partial == data
        if !resume {
          try output.truncate(atOffset: offset)
          try chunks.truncate(atOffset: index)
          try output.seek(toOffset: offset)
          try chunks.seek(toOffset: index)
        }
      }
      if !resume {
        var capacity = statfs()
        guard fstatfs(fd, &capacity) == 0,
          UInt64(capacity.f_bavail) * UInt64(capacity.f_bsize) > UInt64(data.count) + (8 << 20)
        else { throw failure("Low disk space. Transfer paused.") }
        try output.write(contentsOf: data)
        try chunks.write(contentsOf: checksum)
      }
      progress(resume ? "Verifying" : "Copying", Int64(data.count))
      offset += UInt64(data.count)
      index += 32
    }
    guard offset == src.st_size else { throw failure("Source length changed.") }
    try output.truncate(atOffset: offset)
    try unchanged(source, src)
    guard fcopyfile(input.fileDescriptor, fd, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0 else {
      throw systemError()
    }
    try output.synchronize()
    try uncache(output)
    let result = hex(hash.finalize())
    guard try digest(output, valid, progress) == result,
      try metadataMatches(input.fileDescriptor, fd)
    else {
      throw failure("Data or metadata verification failed. The previous version is unchanged.")
    }
    try unchanged(source, src)
    try check(valid)
    var staged = stat()
    guard fstatat(staging, temp, &staged, AT_SYMLINK_NOFOLLOW) == 0,
      staged.st_ino == previous.st_ino,
      staged.st_nlink == 1
    else { throw failure("Staged file changed.") }
    if existing { try preserve() }
    guard renameatx_np(staging, temp, target, name, UInt32(RENAME_EXCL)) == 0 else {
      throw systemError()
    }
    _ = unlinkat(staging, journal, 0)
    try unchanged(source, src)
    try unchanged(dest, stamp(fd))
    try check(valid)
    return try record(result)
  }

  static func matches(_ source: URL, _ destination: URL, hash: String) throws -> Bool {
    let a = try file(AT_FDCWD, source.standardizedFileURL.path, O_RDONLY)
    let b = try file(AT_FDCWD, destination.standardizedFileURL.path, O_RDONLY)
    try uncache(b)
    let src = try stamp(a.fileDescriptor)
    let dst = try stamp(b.fileDescriptor)
    guard !same(src, dst), src.st_size == dst.st_size,
      try digest(a, { !Task.isCancelled }, { _, _ in }) == hash,
      try digest(b, { !Task.isCancelled }, { _, _ in }) == hash,
      try metadataMatches(a.fileDescriptor, b.fileDescriptor)
    else { return false }
    try unchanged(source, src)
    try unchanged(destination, dst)
    return true
  }

  /// Removes one Mac file, but only after every listed copy matches it byte for byte.
  static func remove(
    _ source: URL, backups: [URL], hash: String, permanently: Bool, valid: () -> Bool = { true }
  ) throws {
    let original = try file(AT_FDCWD, source.standardizedFileURL.path, O_RDONLY)
    let a = try stamp(original.fileDescriptor)
    let copies = try backups.map { url in
      let copy = try file(AT_FDCWD, url.standardizedFileURL.path, O_RDONLY)
      return (url, copy, try stamp(copy.fileDescriptor))
    }
    guard !copies.isEmpty, valid() else { throw failure("Every chosen drive must be connected.") }
    for (url, _, b) in copies {
      guard a.st_dev != b.st_dev, try matches(source, url, hash: hash), valid() else {
        throw failure("The copy on " + url.path + " does not match. The Mac file was kept.")
      }
    }
    for (url, _, b) in copies { try unchanged(url, b) }
    try unchanged(source, a)
    if permanently {
      guard unlink(source.path) == 0 else { throw systemError() }
    } else {
      try FileManager.default.trashItem(at: source, resultingItemURL: nil)
    }
    var info = stat()
    guard lstat(source.path, &info) != 0, errno == ENOENT else {
      throw failure("macOS did not remove the file.")
    }
  }
}
