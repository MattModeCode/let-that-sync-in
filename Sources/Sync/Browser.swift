import QuickLook
import QuickLookThumbnailing
import SwiftUI

/// One file on the Mac, with every drive's copy of it.
struct Item: Identifiable, Equatable {
  let id: String  // Path on the Mac, or library path plus asset identifier for Photos.
  let root: String, folder: String, name: String, asset: String
  let bytes: Int64, date: Date, photos: Bool, protected: Bool
  let kind: Kind
  var copies: [Entry]
  var onMac: Bool { copies.contains { $0.status != "Archived" } }
}
enum Kind: String, CaseIterable {
  case photo = "Photos"
  case video = "Videos"
  case other = "Other files"
  init(_ name: String) {
    switch (name as NSString).pathExtension.lowercased() {
    case "jpg", "jpeg", "png", "heic", "heif", "gif", "tif", "tiff", "webp", "bmp", "dng", "cr2",
      "cr3", "nef", "arw", "raf", "orf", "rw2", "gpr":
      self = .photo
    case "mov", "mp4", "m4v", "avi", "mts", "mkv", "webm", "3gp", "insv", "lrv": self = .video
    default: self = .other
    }
  }
}
enum Order: String, CaseIterable {
  case name = "Name"
  case newest = "Newest"
  case oldest = "Oldest"
  case largest = "Largest"
}
struct Folder: Identifiable {
  let id: String
  var count = 0, bytes: Int64 = 0, date = Date.distantPast
  var drives = [String: Int](), ready = [String](), readyBytes: Int64 = 0
  /// Every file here is known and compared, so "all" means all.
  var complete = true
  var cover: Item?
  var name: String { (id as NSString).lastPathComponent }
}

@MainActor final class Library: ObservableObject {
  @Published private(set) var folders = [Folder]()
  @Published private(set) var files = [Item]()
  @Published private(set) var blocked = [String: String]()
  @Published private(set) var drives = [Drive]()
  @Published private(set) var selectedBytes: Int64 = 0
  @Published private(set) var picked = [String: Int]()
  @Published var selection = Set<String>() { didSet { count() } }
  @Published var required: Set<String> {
    didSet {
      UserDefaults.standard.set(Array(required), forKey: "requiredDrives")
      rebuild()
    }
  }
  @Published var folder: String? { didSet { rebuild() } }
  @Published var search = "" { didSet { if search != oldValue { rebuild() } } }
  @Published var kind: Kind? { didSet { rebuild() } }
  @Published var order = Order.name { didSet { rebuild() } }
  /// A drive identifier, or "!" plus one for files that are missing from it.
  @Published var drive = "" { didSet { rebuild() } }
  var items = [Item]() { didSet { rebuild() } }
  var cleaning = false { didSet { if cleaning != oldValue { rebuild() } } }
  private var roots = [String: URL](), routes = [String: Route]()
  /// Routes compared with their drive, and whether nothing was left unread. Absent means unchecked.
  private var coverage = [String: Bool]()
  @Published private(set) var held = [String: String]()

  init() {
    required = Set(UserDefaults.standard.stringArray(forKey: "requiredDrives") ?? [])
  }
  func update(_ config: Settings, _ volumes: [Volume]) {
    drives = config.drives
    routes = Dictionary(uniqueKeysWithValues: config.routes.map { ($0.id, $0) })
    roots = Dictionary(volumes.map { ($0.id, $0.root) }, uniquingKeysWith: { a, _ in a })
    let ids = Set(drives.map(\.id))
    // Start strict: a file must be on every drive until the user says otherwise.
    let kept = required.intersection(ids)
    if kept != required || kept.isEmpty { required = kept.isEmpty ? ids : kept } else { rebuild() }
  }

