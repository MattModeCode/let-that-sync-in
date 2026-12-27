import AppKit
import Quartz
import SQLite3
import ServiceManagement
import SwiftUI

func size(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
struct Meter {
  var phase = "Checking changes", copied: Int64 = 0, verified: Int64 = 0, total: Int64 = 0,
    count: Int64 = 0, done: Int64 = 0
  var since = Date(), last = Date(), baseline: Int64 = 0, rate = 0.0
  mutating func add(_ name: String, _ n: Int64) {
    switch name {
    case "Count": count = n
    case "Total": total = n
    case "Done": done += n
    default:
      phase = name
      if name == "Verifying" { verified += n } else { copied += n }
      let elapsed = Date().timeIntervalSince(last)
      if elapsed > 0.65 {
        rate = Double(copied + verified - baseline) / elapsed
        last = Date()
        baseline = copied + verified
      }
    }
  }
}
/// Collects progress from the copy threads so the window redraws four times a second, not per chunk.
final class Tally: @unchecked Sendable {
  private let lock = NSLock()
  private var sums = [String: Int64](), last = Date.distantPast
  func add(_ name: String, _ n: Int64) -> [String: Int64]? {
    lock.lock()
    defer { lock.unlock() }
    sums[name, default: 0] += n
    guard Date().timeIntervalSince(last) > 0.25 || name == "Count" else { return nil }
    last = Date()
    defer { sums = [:] }
    return sums
  }
}
struct Removal {
  var total: Int, bytes: Int64 = 0, removed = 0, kept = [(name: String, reason: String)]()
  var finished = false, free: Int64 = 0, photos = false, permanent = true
  var done: Int { removed + kept.count }
}
private func freeSpace() -> Int64 {
  var info = statfs()
  return statfs(fm.homeDirectoryForCurrentUser.path, &info) == 0
    ? Int64(info.f_bavail) * Int64(info.f_bsize) : 0
}
@MainActor final class Model: ObservableObject {
  @Published var config = Settings()
  @Published var volumes = [Volume]()
  @Published var issues = [String: String]()
  @Published var meters = [String: Meter]()
  @Published var notice = ""
  @Published var busy = false
  @Published var paused = false
  /// Drives left alone so they can be ejected. Hidden from `volumes` until they unmount.
  @Published private(set) var released = [Volume]()
  /// What still has files open on each released drive. No entry while this app is stopping.
  @Published private(set) var openers = [String: [String]]()
  @Published var page = 0
  @Published var login = SMAppService.mainApp.status == .enabled
  @Published var removal: Removal?
  let library = Library()
  @Published var summaries = [String: String]()
  private var db: Catalog!, watchers = [String: Changes](), jobs = [String: Task<Void, Never>]()
  private var pending = [String: Set<String>](), cursor = [String: UInt64](), full = Set<String>(),
    discovering = false
  /// Folders compared with their drive since Free up storage opened, and whether all of it was read.
  private var checked = [String: Bool]()
  /// Renamed in 0.2.2, so scans by earlier versions, which missed files, are not trusted.
  private static let scanKey = "fullScan"
  private var photosRest = [String: Date](), generation = 0, removing: Task<Void, Never>?
  private var activity: NSObjectProtocol?
  private let folder: URL
  private var file: URL { folder.appending(path: "Settings.json") }
  init(folder: URL = support) {
    self.folder = folder
    // The default of 256 open files is easily reached, and a failed open looks like a lost drive.
    var limit = rlimit()
    if getrlimit(RLIMIT_NOFILE, &limit) == 0 {
      limit.rlim_cur = min(8192, limit.rlim_max)
      setrlimit(RLIMIT_NOFILE, &limit)
    }
    do {
      try fm.createDirectory(
        at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      db = try Catalog(folder.appending(path: "Index.sqlite"))
      if fm.fileExists(atPath: file.path) {
        config = try JSONDecoder().decode(Settings.self, from: Data(contentsOf: file))
      }
      setup()
    } catch {
      notice = error.localizedDescription
      busy = true
      return
    }
    let center = NSWorkspace.shared.notificationCenter
    for name in [
      NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification,
      NSWorkspace.didRenameVolumeNotification, NSWorkspace.didWakeNotification,
      NSWorkspace.didTerminateApplicationNotification,
    ] {
      center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
        if name == NSWorkspace.didTerminateApplicationNotification,
          (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?
            .bundleIdentifier != "com.apple.Photos"
        {
          return
        }
        Task { @MainActor in self?.refresh() }
      }
    }
    Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
      Task { @MainActor in self?.pump() }
    }
    Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
      Task { @MainActor in self?.refresh() }
    }
  }
  func attempt(_ block: () throws -> Void) {
    do { try block() } catch { notice = error.localizedDescription }
  }
  func save(_ next: Settings) throws {
    try JSONEncoder().encode(next).write(to: file, options: .atomic)
    config = next
    setup()
  }
  func volume(_ id: String) -> Volume? { volumes.first { $0.id == id } }
  func drive(_ id: String) -> Drive? { config.drives.first { $0.id == id } }
  func route(_ id: String) -> Route? { config.routes.first { $0.id == id } }
  func setup() {
    for (id, job) in jobs where route(id) == nil { job.cancel() }
    watchers.removeAll()
    for r in config.routes {
      let saved = UInt64(UserDefaults.standard.string(forKey: r.id) ?? "") ?? 0
      cursor[r.id] = saved == 0 ? Changes.current : saved
      if saved == 0 { full.insert(r.id) }
      do {
        watchers[r.id] = try Changes(url: r.url, since: cursor[r.id]!) {
          [weak self] paths, token, rescan in
          Task { @MainActor in
            guard let self else { return }
            self.cursor[r.id] = token
            if rescan || r.photos || paths.count > 5000 {
              self.full.insert(r.id)
            } else {
              self.pending[r.id, default: []].formUnion(paths)
              if self.pending[r.id, default: []].count > 5000 {
                self.full.insert(r.id)
                self.pending[r.id] = nil
              }
            }
            self.cover()
          }
        }
      } catch {
        issues[r.id] = error.localizedDescription
        full.insert(r.id)
      }
    }
    reload()
    refresh()
  }
  func reload() {
    guard let db else { return }
    let routes = config.routes
    library.update(config, volumes)
    generation += 1
    let current = generation
    Task {
      do {
        let result = try await Task.detached { () throws -> ([Item], [String: String]) in
          var summary = [String: String]()
          for r in routes {
            try db.run(
              "SELECT count(*),coalesce(sum(bytes),0),sum(status='Archived'),sum(status='Verified') FROM files WHERE route=?",
              [r.id]
            ) { row in
              let count = sqlite3_column_int64(row, 0)
              if count > 0 {
                summary[r.id] =
                  "\(size(sqlite3_column_int64(row,1))) · \(sqlite3_column_int64(row,3)) verified · \(sqlite3_column_int64(row,2)) archived"
              }
            }
          }
          return (Library.build(try db.rows(), routes), summary)
        }.value
        if generation == current {
          library.items = result.0
          summaries = result.1
          cover()
        }
      } catch { notice = error.localizedDescription }
    }
  }
  /// Tells Free up storage which folders it may offer. Anything not compared is held back.
  private func cover() {
    var held = [String: String]()
    var coverage = [String: Bool]()
    for r in config.routes {
      if let complete = checked[r.id] {
        coverage[r.id] =
          complete && jobs[r.id] == nil && !full.contains(r.id) && pending[r.id]?.isEmpty != false
      } else {
        held[r.id] =
          issues[r.id] ?? (paused ? "Resume syncing to check the drive" : "Checking the drive")
      }
    }
    library.cover(coverage, held)
  }
  /// Compares every file with the chosen drives again before any of them is offered for deletion.
  func check() {
    for r in config.routes where library.required.contains(r.drive) && jobs[r.id] == nil {
      checked[r.id] = nil
    }
    photosRest = [:]
    cover()
    refresh()
  }
  func refresh() {
    // Before the early return, so a quick eject and reconnect is never missed.
    released.removeAll { !$0.mounted }
    if discovering { return }
    discovering = true
    Task {
      let found = await Task.detached { Volume.discover() }.value
      volumes = found.filter { v in !released.contains { $0.id == v.id } }
      discovering = false
      library.update(config, volumes)
      for r in config.routes {
        if volume(r.drive) == nil { checked[r.id] = nil }
        if Date().timeIntervalSince1970 - UserDefaults.standard.double(forKey: Self.scanKey + r.id)
          > 86400 || issues[r.id] != nil || watchers[r.id] == nil
          || (library.cleaning && checked[r.id] == nil && library.required.contains(r.drive))
        {
          full.insert(r.id)
        }
      }
      cover()
      pump()
    }
  }
  func pump() {
    guard !busy, !paused, removing == nil else { return }
    for r in config.routes {
      guard jobs[r.id] == nil, let v = volume(r.drive), let d = drive(r.drive),
        let db,
        // macOS touches the Photos library constantly, so let it settle between attempts.
        !r.photos || Date() > photosRest[r.id] ?? .distantPast
      else { continue }
      let copying = !config.routes.contains {
        // A long Photos backup must not hold up the ordinary folders on the same disk.
        jobs[$0.id] != nil && $0.photos == r.photos
          && (r.photos || volume($0.drive)?.physical == v.physical)
      }
      // Free up storage needs only the comparison, so it does not wait for another folder's copies.
      guard
        copying
          || (library.cleaning && !r.photos && full.contains(r.id) && checked[r.id] == nil)
      else { continue }
      let paths = Array(pending.removeValue(forKey: r.id) ?? [])
      let scan = full.remove(r.id) != nil || (!paths.isEmpty && issues[r.id] != nil)
      guard scan || !paths.isEmpty else { continue }
      let token = cursor[r.id] ?? 0
      meters[r.id] = Meter()
      issues[r.id] = nil
      if activity == nil {
        activity = ProcessInfo.processInfo.beginActivity(
          options: .userInitiatedAllowingIdleSystemSleep, reason: "Backing up files")
      }
      let tally = Tally()
      jobs[r.id] = Task {
        let work = Work(route: r, drive: d, volume: v, db: db) { [weak self] phase, n in
          guard let sums = tally.add(phase, n) else { return }
          Task { @MainActor in
            guard var meter = self?.meters[r.id] else { return }
            for (name, n) in sums { meter.add(name, n) }
            self?.meters[r.id] = meter
          }
        }
        do {
          let left = try await work.run(scan ? nil : paths, copying: copying) { [weak self] in
            if let complete = $0 { self?.checked[r.id] = complete }
            self?.reload()
          }
          if left > 0 {
            full.insert(r.id)
            UserDefaults.standard.removeObject(forKey: r.id)
          } else {
            UserDefaults.standard.set(String(token), forKey: r.id)
          }
          if scan && left == 0 { UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.scanKey + r.id) }
          if let m = meters[r.id], m.copied > 268_435_456, m.count > 0,
            m.copied / m.count > 1_048_576
          {
            let rate = Double(m.copied) / Date().timeIntervalSince(m.since)
            let key = "peak" + d.id
            let peak = UserDefaults.standard.double(forKey: key)
            if rate < peak * 0.4 {
              notice = d.name + " ran below 40% of its previous speed. Check the cable and hub."
            }
            UserDefaults.standard.set(max(peak, rate), forKey: key)
          }
        } catch {
          if Task.isCancelled {
            full.insert(r.id)
          } else {
            issues[r.id] =
              error is CancellationError
              ? "Drive disconnected during sync" : error.localizedDescription
            if !copying && checked[r.id] != nil { full.insert(r.id) }
          }
          UserDefaults.standard.removeObject(forKey: r.id)
        }
        if r.photos { photosRest[r.id] = Date().addingTimeInterval(300) }
        jobs[r.id] = nil
        meters[r.id] = nil
        reload()
        pump()
        if jobs.isEmpty, let activity {
          ProcessInfo.processInfo.endActivity(activity)
          self.activity = nil
        }
      }
    }
  }
  func status(_ r: Route) -> String {
    if let m = meters[r.id] { return m.phase }
    if released.contains(where: { $0.id == r.drive }) { return "Stopped for eject" }
    if let issue = issues[r.id] { return issue }
    if full.contains(r.id) || pending[r.id]?.isEmpty == false {
      return paused ? "Paused" : "Pending"
    }
    if volume(r.drive) == nil { return "Offline" }
    if let d = drive(r.drive), volume(r.drive)?.valid(d.marker) != true {
      return "Check drive identity"
    }
    return "Up to date"
  }
  func sync() {
    full.formUnion(config.routes.map(\.id))
    photosRest = [:]
    paused = false
    released = []
    refresh()
  }
  var ejectable: Bool { !released.isEmpty || volumes.contains { drive($0.id) != nil } }
  /// Lets go of every registered drive so Finder can eject it. Syncing resumes on reconnect.
  func toggleEject() {
    guard released.isEmpty else {
      released = []
      refresh()
      return
    }
    released = volumes.filter { drive($0.id) != nil }
    openers = [:]
    volumes.removeAll { drive($0.id) != nil }
    library.update(config, volumes)
    page = 1
    if QLPreviewPanel.sharedPreviewPanelExists() { QLPreviewPanel.shared().close() }
    jobs.values.forEach { $0.cancel() }
    removing?.cancel()
    Task {
      while !released.isEmpty {
        if jobs.isEmpty && removing == nil {
          let held = released
          let found = await Task.detached { held.map { ($0.id, $0.openers()) } }.value
          if !found.contains(where: { $0.1.contains(getpid()) }) {
            // Finder closes its own windows when it ejects.
            openers = Dictionary(uniqueKeysWithValues: found).mapValues {
              Set($0.map(Volume.processName)).subtracting(["Finder"]).sorted()
            }
            if openers.values.allSatisfy(\.isEmpty) { return }
          }
        }
        try? await Task.sleep(for: .seconds(1))
      }
    }
  }
  /// Stops at the next chunk. Partial copies stay on the drive and resume from there.
  func togglePause() {
    paused.toggle()
    if paused {
      jobs.values.forEach { $0.cancel() }
    } else {
      photosRest = [:]
      pump()
    }
    cover()
  }
  func addDrive(_ v: Volume) throws {
    let marker = try v.register()
    var next = config
    next.drives.append(
      Drive(id: v.id.hasPrefix("pending:") ? marker : v.id, name: v.name, marker: marker))
    try save(next)
    if next.drives.count == 1 {
      try SMAppService.mainApp.register()
      login = SMAppService.mainApp.status == .enabled
    }
  }
  func add(_ r: Route) throws {
    guard let v = volume(r.drive), !r.source.hasPrefix("/Volumes/"), r.source != "/",
      !overlaps(r.source, support.path),
      !config.routes.contains(where: {
        $0.drive == r.drive
          && (overlaps($0.target, r.target)
            || ($0.photos && (r.photos || overlaps($0.archive, r.target)))
            || (r.photos && overlaps(r.archive, $0.target)))
      }),
      !r.photos || !overlaps(r.target, r.archive), !r.sensitive || v.encrypted
    else {
      throw Problem(
        "Choose a separate destination and a local source. Sensitive folders require encryption.")
    }
    var next = config
    next.routes.append(r)
    try save(next)
  }
  func clean(_ selected: [Item], on required: Set<String>, permanently: Bool) {
    let active = config.routes.filter { jobs[$0.id] != nil }
    guard removing == nil, !selected.isEmpty else { return }
    guard
      !active.contains(where: { r in
        selected.contains { $0.id.hasPrefix(r.source + "/") }
      })
    else {
      notice = "These folders are still syncing. Wait for them to finish, or pause syncing first."
      return
    }
    let chosen = config.drives.filter { required.contains($0.id) }
    let targets = chosen.compactMap { d in volume(d.id).map { (drive: d, volume: $0) } }
    guard !chosen.isEmpty, targets.count == chosen.count, chosen.count == required.count else {
      notice = "Connect every chosen drive first."
      return
    }
    let routes = Dictionary(uniqueKeysWithValues: config.routes.map { ($0.id, $0) })
    let files = selected.filter { !$0.photos }
    let photos = selected.filter(\.photos)
    let db = db!
    removal = Removal(
      total: selected.count, photos: !photos.isEmpty, permanent: permanently)
    removing = Task {
      let valid = {
        !Task.isCancelled && targets.allSatisfy { $0.volume.valid($0.drive.marker) }
      }
      var shown = Date()
      var state = removal!
      @MainActor func record(_ item: Item, _ problem: String?) {
        if let problem {
          state.kept.append((item.name, problem))
        } else {
          state.removed += 1
          state.bytes += item.bytes
        }
        if Date().timeIntervalSince(shown) > 0.2 {
          shown = Date()
          removal = state
        }
      }
      let flushed = await Task.detached {
        targets.compactMap { target -> String? in
          do {
            try Cleanup.flush(target.volume)
            return nil
          } catch { return error.localizedDescription }
        }
      }.value
      if let problem = flushed.first {
        removal = nil
        removing = nil
        notice = problem + ". Nothing was deleted."
        return
      }
      // Never throws, so one bad file cannot stop the rest or hide what already happened.
      try? await forEachParallel(files, width: 4) { item -> (Item, String?) in
        do {
          try Cleanup.remove(
            item, targets: targets, routes: routes, permanently: permanently, valid: valid)
          try? db.transaction {
            for e in item.copies {
              try db.run(
                "UPDATE files SET status='Archived' WHERE route=? AND path=?", [e.route, e.path])
            }
          }
          return (item, nil)
        } catch {
          return (item, Task.isCancelled ? "Stopped before this file" : error.localizedDescription)
        }
      } receive: {
        record($0.0, $0.1)
      }
      for (source, items) in Dictionary(grouping: photos, by: \.root) {
        do {
          // Check every drive in full before Photos is asked to remove anything.
          for (i, target) in targets.enumerated() {
            guard
              let r = config.routes.first(where: {
                $0.photos && $0.source == source && $0.drive == target.drive.id
              })
            else { throw Problem("Photos is not backed up on " + target.drive.name) }
            let root = target.volume.root
            try await PhotoEngine.remove(
              ids: items.map(\.asset), library: r.url, media: root.appending(path: r.target),
              archive: root.appending(path: r.archive), root: root,
              verifyOnly: i < targets.count - 1, valid: valid)
          }
          for item in items { record(item, nil) }
        } catch { for item in items { record(item, error.localizedDescription) } }
      }
      state.finished = true
      state.free = freeSpace()
      removal = state
      removing = nil
      library.selection = []
      full.formUnion(routes.keys)
      reload()
      refresh()
    }
  }
  func stopCleaning() { removing?.cancel() }
}

