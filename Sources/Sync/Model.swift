import AppKit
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
@MainActor final class Model: ObservableObject {
  @Published var config = Settings()
  @Published var volumes = [Volume]()
  @Published var entries = [Entry]()
  @Published var issues = [String: String]()
  @Published var meters = [String: Meter]()
  @Published var notice = ""
  @Published var busy = false
  @Published var paused = false
  @Published var search = ""
  @Published var page = 0
  @Published var login = SMAppService.mainApp.status == .enabled
  @Published var scope: String?
  @Published var copies = [String: [Entry]]()
  @Published var summaries = [String: String]()
  private var db: Catalog!, watchers = [String: Changes](), jobs = [String: Task<Void, Never>]()
  private var pending = [String: Set<String>](), cursor = [String: UInt64](), full = Set<String>(),
    discovering = false
  private var file: URL { support.appending(path: "Settings.json") }
  init() {
    do {
      try fm.createDirectory(
        at: support, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      db = try Catalog(support.appending(path: "Index.sqlite"))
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
    let q = search
    let filter = scope
    let routes = config.routes
    let cleanup = page == 4
    Task {
      do {
        let result = try await Task.detached { () throws -> ([Entry], [String: String]) in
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
          let ids = routes.filter { filter == nil || $0.source == filter }.map(\.id)
          let placeholders = ids.map { _ in "?" }.joined(separator: ",")
          let limit = cleanup ? "" : " LIMIT 1000"
          return (
            try db.rows(
              "WHERE instr(lower(dest),lower(?))>0 AND route IN (" + placeholders
                + ") ORDER BY date DESC" + limit, [q] + ids), summary
          )
        }.value
        if search == q && scope == filter && (page == 4) == cleanup {
          entries = result.0
          summaries = result.1
          copies = Dictionary(
            grouping: entries.filter { $0.status == "Verified" },
            by: { (route($0.route)?.source ?? "") + "/" + $0.path })
        }
      } catch { notice = error.localizedDescription }
    }
  }
  func refresh() {
    if discovering { return }
    discovering = true
    Task {
      volumes = await Task.detached { Volume.discover() }.value
      discovering = false
      for r in config.routes {
        if Date().timeIntervalSince1970 - UserDefaults.standard.double(forKey: "scan" + r.id)
          > 86400 || issues[r.id] != nil || watchers[r.id] == nil
        {
          full.insert(r.id)
        }
      }
      pump()
    }
  }
  func pump() {
    guard !busy, !paused else { return }
    for r in config.routes {
      guard jobs[r.id] == nil, let v = volume(r.drive), let d = drive(r.drive),
        let db,
        !config.routes.contains(where: {
          jobs[$0.id] != nil
            && (volume($0.drive)?.physical == v.physical || ($0.photos && r.photos))
        })
      else { continue }
      let paths = Array(pending.removeValue(forKey: r.id) ?? [])
      let scan = full.remove(r.id) != nil || (!paths.isEmpty && issues[r.id] != nil)
      guard scan || !paths.isEmpty else { continue }
      let token = cursor[r.id] ?? 0
      meters[r.id] = Meter()
      issues[r.id] = nil
      jobs[r.id] = Task {
        let work = Work(route: r, drive: d, volume: v, db: db) { [weak self] phase, n in
          Task { @MainActor in self?.meters[r.id]?.add(phase, n) }
        }
        do {
          try await work.run(scan ? nil : paths)
          UserDefaults.standard.set(String(token), forKey: r.id)
          if scan { UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "scan" + r.id) }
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
          issues[r.id] = error.localizedDescription
          UserDefaults.standard.removeObject(forKey: r.id)
        }
        jobs[r.id] = nil
        meters[r.id] = nil
        reload()
      }
    }
  }
  func status(_ r: Route) -> String {
    if let m = meters[r.id] { return m.phase }
    if let issue = issues[r.id] { return issue }
    if full.contains(r.id) || pending[r.id]?.isEmpty == false { return "Pending" }
    if volume(r.drive) == nil { return "Offline" }
    if let d = drive(r.drive), volume(r.drive)?.valid(d.marker) != true {
      return "Check drive identity"
    }
    return "Up to date"
  }
  func sync() {
    full.formUnion(config.routes.map(\.id))
    paused = false
    refresh()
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
  func clean(_ selected: [Entry]) {
    guard !busy, meters.isEmpty else {
      notice = "Wait for active transfers to finish."
      return
    }
    busy = true
    let mapping = config.routes
    let drives = config.drives
    let online = volumes
    Task {
      defer {
        busy = false
        sync()
      }
      do {
        try await Task.detached {
          for (key, items) in Dictionary(grouping: selected, by: \.route) {
            guard let r = mapping.first(where: { $0.id == key }),
              let d = drives.first(where: { $0.id == r.drive }),
              let v = online.first(where: { $0.id == d.id }), v.valid(d.marker), !r.sensitive
            else { throw Problem("Reconnect the verified drive. Sensitive folders are excluded.") }
            if r.photos {
              try await PhotoEngine.remove(
                ids: items.map(\.path), library: r.url, media: v.root.appending(path: r.target),
                archive: v.root.appending(path: r.archive), root: v.root,
                valid: { v.valid(d.marker) })
            } else {
              for e in items {
                let src = r.url.appending(path: e.path)
                let dst = v.root.appending(path: e.dest)
                guard ordinaryCleanupAllowed(src), src.resolvingSymlinksInPath().path == src.path,
                  dst.resolvingSymlinksInPath().path == dst.path,
                  try relative(src, r.url) == e.path, try relative(dst, v.root) == e.dest,
                  try fingerprint(src) + "|" + fingerprint(dst) == e.stamp
                else { throw Problem("File changed. Sync again.") }
                try Transfer.trash(src, backup: dst, hash: e.hash, valid: { v.valid(d.marker) })
              }
            }
          }
        }.value
        notice = "Removal requested. Space is reclaimed when Trash or Recently Deleted is emptied."
      } catch { notice = error.localizedDescription }
    }
  }
}