  func cover(_ coverage: [String: Bool], _ held: [String: String]) {
    guard coverage != self.coverage || held != self.held else { return }
    self.coverage = coverage
    self.held = held
    if cleaning { rebuild() }
  }
  /// Folders on the chosen drives that cannot be offered yet, grouped by the reason.
  var waiting: [(reason: String, folders: String)] {
    Dictionary(
      grouping: held.keys.compactMap { routes[$0] }.filter {
        required.contains($0.drive) && !$0.sensitive && online($0.drive)
      }, by: { held[$0.id] ?? "" }
    ).map { ($0, Set($1.map(\.url.lastPathComponent)).sorted().formatted(.list(type: .and))) }
      .sorted { $0.reason < $1.reason }
  }

  private nonisolated(unsafe) static var packages = [String: Bool]()
  private nonisolated static let packagesLock = NSLock()
  private nonisolated static func inPackage(_ folder: String) -> Bool {
    if folder.count < 2 { return false }
    if let known = packages[folder] { return known }
    let url = URL(fileURLWithPath: folder)
    let result =
      (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) == true
      || inPackage((folder as NSString).deletingLastPathComponent)
    packages[folder] = result
    return result
  }
  nonisolated static func build(_ rows: [Entry], _ routes: [Route]) -> [Item] {
    packagesLock.lock()
    defer { packagesLock.unlock() }
    let table = Dictionary(uniqueKeysWithValues: routes.map { ($0.id, $0) })
    let sources = Set(routes.map(\.source)).sorted()
    var top = [String: String]()
    for s in sources { top[s] = sources.first { s == $0 || s.hasPrefix($0 + "/") } }
    var index = [String: Int](minimumCapacity: rows.count)
    var result = [Item]()
    for e in rows {
      guard let r = table[e.route], !e.path.hasSuffix(".DS_Store") else { continue }
      let id = r.source + "/" + e.path
      if let i = index[id] {
        result[i].copies.append(e)
        continue
      }
      let shown = r.photos ? e.dest : id
      var folder = (shown as NSString).deletingLastPathComponent
      if r.photos {
        // Exports live in target/year/month/item/file. Browse them by month.
        folder =
          r.source + "/"
          + (folder as NSString).deletingLastPathComponent.dropFirst(r.target.count + 1)
      }
      let name = (shown as NSString).lastPathComponent
      index[id] = result.count
      result.append(
        Item(
          id: id, root: top[r.source] ?? r.source, folder: folder, name: name, asset: e.path,
          bytes: e.bytes, date: r.photos ? e.date : modified(e.stamp) ?? e.date, photos: r.photos,
          protected: r.sensitive
            || (!r.photos
              && (requiresProtection(id) || id.contains("/Library/") || inPackage(folder))),
          kind: Kind(name), copies: [e]))
    }
    return result
  }
  nonisolated static func modified(_ stamp: String) -> Date? {
    guard let start = stamp.range(of: "tv_sec: ") else { return nil }
    return Double(stamp[start.upperBound...].prefix { $0.isNumber || $0 == "-" }).map {
      Date(timeIntervalSince1970: $0)
    }
  }

  func copy(_ item: Item, on drive: String) -> Entry? {
    let all = item.copies.filter { routes[$0.route]?.drive == drive }
    return all.first { $0.status == "Verified" } ?? all.first
  }
  func holds(_ item: Item, _ drive: String) -> Bool {
    ["Verified", "Archived"].contains(copy(item, on: drive)?.status)
  }
  func online(_ drive: String) -> Bool { roots[drive] != nil }
  /// Why a file cannot be removed from the Mac yet, or nil when every chosen drive has it.
  func blocker(_ item: Item) -> String? {
    if item.protected { return "Protected" }
    if required.isEmpty { return "Choose a drive" }
    var hash: String?
    var offline: String?
    var unchecked: String?
    for d in drives where required.contains(d.id) {
      guard let e = copy(item, on: d.id), e.status == "Verified" else { return "Not on " + d.name }
      if roots[d.id] == nil { offline = d.name + " is disconnected" }
      if coverage[e.route] == nil { unchecked = held[e.route] ?? "Not checked yet" }
      if let hash, hash != e.hash { return "Copies differ" }
      hash = e.hash
    }
    return offline ?? unchecked
  }
  func url(_ item: Item) -> URL? {
    if item.onMac && !item.photos { return URL(fileURLWithPath: item.id) }
    return drives.lazy.compactMap { d in
      self.holds(item, d.id) ? self.location(item, on: d.id) : nil
    }.first
  }
  func location(_ item: Item, on drive: String) -> URL? {
    guard let root = roots[drive], let e = copy(item, on: drive) else { return nil }
    return root.appending(path: e.dest)
  }

