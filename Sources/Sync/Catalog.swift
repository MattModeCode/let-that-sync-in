import Foundation
import SQLite3

struct Problem: LocalizedError {
  let errorDescription: String?
  init(_ text: String) { errorDescription = text }
}
let fm = FileManager.default
let support = URL.applicationSupportDirectory.appending(path: "app.letthatsyncin.mac")
struct Drive: Identifiable, Codable {
  var id: String, name: String, marker: String
}
struct Route: Identifiable, Codable {
  var id = UUID().uuidString
  var drive: String, source: String, target: String
  var photos = false, sensitive = false
  var archive = "PhotosBackup/Photos Library.photoslibrary"
  var url: URL { URL(fileURLWithPath: source) }
}
struct Settings: Codable {
  var drives = [Drive](), routes = [Route]()
}
struct Entry: Identifiable, Hashable {
  var route: String, path: String, dest: String, stamp: String, hash: String, bytes: Int64,
    date: Date, status: String
  var id: String { route + "/" + path }
}
final class Catalog: @unchecked Sendable {
  private var db: OpaquePointer?
  private let lock = NSLock()
  init(_ url: URL) throws {
    guard sqlite3_open(url.path, &db) == SQLITE_OK else { throw Problem("Cannot open catalogue") }
    try run("PRAGMA journal_mode=WAL")
    try run("PRAGMA synchronous=NORMAL")
    try run(
      "CREATE TABLE IF NOT EXISTS files(route TEXT,path TEXT,dest TEXT,stamp TEXT,hash TEXT,bytes INTEGER,date REAL,status TEXT,PRIMARY KEY(route,path))"
    )
  }
  deinit { sqlite3_close(db) }
  func run(_ sql: String, _ values: [String] = [], row: (OpaquePointer) -> Void = { _ in }) throws {
    lock.lock()
    defer { lock.unlock() }
    var statement: OpaquePointer?
    func failure() -> Problem { Problem(String(cString: sqlite3_errmsg(db))) }
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let s = statement else {
      throw failure()
    }
    defer { sqlite3_finalize(s) }
    for (i, v) in values.enumerated() {
      guard
        sqlite3_bind_text(
          s, Int32(i + 1), v, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK
      else { throw failure() }
    }
    while true {
      switch sqlite3_step(s) {
      case SQLITE_ROW: row(s)
      case SQLITE_DONE: return
      default: throw failure()
      }
    }
  }
  func put(_ e: Entry) throws {
    try run(
      "INSERT OR REPLACE INTO files VALUES(?,?,?,?,?,?,?,?)",
      [
        e.route, e.path, e.dest, e.stamp, e.hash, String(e.bytes),
        String(e.date.timeIntervalSince1970), e.status,
      ])
  }
  func rows(_ whereSQL: String = "", _ values: [String] = []) throws -> [Entry] {
    var result = [Entry]()
    try run("SELECT * FROM files " + whereSQL, values) { s in
      func str(_ n: Int32) -> String { String(cString: sqlite3_column_text(s, n)) }
      result.append(
        Entry(
          route: str(0), path: str(1), dest: str(2), stamp: str(3), hash: str(4),
          bytes: sqlite3_column_int64(s, 5),
          date: Date(timeIntervalSince1970: sqlite3_column_double(s, 6)), status: str(7)))
    }
    return result
  }
}
func fingerprint(_ u: URL) throws -> String {
  var st = stat()
  guard lstat(u.path, &st) == 0 else { throw Problem("Cannot inspect " + u.path) }
  return "\(st.st_dev):\(st.st_ino):\(st.st_size):\(st.st_mtimespec):\(st.st_ctimespec)"
}
func relative(_ child: URL, _ root: URL) throws -> String {
  let prefix = root.standardizedFileURL.path + "/"
  let path = child.standardizedFileURL.path
  guard path.hasPrefix(prefix),
    !path.dropFirst(prefix.count).lowercased().hasPrefix(".letthatsyncin")
  else { throw Problem("Choose a directory inside the registered drive") }
  return String(path.dropFirst(prefix.count))
}
func overlaps(_ a: String, _ b: String) -> Bool {
  let x = a.lowercased() + "/"
  let y = b.lowercased() + "/"
  return x.hasPrefix(y) || y.hasPrefix(x)
}
func requiresProtection(_ path: String) -> Bool {
  let components = Set(path.lowercased().split(separator: "/"))
  return !components.isDisjoint(with: [
    ".ssh", ".gnupg", "keychains", ".aws", ".ollama", "huggingface",
  ])
}
func isPhotosPath(_ path: String) -> Bool {
  path.lowercased().split(separator: "/").contains { $0.hasSuffix(".photoslibrary") }
}
func ordinaryCleanupAllowed(_ url: URL) -> Bool {
  guard !requiresProtection(url.path), !isPhotosPath(url.path),
    !url.path.contains("/Library/"), url.path.hasPrefix(fm.homeDirectoryForCurrentUser.path + "/"),
    let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
    info.isRegularFile == true, info.isSymbolicLink == false
  else { return false }
  var ancestor = url.deletingLastPathComponent()
  while ancestor.path != "/" {
    guard (try? ancestor.resourceValues(forKeys: [.isPackageKey]).isPackage) == false else {
      return false
    }
    ancestor.deleteLastPathComponent()
  }
  return true
}

func displayPath(_ path: String) -> String {
  let home = fm.homeDirectoryForCurrentUser.path
  if path == home { return "~" }
  return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
}