enum Cleanup {
  /// Empties the drive's own write cache, so a copy made moments ago survives a pulled cable.
  static func flush(_ volume: Volume) throws {
    let fd = open(volume.root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard fd >= 0 else { throw Problem("Cannot open " + volume.name) }
    defer { close(fd) }
    guard fcntl(fd, F_FULLFSYNC) == 0 else { throw Problem("Cannot flush " + volume.name) }
  }
  static func remove(
    _ item: Item, targets: [(drive: Drive, volume: Volume)], routes: [String: Route],
    permanently: Bool, valid: () -> Bool
  ) throws {
    guard valid() else { throw Problem("A chosen drive was disconnected") }
    let src = URL(fileURLWithPath: item.id)
    guard ordinaryCleanupAllowed(src), src.resolvingSymlinksInPath().path == src.path else {
      throw Problem("Protected or inside an app or library")
    }
    var hash: String?
    let backups = try targets.map { target in
      guard
        let e = item.copies.first(where: {
          routes[$0.route]?.drive == target.drive.id && $0.status == "Verified"
        }), let r = routes[e.route], !r.sensitive, !r.photos
      else { throw Problem("No verified copy on " + target.drive.name) }
      let dst = target.volume.root.appending(path: e.dest)
      guard let copy = try? fingerprint(dst) else {
        throw Problem("Missing from " + target.drive.name)
      }
      guard dst.resolvingSymlinksInPath().path == dst.path, try relative(src, r.url) == e.path,
        try relative(dst, target.volume.root) == e.dest,
        try fingerprint(src) + "|" + copy == e.stamp, hash == nil || hash == e.hash
      else { throw Problem("Changed since it was last checked. Sync again.") }
      hash = e.hash
      return dst
    }
    guard let hash else { throw Problem("Choose at least one drive") }
    try Transfer.remove(src, backups: backups, hash: hash, permanently: permanently, valid: valid)
  }
}