  private func rebuild() {
    let query = search.lowercased()
    let prefix = folder.map { $0 + "/" }
    let skip = prefix?.utf8.count ?? 0
    var groups = [String: Folder]()
    var list = [Item]()
    var reasons = [String: String]()
    for item in items {
      if cleaning && !item.onMac { continue }
      if let kind, item.kind != kind { continue }
      if drive.hasPrefix("!") {
        if holds(item, String(drive.dropFirst())) { continue }
      } else if !drive.isEmpty, !holds(item, drive) {
        continue
      }
      var child: String? = item.root
      if let prefix {
        if item.folder == folder {
          child = nil
        } else if item.folder.hasPrefix(prefix) {
          child =
            prefix
            + String(decoding: item.folder.utf8.dropFirst(skip).prefix { $0 != 47 }, as: UTF8.self)
        } else {
          continue
        }
      }
      if !query.isEmpty {
        guard item.id.lowercased().contains(query) || item.name.lowercased().contains(query) else {
          continue
        }
        child = nil
      }
      let reason = cleaning ? blocker(item) : nil
      guard let child else {
        list.append(item)
        reasons[item.id] = reason
        continue
      }
      var group = groups[child] ?? Folder(id: child)
      group.count += 1
      group.bytes += item.bytes
      group.date = max(group.date, item.date)
      if group.cover == nil || (group.cover?.kind != .photo && item.kind == .photo) {
        group.cover = item
      }
      for d in drives where holds(item, d.id) { group.drives[d.id, default: 0] += 1 }
      if cleaning,
        item.copies.contains(where: {
          coverage[$0.route] != true && required.contains(routes[$0.route]?.drive ?? "")
        })
      {
        group.complete = false
      }
      if cleaning && reason == nil {
        group.ready.append(item.id)
        group.readyBytes += item.bytes
      }
      groups[child] = group
    }
    func sorted<T>(_ all: [T], _ key: (T) -> (String, Date, Int64)) -> [T] {
      all.map { ($0, key($0)) }.sorted {
        let (a, b) = ($0.1, $1.1)
        switch order {
        case .newest where a.1 != b.1: return a.1 > b.1
        case .oldest where a.1 != b.1: return a.1 < b.1
        case .largest where a.2 != b.2: return a.2 > b.2
        default: return a.0.localizedStandardCompare(b.0) == .orderedAscending
        }
      }.map(\.0)
    }
    folders = sorted(Array(groups.values)) {
      ($0.name, $0.date, cleaning ? $0.readyBytes : $0.bytes)
    }
    files = sorted(list) { ($0.name, $0.date, $0.bytes) }
    blocked = reasons
    if cleaning {
      let safe = Set(items.lazy.filter { $0.onMac && self.blocker($0) == nil }.map(\.id))
      if !selection.isSubset(of: safe) { selection.formIntersection(safe) } else { count() }
    }
  }
  private func count() {
    selectedBytes =
      selection.isEmpty
      ? 0 : items.reduce(0) { selection.contains($1.id) ? $0 + $1.bytes : $0 }
    picked =
      selection.isEmpty
      ? [:]
      : Dictionary(
        uniqueKeysWithValues: folders.map { f in
          (f.id, f.ready.reduce(0) { selection.contains($1) ? $0 + 1 : $0 })
        })
  }
  var ready: [String] {
    folders.flatMap(\.ready) + files.filter { blocked[$0.id] == nil }.map(\.id)
  }
}

