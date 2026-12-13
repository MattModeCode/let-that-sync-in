import AppKit

struct Work {
  let route: Route, drive: Drive, volume: Volume, db: Catalog
  let progress: (String, Int64) -> Void
  var valid: Bool { !Task.isCancelled && volume.valid(drive.marker) }
  func run(_ paths: [String]?) async throws {
    let r = route
    let v = volume
    guard valid, !r.sensitive || v.encrypted else {
      throw Problem("Drive missing or encryption required")
    }
    let base = v.root.appending(path: r.target)
    guard try relative(base, v.root) == r.target, r.url.resolvingSymlinksInPath().path == r.source,
      fm.isReadableFile(atPath: r.source)
    else { throw Problem("Check access to " + r.source) }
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
        valid: { valid }, progress: progress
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
      return
    }
    var queue = [(URL, Entry)]()
    var errors = [String]()
    var seen = Set<String>()
    let keys: Set<URLResourceKey> = [
      .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .isPackageKey,
    ]
    func visit(_ u: URL) throws -> Bool {
      guard valid else { throw CancellationError() }
      let k = try u.resourceValues(forKeys: keys)
      if !v.encrypted && requiresProtection(u.path) {
        errors.append("Encryption required for " + u.lastPathComponent)
        return false
      }
      if isPhotosPath(u.path) {
        errors.append("Set up Photos separately for " + u.lastPathComponent)
        return false
      }
      if k.isDirectory == true && k.isSymbolicLink != true { return true }
      let path = try relative(u, r.url)
      guard seen.insert(path).inserted else { return false }
      let dst = base.appending(path: path)
      let sig = try fingerprint(u)
      if let old = try db.rows("WHERE route=? AND path=?", [r.id, path]).first,
        old.status == "Verified",
        let ds = try? fingerprint(dst), old.stamp == sig + "|" + ds
      {
        return false
      }
      let e = Entry(
        route: r.id, path: path, dest: r.target + "/" + path, stamp: sig, hash: "",
        bytes: Int64(k.fileSize ?? 0), date: Date(), status: "Pending")
      try db.put(e)
      queue.append((u, e))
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
        let key = String(p.dropFirst(r.source.count + 1))
        try db.run(
          "UPDATE files SET status='Archived' WHERE route=? AND (path=? OR instr(path,?||'/')=1)",
          [r.id, key, key])
        continue
      }
      if try visit(u) {
        guard
          let it = fm.enumerator(
            at: u, includingPropertiesForKeys: Array(keys),
            errorHandler: { _, error in
              errors.append(error.localizedDescription)
              return true
            })
        else { throw Problem("Cannot list " + p) }
        while let file = it.nextObject() as? URL {
          do { if try !visit(file) { it.skipDescendants() } } catch is CancellationError {
            throw CancellationError()
          } catch { errors.append(error.localizedDescription) }
        }
      }
    }
    if paths == nil && errors.isEmpty {
      for e in try db.rows("WHERE route=? AND status!='Archived'", [r.id])
      where !seen.contains(e.path) {
        try db.run("UPDATE files SET status='Archived' WHERE route=? AND path=?", [r.id, e.path])
      }
    }
    progress("Total", queue.reduce(0) { $0 + $1.1.bytes })
    progress("Count", Int64(queue.count))
    let needed = queue.reduce(Int64(0)) { total, item in
      fm.fileExists(atPath: v.root.appending(path: item.1.dest).path) ? total : total + item.1.bytes
    }
    let free =
      try v.root.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity ?? 0
    if !queue.isEmpty && (Int64(free) < min(needed, Int64(128 << 20)) || free < (8 << 20)) {
      throw Problem("Low space. Free space on the drive and retry.")
    }
    let width = v.ssd ? (queue.count > 100 ? 4 : 2) : 1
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
            e.status = "Failed · " + error.localizedDescription
            try db.put(e)
            return e.path + " · " + error.localizedDescription
          }
        }
      }
      for try await message in group { if let message { errors.append(message) } }
    }
    if let first = errors.first { throw Problem("\(errors.count) issues · " + first) }
  }
}
