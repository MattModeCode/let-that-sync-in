import AppKit

struct Work {
  let route: Route, drive: Drive, volume: Volume, db: Catalog
  let progress: (String, Int64) -> Void
  var valid: Bool { !Task.isCancelled && volume.valid(drive.marker) }
  /// Brings the catalogue in line with the Mac and the drive, then copies what is missing.
  /// `indexed` runs in between. It gets nil after a partial scan, or whether a full one read
  /// everything. Returns how many files still need copying when `copying` is off.
  @discardableResult func run(
    _ paths: [String]?, copying: Bool = true, indexed: @MainActor (Bool?) -> Void = { _ in }
  ) async throws -> Int {
    let r = route
    let v = volume
    guard valid, !r.sensitive || v.encrypted else {
      throw Problem("Drive missing or encryption required")
    }
    let base = v.root.appending(path: r.target)
    guard try relative(base, v.root) == r.target, r.url.resolvingSymlinksInPath().path == r.source
    else { throw Problem("Check access to " + r.source) }
    try requireAccess(r.source)
    if r.photos {
      guard v.format == "apfs" else { throw Problem("Choose APFS for the Photos recovery library") }
      guard
        !NSWorkspace.shared.runningApplications.contains(where: {
          $0.bundleIdentifier == "com.apple.Photos"
        })
      else { throw Problem("Waiting for Photos to close") }
      let start = Date()
      try await PhotoEngine.sync(
        library: r.url, media: base, archive: v.root.appending(path: r.archive), root: v.root,
        width: v.ssd ? 8 : 4, valid: { valid }, progress: progress
      ) { id, url, size, hash in
        guard let dest = try? relative(url, v.root) else { return }
        let prior = try db.rows("WHERE route=? AND path=?", [r.id, id]).first
        let date = prior?.hash == hash && prior?.dest == dest ? prior!.date : Date()
        try db.put(
          Entry(
            route: r.id, path: id, dest: dest, stamp: String(start.timeIntervalSince1970),
            hash: hash, bytes: size, date: date, status: "Verified"))
      }
      try db.run(
        "UPDATE files SET status='Archived' WHERE route=? AND stamp!=?",
        [r.id, String(start.timeIntervalSince1970)])
      await indexed(true)
      return 0
    }
    var errors = [String]()
    var seen = Set<String>()
    var gone = [String]()
    var found = [(url: URL, path: String, bytes: Int64, sig: String)]()
    var known: [String: Entry]?
    if paths == nil || paths!.count > 100 {
      known = Dictionary(
        uniqueKeysWithValues: try db.rows("WHERE route=?", [r.id]).map { ($0.path, $0) })
    }
    // After a file, skipDescendants() drops the rest of its folder. Only ever skip a folder.
    func visit(_ u: URL, skip: () -> Void = {}) throws -> Bool {
      guard !Task.isCancelled else { throw CancellationError() }
      let info = try inspect(u.path)
      let folder = info.st_mode & S_IFMT == S_IFDIR
      if !v.encrypted && requiresProtection(u.path) {
        errors.append("Encryption required for " + u.lastPathComponent)
        if folder { skip() }
        return false
      }
      if isPhotosPath(u.path) {
        errors.append("Set up Photos separately for " + u.lastPathComponent)
        if folder { skip() }
        return false
      }
      if folder { return true }
      // Sockets and pipes belong to running programs and hold nothing to back up.
      guard [S_IFREG, S_IFLNK].contains(info.st_mode & S_IFMT) else { return false }
      let path = try relative(u, r.url)
      if seen.insert(path).inserted { found.append((u, path, info.st_size, fingerprint(info))) }
      return false
    }
    for p in Set(paths ?? [r.source]) {
      guard p == r.source || p.hasPrefix(r.source + "/") else { continue }
      let u = URL(fileURLWithPath: p).standardizedFileURL
      guard u.path == p,
        u.deletingLastPathComponent().resolvingSymlinksInPath().path
          == u.deletingLastPathComponent().path
      else { continue }
      if !fm.fileExists(atPath: p), p != r.source {
        gone.append(String(p.dropFirst(r.source.count + 1)))
        continue
      }
      if try visit(u) {
        guard
          let it = fm.enumerator(
            at: u, includingPropertiesForKeys: nil,
            errorHandler: { _, error in
              errors.append(error.localizedDescription)
              return true
            })
        else { throw Problem("Cannot list " + p) }
        while let file = it.nextObject() as? URL {
          do { _ = try visit(file) { it.skipDescendants() } } catch is CancellationError {
            throw CancellationError()
          } catch { errors.append(error.localizedDescription) }
        }
      }
    }
    // Compare with the drive's directory entries all at once. Contents are read only on a mismatch.
    let current = parallelMap(found, skip: false) { f in
      let old =
        known.map { $0[f.path] }
        ?? (try? db.rows("WHERE route=? AND path=?", [r.id, f.path]))?.first
      guard let old, old.status == "Verified", old.stamp.hasPrefix(f.sig + "|"),
        let copy = try? fingerprint(base.appending(path: f.path))
      else { return false }
      return old.stamp == f.sig + "|" + copy
    }
    guard valid else { throw CancellationError() }
    let queue = zip(found, current).filter { !$0.1 }.map { f, _ in
      (
        f.url,
        Entry(
          route: r.id, path: f.path, dest: r.target + "/" + f.path, stamp: f.sig, hash: "",
          bytes: f.bytes, date: Date(), status: "Pending")
      )
    }
    if paths == nil && errors.isEmpty {
      gone += (known ?? [:]).values.filter { $0.status != "Archived" && !seen.contains($0.path) }
        .map(\.path)
    }
    try db.transaction {
      // "0" follows "/", so this range is every path inside the folder and can use the index.
      for key in gone {
        try db.run(
          "UPDATE files SET status='Archived' WHERE route=? AND (path=? OR (path>? AND path<?))",
          [r.id, key, key + "/", key + "0"])
      }
      for item in queue { try db.put(item.1) }
    }
    await indexed(paths == nil ? errors.isEmpty : nil)
    guard copying else {
      if let first = errors.first { throw Problem("\(errors.count) issues · " + first) }
      return queue.count
    }
    let bytes = queue.reduce(0) { $0 + $1.1.bytes }
    progress("Total", bytes)
    progress("Count", Int64(queue.count))
    let free = Int64(
      try v.root.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity ?? 0
    )
    if !queue.isEmpty, free < 128 << 20 {
      let needed = queue.reduce(Int64(0)) { total, item in
        fm.fileExists(atPath: v.root.appending(path: item.1.dest).path)
          ? total : total + item.1.bytes
      }
      if free < needed || free < 8 << 20 {
        throw Problem("Low space. Free space on the drive and retry.")
      }
    }
    // Hard disks gain from overlapping small files, but large ones would only fight over the head.
    let small = !queue.isEmpty && bytes / Int64(queue.count) < 16 << 20
    let width = v.ssd ? (small ? 8 : 4) : (small ? 4 : 1)
    try await withThrowingTaskGroup(of: String?.self) { group in
      func receive() async throws {
        if let error = try await group.next() ?? nil { errors.append(error) }
      }
      for (i, item) in queue.enumerated() {
        if i >= width { try await receive() }
        guard valid else { throw CancellationError() }
        group.addTask {
          let (src, entry) = item
          var e = entry
          let dst = v.root.appending(path: e.dest)
          do {
            let hash: String
            do {
              hash = try Transfer.copy(
                src, to: dst, root: v.root, valid: { valid }, progress: progress)
            } catch let error as POSIXError where error.code == .ENOENT {
              try await Task.sleep(for: .milliseconds(100))
              guard valid, try fingerprint(src) == e.stamp else { throw error }
              hash = try Transfer.copy(
                src, to: dst, root: v.root, valid: { valid }, progress: progress)
            }
            guard valid, try fingerprint(src) == e.stamp else {
              throw Problem("Changed during copy")
            }
            e.stamp += "|" + (try fingerprint(dst))
            e.hash = hash
            e.status = "Verified"
            e.date = Date()
            try db.put(e)
            progress("Done", 1)
            return nil
          } catch {
            e.status = valid ? "Failed · " + error.localizedDescription : "Pending"
            try db.put(e)
            return e.path + " · " + error.localizedDescription
          }
        }
      }
      for try await message in group { if let message { errors.append(message) } }
    }
    guard valid else { throw CancellationError() }
    if let first = errors.first { throw Problem("\(errors.count) issues · " + first) }
    return 0
  }
}