@MainActor enum Thumbnails {
  static let cache: NSCache<NSURL, NSImage> = {
    let cache = NSCache<NSURL, NSImage>()
    cache.totalCostLimit = 256 << 20
    return cache
  }()
  static func load(_ url: URL) async -> NSImage? {
    if let hit = cache.object(forKey: url as NSURL) { return hit }
    // Skip cells that are only flying past while scrolling.
    try? await Task.sleep(for: .milliseconds(60))
    if Task.isCancelled { return nil }
    let request = QLThumbnailGenerator.Request(
      fileAt: url, size: CGSize(width: 160, height: 160), scale: 2, representationTypes: .all)
    let image = await withTaskCancellationHandler {
      try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).nsImage
    } onCancel: {
      QLThumbnailGenerator.shared.cancel(request)
    }
    if let image {
      cache.setObject(
        image, forKey: url as NSURL, cost: Int(image.size.width * image.size.height * 16))
    }
    return image
  }
}
struct Thumbnail: View {
  let url: URL?, kind: Kind
  @State private var image: NSImage?
  var body: some View {
    Rectangle().fill(.quaternary)
      .overlay {
        if let image {
          Image(nsImage: image).resizable().aspectRatio(
            contentMode: kind == .other ? .fit : .fill)
        } else {
          Image(systemName: kind == .video ? "film" : kind == .photo ? "photo" : "doc")
            .font(.title2).foregroundStyle(.secondary)
        }
      }
      .clipped()
      .task(id: url) {
        guard let url else { return }
        image = await Thumbnails.load(url)
      }
  }
}

