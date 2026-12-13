import ServiceManagement
import SwiftUI

@main struct LetThatSyncIn: App {
  @StateObject private var model = Model()
  var body: some Scene {
    Window("Let That Sync In", id: "dashboard") {
      Dashboard().environmentObject(model).frame(minWidth: 880, minHeight: 580)
    }
    .defaultSize(width: 1080, height: 720)
    MenuBarExtra(
      "Let That Sync In",
      systemImage: model.meters.isEmpty ? "drop.halffull" : "arrow.triangle.2.circlepath"
    ) { QuickMenu(m: model) }
  }
}
struct QuickMenu: View {
  @Environment(\.openWindow) var open
  @ObservedObject var m: Model
  var body: some View {
    Text("\(m.meters.count) active · \(m.issues.count) issues")
    Button("Open dashboard") {
      open(id: "dashboard")
      NSApp.activate(ignoringOtherApps: true)
    }
    Button("Sync now") { m.sync() }
    Button(m.paused ? "Resume" : "Pause after current transfers") { m.paused.toggle() }
    Divider()
    Button("Quit") { NSApp.terminate(nil) }
  }
}
struct Tide: View {
  var body: some View {
    Canvas { ctx, s in
      for i in 0..<18 {
        var line = Path()
        let y = s.height * 0.5 + CGFloat(i) * 5
        line.move(to: CGPoint(x: 0, y: y))
        line.addCurve(
          to: CGPoint(x: s.width, y: y - 54), control1: CGPoint(x: s.width * 0.46, y: y + 80),
          control2: CGPoint(x: s.width * 0.72, y: y - 140 + CGFloat(i) * 3))
        ctx.stroke(line, with: .color(.cyan.opacity(0.38)), lineWidth: 1.1)
      }
    }.background(
      LinearGradient(
        colors: [
          Color(red: 0.02, green: 0.13, blue: 0.27), Color(red: 0.02, green: 0.33, blue: 0.46),
        ], startPoint: .leading, endPoint: .trailing)
    ).accessibilityHidden(true)
  }
}
struct Dashboard: View {
  @EnvironmentObject var m: Model
  @State var edit: Drive?
  @State var rename = ""
  @State var selection = Set<String>()
  @State var review = [Entry]()
  @State var history = [URL]()
  let titles = ["Overview", "Drives", "Folders", "Files", "Free up space", "History"]
  let icons = [
    "water.waves", "externaldrive", "folder", "doc.text.magnifyingglass", "internaldrive",
    "clock.arrow.circlepath",
  ]
  var body: some View {
    NavigationSplitView {
      List(selection: Binding<Int?>(get: { m.page }, set: { m.page = $0 ?? m.page })) {
        ForEach(titles.indices, id: \.self) { i in
          Label(titles[i], systemImage: icons[i]).tag(i).padding(.vertical, 5)
        }
      }.navigationSplitViewColumnWidth(min: 170, ideal: 195)
        .safeAreaInset(edge: .top) {
          HStack(spacing: 6) {
            Image(nsImage: NSApp.applicationIconImage)
              .resizable().scaledToFit().frame(width: 36, height: 36)
              .accessibilityHidden(true)
            Text("Let That Sync In").font(.headline)
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.horizontal, 12).padding(.vertical, 6)
        }
        .safeAreaInset(edge: .bottom) {
          Toggle(
            "Open at login",
            isOn: Binding(
              get: { m.login },
              set: { on in
                m.attempt {
                  if on {
                    try SMAppService.mainApp.register()
                  } else {
                    try SMAppService.mainApp.unregister()
                  }
                  m.login = SMAppService.mainApp.status == .enabled
                  if on && !m.login { SMAppService.openSystemSettingsLoginItems() }
                }
              })
          ).toggleStyle(.switch).controlSize(.small).padding()
        }
    } detail: {
      VStack(alignment: .leading, spacing: 16) {
        HStack {
          Text(titles[m.page]).font(.largeTitle.bold())
          Spacer()
          Button("Refresh", systemImage: "arrow.clockwise") {
            m.refresh()
            loadHistory()
          }.labelStyle(.iconOnly)
          Button("Sync now", systemImage: "arrow.triangle.2.circlepath") { m.sync() }
            .keyboardShortcut("r").buttonStyle(.borderedProminent)
        }
        if m.page == 3 || m.page == 4 {
          files
        } else {
          ScrollView {
            VStack(alignment: .leading, spacing: 14) {
              switch m.page {
              case 0: overview
              case 1: drives
              case 2: folders
              default: past
              }
            }.frame(maxWidth: .infinity, alignment: .leading)
          }
        }
      }.padding(24).disabled(m.busy)
        .overlay {
          if m.busy {
            ProgressView("Checking files…").padding(24).background(
              .regularMaterial, in: RoundedRectangle(cornerRadius: 16))
          }
        }
    }
    .onChange(of: m.page) { _, p in
      selection = []
      if p != 3 { m.scope = nil }
      m.reload()
      if p == 5 { loadHistory() }
    }
    .alert(
      "Let That Sync In",
      isPresented: Binding(get: { !m.notice.isEmpty }, set: { if !$0 { m.notice = "" } })
    ) {
      Button("OK") { m.notice = "" }
    } message: {
      Text(m.notice)
    }
    .sheet(item: $edit) { d in
      VStack {
        Text("Drive name").font(.headline)
        TextField("Name", text: $rename)
        HStack {
          Button("Cancel") { edit = nil }
          Button("Save") {
            m.attempt {
              var c = m.config
              if let i = c.drives.firstIndex(where: { $0.id == d.id }) {
                c.drives[i].name = rename
                try m.save(c)
              }
              edit = nil
            }
          }.disabled(rename.isEmpty)
        }
      }.padding().frame(width: 320)
    }
    .sheet(isPresented: Binding(get: { !review.isEmpty }, set: { if !$0 { review = [] } })) {
      cleanup
    }
  }
  var overview: some View {
    Group {
      VStack(alignment: .leading, spacing: 9) {
        Label("Let That Sync In", systemImage: "drop.fill").font(.headline)
        Text(
          m.config.drives.isEmpty
            ? "Choose your first drive"
            : m.meters.isEmpty
              ? (m.issues.isEmpty ? "Watching for changes" : "Needs attention")
              : "Syncing \(m.meters.count) folders"
        ).font(.title.bold())
        Text(
          "\(m.volumes.count) available volumes    ·    \(m.config.routes.count) folder assignments"
        )
        if m.config.drives.isEmpty {
          Button("Set up drives") { m.page = 1 }.foregroundStyle(.primary).tint(.white)
        }
      }.foregroundStyle(.white).padding(22).frame(maxWidth: .infinity, alignment: .leading)
        .background(Tide()).clipShape(RoundedRectangle(cornerRadius: 18))
      if m.config.drives.isEmpty { drives } else { folders }
    }
  }
  func panel<Content: View>(@ViewBuilder content: () -> Content) -> some View {
    VStack(alignment: .leading, spacing: 10, content: content).padding(16).frame(
      maxWidth: .infinity, alignment: .leading
    ).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 14))
  }
  var drives: some View {
    Group {
      ForEach(m.config.drives) { d in
        panel {
          HStack {
            Label(d.name, systemImage: "externaldrive.fill").font(.headline)
            Spacer()
            Button("Rename") {
              rename = d.name
              edit = d
            }
            Button("Forget") {
              m.attempt {
                var c = m.config
                c.drives.removeAll { $0.id == d.id }
                try m.save(c)
              }
            }.disabled(m.config.routes.contains { $0.drive == d.id })
          }
          if let v = m.volume(d.id) {
            details(v)
            HStack {
              Button("Add folder") { pick(v, false) }
              Button("Add Photos") { pick(v, true) }
            }
          } else {
            Text("Disconnected").foregroundStyle(.secondary)
          }
        }
      }
      Text("Available drives").font(.title3.bold())
      ForEach(m.volumes.filter { m.drive($0.id) == nil }) { v in
        panel {
          HStack {
            Label(v.name, systemImage: "externaldrive").font(.headline)
            Spacer()
            Button("Add drive") { m.attempt { try m.addDrive(v) } }.buttonStyle(.borderedProminent)
          }
          details(v)
        }
      }
      Text(
        "Connect and unlock a writable external drive. Time Machine volumes are excluded. Adding a drive creates an identification file."
      ).foregroundStyle(.secondary)
    }
  }
  @ViewBuilder func details(_ v: Volume) -> some View {
    Text(
      "\(size(v.free)) free  ·  \(v.format.uppercased())  ·  \(v.encrypted ? "Encrypted":"Encryption unconfirmed")  ·  \(v.linkMbps.map{String($0)+" Mbps"} ?? "Link speed unavailable")"
    )
    if let speed = v.linkMbps, speed <= 480 {
      Label(
        "Slow USB connection. Try a faster cable or direct port.",
        systemImage: "exclamationmark.triangle.fill"
      ).foregroundStyle(.orange)
    }
    if v.format != "apfs" {
      Text("Filename, file size and metadata limits may prevent some copies. Photos requires APFS.")
    }
  }
  func pick(_ v: Volume, _ photo: Bool) {
    let p = NSOpenPanel()
    p.canChooseDirectories = true
    p.canChooseFiles = photo
    p.allowsMultipleSelection = false
    p.message =
      photo
      ? "Choose the System Photo Library. Hidden photos and location data will be exported as readable files. Anyone with access to the drive can see them."
      : "Choose a Mac folder"
    p.directoryURL = photo ? URL.picturesDirectory : URL.homeDirectory
    guard p.runModal() == .OK, let src = p.url else { return }
    if (src.pathExtension.lowercased() == "photoslibrary") != photo {
      m.notice = "Use Add Photos for a System Photo Library."
      return
    }
    let t = NSOpenPanel()
    t.canChooseDirectories = true
    t.canChooseFiles = false
    t.canCreateDirectories = true
    t.directoryURL = v.root
    t.message = "Choose or create a dedicated folder on " + v.name
    if photo && !v.encrypted {
      t.message += ". Encryption unconfirmed. Hidden photos and location data may be exposed."
    }
    guard t.runModal() == .OK, let target = t.url else { return }
    m.attempt {
      let sensitive = requiresProtection(src.path)
      try m.add(
        Route(
          drive: v.id, source: src.path, target: try relative(target, v.root), photos: photo,
          sensitive: sensitive))
    }
  }
  var folders: some View {
    Group {
      HStack {
        Text("Folder coverage").font(.title3.bold())
        Spacer()
        Button("Manage destinations") { m.page = 1 }
      }
      ForEach(Set(m.config.routes.map(\.source)).sorted(), id: \.self) { source in
        panel {
          Button {
            m.search = ""
            m.scope = source
            m.page = 3
            m.reload()
          } label: {
            Label(URL(fileURLWithPath: source).lastPathComponent, systemImage: "folder.fill").font(
              .headline)
          }.buttonStyle(.plain)
          Text(displayPath(source)).foregroundStyle(.secondary).textSelection(.enabled)
          ForEach(m.config.routes.filter { $0.source == source }) { r in
            HStack {
              Text((m.drive(r.drive)?.name ?? "") + " / " + r.target)
              Spacer()
              Text(m.status(r)).foregroundStyle(
                m.issues[r.id] != nil ? Color.orange : Color.primary)
              if m.page == 2 {
                Button("Stop syncing") {
                  m.attempt {
                    var c = m.config
                    c.routes.removeAll { $0.id == r.id }
                    try m.save(c)
                  }
                }
              }
            }
            if let stats = m.summaries[r.id] {
              Text(stats).font(.caption).foregroundStyle(.secondary)
            }
            if let a = m.meters[r.id] {
              if a.total > 0 {
                ProgressView(value: min(1, Double(a.copied + a.verified) / Double(2 * a.total)))
              }
              let remaining = max(0, 2 * a.total - a.copied - a.verified)
              Text(
                "\(a.done)/\(a.count) files · \(size(a.copied)) copied · \(size(a.verified)) checked · \(size(Int64(a.rate)))/s"
              )
              if a.rate > 0 && remaining > 0 {
                Text(
                  "\(size(remaining)) remaining including verification · ~\(Int(Double(remaining)/a.rate)) seconds"
                )
              }
            }
          }
        }
      }
      if m.config.routes.isEmpty {
        Text("Add a folder from Drives. Choose it again for each additional destination.")
      }
    }
  }
  func eligible(_ e: Entry) -> Bool {
    guard e.status == "Verified", let r = m.route(e.route), !r.sensitive, m.volume(r.drive) != nil,
      m.issues[r.id] == nil
    else { return false }
    return r.photos
      || (!requiresProtection(r.source + "/" + e.path) && !isPhotosPath(r.source + "/" + e.path)
        && !e.path.contains(".app/"))
  }
  func location(_ e: Entry) -> String {
    guard let r = m.route(e.route) else { return "Stopped" }
    return (m.drive(r.drive)?.name ?? "") + (m.volume(r.drive) == nil ? " · Offline" : "")
  }
  var files: some View {
    let visible = m.entries.filter { m.route($0.route) != nil }
    let selected = visible.filter { selection.contains($0.id) && eligible($0) }
    return VStack(alignment: .leading) {
      if let scope = m.scope {
        Button("Clear filter · " + displayPath(scope)) {
          m.scope = nil
          m.reload()
        }
      }
      TextField("Search destination paths across all drives", text: $m.search).textFieldStyle(
        .roundedBorder
      ).onChange(of: m.search) { _, _ in m.reload() }
      Text(
        m.page == 4
          ? "All matches · Select one or more rows. Ineligible items are excluded."
          : "Most recent 1,000 matches · One row per drive · Double-click to show in Finder"
      ).foregroundStyle(.secondary)
      List(visible, selection: $selection) { e in
        HStack {
          VStack(alignment: .leading) {
            Text(e.dest).lineLimit(1).truncationMode(.middle)
            Text(location(e) + " · " + e.date.formatted()).foregroundStyle(.secondary)
          }
          Spacer()
          Text(size(e.bytes))
          Text(m.page == 4 && !eligible(e) ? "Excluded" : e.status).foregroundStyle(
            eligible(e) ? .primary : .secondary)
        }.contentShape(Rectangle()).tag(e.id).onTapGesture(count: 2) {
          if let r = m.route(e.route), let v = m.volume(r.drive) {
            NSWorkspace.shared.activateFileViewerSelecting([v.root.appending(path: e.dest)])
          }
        }
      }
      if m.page == 4 {
        HStack {
          Button("Select eligible") { selection = Set(visible.filter(eligible).map(\.id)) }
          Spacer()
          Button("Remove verified files from Mac") { prepare(selected, false) }.disabled(
            !selected.contains { m.route($0.route)?.photos == false })
          Button("Remove synced photos and videos") { prepare(selected, true) }.disabled(
            !selected.contains { m.route($0.route)?.photos == true })
        }
      }
    }
  }
  func prepare(_ list: [Entry], _ photos: Bool) {
    var seen = Set<String>()
    review = list.filter { e in
      guard let r = m.route(e.route), r.photos == photos else { return false }
      return seen.insert(r.source + "/" + e.path).inserted
    }
  }
  func coverage(_ e: Entry) -> String {
    let key = (m.route(e.route)?.source ?? "") + "/" + e.path
    let matching = (m.copies[key] ?? []).filter { $0.hash == e.hash }
    let physical = Set(
      matching.compactMap { item in m.route(item.route).flatMap { m.volume($0.drive)?.physical } })
    return "\(physical.count) connected disks · " + matching.map(location).joined(separator: ", ")
      + " · Recheck on " + location(e)
  }
  var cleanup: some View {
    let photos = review.first.flatMap { m.route($0.route)?.photos } ?? false
    return VStack(alignment: .leading, spacing: 12) {
      Text("Remove \(review.count) items from this Mac?").font(.title2.bold())
      Text(
        "Up to \(size(review.reduce(0){$0+$1.bytes})) · \(selection.count-review.count) excluded or duplicate selections"
      )
      Text(
        "Each item will be checked against one connected copy. A single copy can be lost if its drive fails. Keep two physical backups."
      ).foregroundStyle(.orange)
      List(review) { e in
        VStack(alignment: .leading) {
          Text(e.dest)
          Text(coverage(e)).foregroundStyle(.secondary)
        }
      }
      Text(
        photos
          ? "Photos moves items to Recently Deleted. If iCloud Photos is enabled, removal affects iCloud and all synced devices."
          : "Files move to Trash. Empty Trash yourself to reclaim space.")
      HStack {
        Button("Cancel") { review = [] }.keyboardShortcut(.cancelAction)
        Spacer()
        Button("Verify and remove", role: .destructive) {
          let items = review
          review = []
          m.clean(items)
        }
      }
    }.padding(22).frame(width: 590, height: 480)
  }
  func loadHistory() {
    let drives = m.volumes.filter { m.drive($0.id) != nil }
    Task {
      history = await Task.detached {
        drives.flatMap { v -> [URL] in
          let base = v.root.appending(path: ".LetThatSyncIn/History")
          guard base.resolvingSymlinksInPath().path == base.path,
            let it = fm.enumerator(at: base, includingPropertiesForKeys: [.isRegularFileKey])
          else { return [] }
          return it.compactMap { obj in
            guard let u = obj as? URL,
              (try? u.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            else { return nil }
            return u
          }
        }
      }.value
    }
  }
  var past: some View {
    Group {
      ForEach(Array(m.issues.keys), id: \.self) { key in
        Text(displayPath(m.route(key)?.source ?? "") + " · " + (m.issues[key] ?? ""))
      }
      ForEach(m.volumes.filter { m.drive($0.id) != nil }) { v in
        Button("Show Photos recovery archives on " + v.name) {
          NSWorkspace.shared.open(v.root.appending(path: ".LetThatSyncIn/Photos"))
        }
      }
      if history.isEmpty { Text("No previous file versions on connected drives.") }
      ForEach(history, id: \.self) { file in
        panel {
          Text(file.path).textSelection(.enabled)
          Button("Restore a copy…") {
            let p = NSOpenPanel()
            p.canChooseFiles = false
            p.canChooseDirectories = true
            p.canCreateDirectories = true
            if p.runModal() == .OK, let dir = p.url {
              m.attempt {
                let out = dir.appending(path: file.lastPathComponent)
                try fm.copyItem(at: file, to: out)
                guard fm.contentsEqual(atPath: file.path, andPath: out.path) else {
                  throw Problem("Restored file did not verify")
                }
                NSWorkspace.shared.activateFileViewerSelecting([out])
              }
            }
          }
        }
      }
    }
  }
}