/// Files and Free up storage share this view. It observes only the library, so sync progress
/// never redraws the grid.
struct Browser: View {
  let model: Model
  let cleaning: Bool
  @ObservedObject var library: Library
  @State private var preview: URL?
  @State private var previews = [URL]()
  @State private var confirm = false
  private let columns = [GridItem(.adaptive(minimum: 150, maximum: 210), spacing: 14)]
  private let wide = [GridItem(.adaptive(minimum: 270), spacing: 12)]

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      if cleaning { rule }
      controls
      path
      ScrollView {
        LazyVGrid(columns: wide, spacing: 12) {
          ForEach(library.folders) { card($0) }
        }
        if !library.folders.isEmpty && !library.files.isEmpty { Divider().padding(.vertical, 8) }
        LazyVGrid(columns: columns, spacing: 14) {
          ForEach(library.files) { cell($0) }
        }
        if library.folders.isEmpty && library.files.isEmpty {
          ContentUnavailableView(
            library.items.isEmpty ? "No files yet" : "No matching files",
            systemImage: "photo.on.rectangle.angled",
            description: Text(
              library.items.isEmpty
                ? "Add a folder from Drives and sync it." : "Change the search or filters."))
        }
      }.id(library.folder)
      if cleaning { footer }
    }
    .quickLookPreview($preview, in: previews)
    .onAppear {
      library.cleaning = cleaning
      if cleaning { model.check() }
    }
    .onChange(of: library.required) { if cleaning { model.check() } }
    .onChange(of: cleaning) { _, on in
      preview = nil
      library.cleaning = on
      if on { model.check() }
    }
    .sheet(isPresented: $confirm) { ConfirmRemoval(model: model, library: library) }
  }
  var rule: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Text("Only offer files that are on")
        ForEach(library.drives) { d in
          Toggle(
            isOn: Binding(
              get: { library.required.contains(d.id) },
              set: { on in
                if on { library.required.insert(d.id) } else { library.required.remove(d.id) }
              })
          ) {
            Label(
              d.name + (library.online(d.id) ? "" : " (disconnected)"),
              systemImage: library.required.contains(d.id)
                ? "checkmark.circle.fill" : "externaldrive")
          }.toggleStyle(.button)
            .disabled(library.required == [d.id])  // At least one drive must hold a copy.
        }
      }
      if library.required.count == 1 {
        Label(
          "Only one copy is guaranteed to remain. If that drive fails, the files are gone.",
          systemImage: "exclamationmark.triangle.fill"
        ).font(.callout).foregroundStyle(.orange)
      }
      ForEach(library.waiting, id: \.reason) { group in
        Label(group.folders + ": " + group.reason, systemImage: "hourglass")
          .font(.callout).foregroundStyle(.secondary)
      }
    }
  }
  var controls: some View {
    HStack {
      TextField("Search this folder", text: $library.search).textFieldStyle(.roundedBorder)
        .frame(minWidth: 140)
      Picker("Type", selection: $library.kind) {
        Text("All types").tag(Kind?.none)
        ForEach(Kind.allCases, id: \.self) { Text($0.rawValue).tag(Kind?.some($0)) }
      }
      Picker("Drive", selection: $library.drive) {
        Text("Any drive").tag("")
        ForEach(library.drives) { Text("On " + $0.name).tag($0.id) }
        ForEach(library.drives) { Text("Not on " + $0.name).tag("!" + $0.id) }
      }
      Picker("Sort", selection: $library.order) {
        ForEach(Order.allCases, id: \.self) { Text($0.rawValue).tag($0) }
      }
    }.labelsHidden().fixedSize(horizontal: false, vertical: true)
  }
  /// Folders from the synced root down to the open one.
  var trail: [String] {
    guard let folder = library.folder else { return [] }
    let root =
      library.items.first { $0.folder == folder || $0.folder.hasPrefix(folder + "/") }?.root
      ?? folder
    var result = [folder]
    while let last = result.last, last.hasPrefix(root + "/") {
      result.append((last as NSString).deletingLastPathComponent)
    }
    return result.reversed()
  }
  var path: some View {
    HStack(spacing: 6) {
      Button("All folders") { library.folder = nil }.disabled(library.folder == nil)
      ForEach(trail, id: \.self) { step in
        Image(systemName: "chevron.right").foregroundStyle(.secondary).font(.caption)
        Button((step as NSString).lastPathComponent) { library.folder = step }
          .disabled(step == library.folder)
      }
      Spacer()
      if cleaning {
        let ready = library.ready
        let all = !ready.isEmpty && library.selection.isSuperset(of: ready)
        Button(all ? "Deselect all here" : "Select all here") {
          if all { library.selection.subtract(ready) } else { library.selection.formUnion(ready) }
        }.disabled(ready.isEmpty)
      }
    }.buttonStyle(.link).lineLimit(1)
  }
  func card(_ f: Folder) -> some View {
    let chosen = library.picked[f.id] ?? 0
    return HStack(spacing: 12) {
      if cleaning {
        Button {
          if chosen == f.ready.count {
            library.selection.subtract(f.ready)
          } else {
            library.selection.formUnion(f.ready)
          }
        } label: {
          Image(
            systemName: chosen == 0
              ? "circle" : chosen == f.ready.count ? "checkmark.circle.fill" : "minus.circle.fill"
          ).font(.title2).foregroundStyle(chosen > 0 ? Color.accentColor : .secondary)
        }.buttonStyle(.plain).disabled(f.ready.isEmpty)
          .accessibilityLabel((chosen == 0 ? "Select " : "Deselect ") + f.name)
      }
      Button {
        library.folder = f.id
      } label: {
        HStack(spacing: 12) {
          Thumbnail(url: f.cover.flatMap(library.url), kind: f.cover?.kind ?? .other)
            .frame(width: 58, height: 58).clipShape(RoundedRectangle(cornerRadius: 8))
          VStack(alignment: .leading, spacing: 3) {
            Label(f.name, systemImage: "folder.fill").font(.headline).lineLimit(1)
            Text("\(f.count.formatted()) files · \(size(f.bytes))").foregroundStyle(.secondary)
            if cleaning {
              Text(
                f.ready.count == f.count && f.complete
                  ? "All ready to delete"
                  : f.ready.isEmpty
                    ? "Nothing ready to delete yet"
                    : "\(f.ready.count.formatted()) of \(f.count.formatted()) ready to delete · \(size(f.readyBytes))"
                      + (f.complete ? "" : " · folder not fully checked")
              ).font(.caption).foregroundStyle(f.ready.isEmpty ? Color.secondary : .green)
            }
            HStack(spacing: 8) {
              ForEach(library.drives) { d in
                let n = f.drives[d.id] ?? 0
                Label(
                  n == f.count || n == 0 ? d.name : "\(d.name) \(n.formatted())",
                  systemImage: n == f.count
                    ? "checkmark.circle.fill" : n == 0 ? "xmark.circle" : "circle.lefthalf.filled"
                ).foregroundStyle(n == f.count ? Color.green : n == 0 ? .secondary : .orange)
                  .help("\(n.formatted()) of \(f.count.formatted()) files are on \(d.name)")
              }
            }.font(.caption).lineLimit(1)
          }
          Spacer(minLength: 0)
        }.contentShape(Rectangle())
      }.buttonStyle(.plain)
    }.padding(12).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
  }
  func cell(_ item: Item) -> some View {
    let reason = library.blocked[item.id]
    let chosen = library.selection.contains(item.id)
    return VStack(alignment: .leading, spacing: 4) {
      Button {
        previews = library.files.compactMap(library.url)
        preview = library.url(item)
      } label: {
        Thumbnail(url: library.url(item), kind: item.kind)
          .aspectRatio(1, contentMode: .fit)
          .clipShape(RoundedRectangle(cornerRadius: 10))
          .overlay(
            RoundedRectangle(cornerRadius: 10).strokeBorder(
              chosen ? Color.accentColor : .clear, lineWidth: 3)
          )
          .overlay(alignment: .bottomTrailing) {
            if item.kind == .video {
              Image(systemName: "play.circle.fill").font(.title2)
                .foregroundStyle(.white, .black.opacity(0.5)).padding(6)
            }
          }
          .opacity(cleaning && reason != nil ? 0.5 : 1)
      }.buttonStyle(.plain).accessibilityLabel("Preview " + item.name)
        .overlay(alignment: .topLeading) {
          if cleaning && reason == nil {
            Button {
              if chosen {
                library.selection.remove(item.id)
              } else {
                library.selection.insert(item.id)
              }
            } label: {
              Image(systemName: chosen ? "checkmark.circle.fill" : "circle").font(.title2)
                .foregroundStyle(.white, chosen ? Color.accentColor : .black.opacity(0.45))
                .background(.black.opacity(chosen ? 0 : 0.35), in: Circle())
                .padding(8).contentShape(Rectangle())
            }.buttonStyle(.plain)
              .accessibilityLabel((chosen ? "Deselect " : "Select ") + item.name)
          }
        }
      Text(item.name).lineLimit(1).truncationMode(.middle).help(item.id)
      Text(size(item.bytes) + (item.onMac ? "" : " · Drive only")).font(.caption)
        .foregroundStyle(.secondary)
      if let reason {
        Text(reason).font(.caption).foregroundStyle(.orange).lineLimit(1)
      }
      HStack(spacing: 6) {
        ForEach(library.drives) { d in
          if let e = library.copy(item, on: d.id) {
            let safe = library.holds(item, d.id)
            Label(
              d.name,
              systemImage: safe
                ? "checkmark.circle.fill"
                : e.status == "Pending" ? "clock" : "exclamationmark.triangle.fill"
            ).foregroundStyle(safe ? .green : .orange)
              .help(safe ? "Checked \(e.date.formatted())" : e.status)
          }
        }
      }.font(.caption2).lineLimit(1)
    }
    .contextMenu {
      if item.onMac && !item.photos {
        Button("Show on Mac") { show(URL(fileURLWithPath: item.id)) }
      }
      ForEach(library.drives.filter { library.holds(item, $0.id) }) { d in
        Button("Show on " + d.name) { library.location(item, on: d.id).map(show) }
          .disabled(!library.online(d.id))
      }
    }
  }
  func show(_ url: URL) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
  var footer: some View {
    HStack {
      Text(
        library.selection.isEmpty
          ? "Select folders or files to delete from this Mac."
          : "\(library.selection.count.formatted()) selected · \(size(library.selectedBytes))"
      ).font(.headline)
      Spacer()
      Button("Clear") { library.selection = [] }.disabled(library.selection.isEmpty)
      Button("Check and delete…", role: .destructive) { confirm = true }
        .buttonStyle(.borderedProminent).tint(.red).disabled(library.selection.isEmpty)
    }
  }
}

struct ConfirmRemoval: View {
  let model: Model
  @ObservedObject var library: Library
  @AppStorage("deletePermanently") private var permanently = true
  @Environment(\.dismiss) private var dismiss
  var body: some View {
    let chosen = library.items.filter { library.selection.contains($0.id) }
    let names = library.drives.filter { library.required.contains($0.id) }.map(\.name)
    let list = names.formatted(.list(type: .and))
    VStack(alignment: .leading, spacing: 14) {
      Text("Delete \(chosen.count.formatted()) files from this Mac?").font(.title2.bold())
      Text(
        "\(size(library.selectedBytes)). Before each file is deleted, the app reads it in full and compares it with the copy on \(list). Anything that doesn’t match stays on your Mac. The copies on your drives are never deleted."
      ).fixedSize(horizontal: false, vertical: true)
      if chosen.contains(where: { !$0.photos }) {
        Picker("", selection: $permanently) {
          Text("Delete permanently and free the space now. This can’t be undone.").tag(true)
          Text("Move to Trash. The space is freed when you empty it.").tag(false)
        }.pickerStyle(.radioGroup).labelsHidden()
      }
      if chosen.contains(where: \.photos) {
        Text(
          "Items from the Photos app go to Recently Deleted. With iCloud Photos on, they are also removed from your other devices."
        ).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
      }
      if names.count == 1 {
        Label("\(list) will hold the only copy.", systemImage: "exclamationmark.triangle.fill")
          .foregroundStyle(.orange)
      }
      HStack {
        Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        Spacer()
        Button("Check and delete", role: .destructive) {
          dismiss()
          model.clean(chosen, on: library.required, permanently: permanently)
        }
      }
    }.padding(22).frame(width: 500)
  }
}

struct RemovalProgress: View {
  @ObservedObject var model: Model
  let state: Removal
  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      if state.finished {
        Text("Deleted \(state.removed.formatted()) files · \(size(state.bytes))").font(
          .title2.bold())
        Text(
          state.permanent
            ? "This Mac now has \(size(state.free)) free. macOS can hold some of the space in Time Machine snapshots for up to a day."
            : "Empty the Trash to free the space."
        ).fixedSize(horizontal: false, vertical: true)
        if state.photos { Text("Empty Recently Deleted in Photos to free that space.") }
        if !state.kept.isEmpty {
          Text("\(state.kept.count.formatted()) kept on your Mac").font(.headline)
          List(Array(state.kept.enumerated()), id: \.offset) { _, item in
            VStack(alignment: .leading) {
              Text(item.name)
              Text(item.reason).font(.caption).foregroundStyle(.secondary)
            }
          }.frame(height: 200)
        }
        HStack {
          Spacer()
          Button("Done") { model.removal = nil }.keyboardShortcut(.defaultAction)
        }
      } else {
        Text("Checking and deleting").font(.title2.bold())
        ProgressView(value: Double(state.done), total: Double(max(1, state.total)))
        Text(
          "\(state.done.formatted()) of \(state.total.formatted()) files · \(size(state.bytes)) deleted"
        ).monospacedDigit()
        HStack {
          Spacer()
          Button("Stop") { model.stopCleaning() }
        }
      }
    }.padding(22).frame(width: 480).interactiveDismissDisabled()
  }
}
