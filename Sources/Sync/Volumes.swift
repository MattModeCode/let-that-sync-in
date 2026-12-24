import AppKit
import IOKit

struct Volume: Identifiable {
  let id: String
  let root: URL
  let name: String
  let physical: String
  let free: Int64
  let encrypted: Bool
  let ssd: Bool
  let format: String
  let linkMbps: Int?
  private let device: dev_t
  private static let file = ".LetThatSyncIn-ID"
  private typealias Info = [String: Any]

  private static func disk(_ arguments: String...) -> Info? {
    let process = Process()
    let pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
    process.arguments = arguments
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    do {
      try process.run()
      let data = pipe.fileHandleForReading.readDataToEndOfFile()
      process.waitUntilExit()
      guard process.terminationStatus == 0 else { return nil }
      return try PropertyListSerialization.propertyList(from: data, format: nil) as? Info
    } catch { return nil }
  }

  // Match the physical BSD disk, not a USB product name or the APFS container.
  private static func hardware(_ bsd: String) -> (Int?, Bool?) {
    var entry = IOServiceGetMatchingService(
      kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, bsd))
    var speed: Int?
    var solid: Bool?
    while entry != 0 {
      let current = entry
      defer { IOObjectRelease(current) }
      func property(_ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, nil, 0)?.takeRetainedValue()
      }
      if let device = property("Device Characteristics") as? Info {
        if let medium = device["Medium Type"] as? String {
          solid = medium == "Solid State"
        } else if (device["Product Name"] as? String)?.contains("SSD") == true {
          solid = true  // Samsung's T series omits the medium type.
        }
      }
      if IOObjectConformsTo(entry, "IOUSBHostDevice") != 0,
        let code = property("Device Speed") as? Int
      {
        speed = [1: 12, 2: 480, 3: 5000, 4: 10000, 5: 20000][code]
        break
      }
      var parent: io_registry_entry_t = 0
      guard IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS else {
        break
      }
      entry = parent
    }
    return (speed, solid)
  }

  static func discover() -> [Volume] {
    guard let disks = disk("list", "-plist", "external", "physical")?["WholeDisks"] as? [String],
      !disks.isEmpty
    else { return [] }
    let containers = disk("apfs", "list", "-plist")?["Containers"] as? [Info] ?? []
    let volumes = containers.flatMap { $0["Volumes"] as? [Info] ?? [] }
    let urls =
      FileManager.default.mountedVolumeURLs(
        includingResourceValuesForKeys: [.volumeIsLocalKey],
        options: [.skipHiddenVolumes]) ?? []
    var found = [Volume]()
    let mounted = urls.filter { $0.deletingLastPathComponent().path == "/Volumes" }
    // Each query can take seconds on a slow drive, so ask about all of them at once.
    let details = parallelMap(mounted) { disk("info", "-plist", $0.path) }
    for (url, info) in zip(mounted, details) {
      var st = stat()
      guard let info,
        (try? url.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == true,
        lstat(url.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR,
        info["Internal"] as? Bool == false, info["WritableVolume"] as? Bool == true,
        info["MountPoint"] as? String == url.path,
        let bsd = info["DeviceIdentifier"] as? String,
        let format = info["FilesystemType"] as? String,
        let parent = info["ParentWholeDisk"] as? String ?? info["DeviceIdentifier"] as? String
      else { continue }
      var whole = parent
      if format == "apfs" {
        guard let v = volumes.first(where: { $0["DeviceIdentifier"] as? String == bsd }),
          let roles = v["Roles"] as? [String], roles.isEmpty,
          let stores = info["APFSPhysicalStores"] as? [Info], stores.count == 1,
          let store = stores.first?["APFSPhysicalStore"] as? String
        else { continue }
        whole = "disk" + store.dropFirst(4).prefix(while: { $0.isNumber })
      }
      guard disks.contains(whole),
        !FileManager.default.fileExists(atPath: url.appendingPathComponent("Backups.backupdb").path)
      else { continue }
      let (speed, solid) = hardware(whole)
      let smart = info["SMARTDeviceSpecificKeysMayVaryNotGuaranteed"] as? Info
      let hasNVMHealth = smart?["PERCENTAGE_USED"] != nil && smart?["AVAILABLE_SPARE"] != nil
      let uuid = (info["VolumeUUID"] as? String)?.uppercased()
      let id =
        uuid.flatMap { $0.isEmpty ? nil : $0 } ?? readMarker(url, st.st_dev) ?? "pending:\(bsd)"
      let free =
        (try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity
        ?? 0
      found.append(
        Volume(
          id: id, root: url, name: url.lastPathComponent, physical: whole,
          free: Int64(free), encrypted: info["EncryptionThisVolumeProper"] as? Bool == true,
          ssd: info["SolidState"] as? Bool ?? solid ?? hasNVMHealth,
          format: format, linkMbps: speed, device: st.st_dev))
    }
    return unambiguous(found)
  }

  static func unambiguous(_ found: [Volume]) -> [Volume] {
    let groups = Dictionary(grouping: found, by: \.id)
    return found.filter { groups[$0.id]?.count == 1 }
  }

  private static func readMarker(_ url: URL, _ device: dev_t) -> String? {
    let fd = open(
      url.appendingPathComponent(file).path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var st = stat()
    var bytes = [UInt8](repeating: 0, count: 36)
    guard fstat(fd, &st) == 0, st.st_dev == device, st.st_mode & S_IFMT == S_IFREG,
      st.st_size == 36, st.st_nlink == 1, read(fd, &bytes, 36) == 36
    else { return nil }
    return UUID(uuidString: String(decoding: bytes, as: UTF8.self))?.uuidString
  }

  func register() throws -> String {
    guard Self.discover().contains(where: { $0.id == id && $0.device == device && $0.root == root })
    else { throw CocoaError(.fileNoSuchFile) }
    if let marker = Self.readMarker(root, device) { return marker }
    let dir = open(root.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard dir >= 0 else { throw CocoaError(.fileReadNoPermission) }
    defer { close(dir) }
    var st = stat()
    guard fstat(dir, &st) == 0, st.st_dev == device else { throw CocoaError(.fileNoSuchFile) }
    let fd = openat(dir, Self.file, O_WRONLY | O_EXCL | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(fd) }
    let marker = UUID().uuidString
    guard marker.withCString({ write(fd, $0, 36) }) == 36, fsync(fd) == 0, valid(marker)
    else { throw CocoaError(.fileWriteUnknown) }
    return marker
  }

  var mounted: Bool {
    var st = stat()
    return lstat(root.path, &st) == 0 && st.st_mode & S_IFMT == S_IFDIR && st.st_dev == device
  }
  func valid(_ marker: String) -> Bool { mounted && Self.readMarker(root, device) == marker }

  /// Processes holding files open here. macOS hides those of other users and the system.
  func openers() -> [pid_t] {
    var pids = [pid_t](repeating: 0, count: 4096)
    let bytes = proc_listpidspath(
      UInt32(PROC_ALL_PIDS), 0, root.path,
      UInt32(PROC_LISTPIDSPATH_PATH_IS_VOLUME | PROC_LISTPIDSPATH_EXCLUDE_EVTONLY), &pids,
      Int32(pids.count * MemoryLayout<pid_t>.size))
    return Array(pids.prefix(max(0, Int(bytes)) / MemoryLayout<pid_t>.size))
  }
  static func processName(_ pid: pid_t) -> String {
    if let app = NSRunningApplication(processIdentifier: pid)?.localizedName { return app }
    var name = [CChar](repeating: 0, count: 256)
    return proc_name(pid, &name, 256) > 0 ? String(cString: name) : "process \(pid)"
  }
}

#if DEBUG
  extension Volume {
    static func fixture(root: URL, encrypted: Bool) throws -> Volume {
      var st = stat()
      guard lstat(root.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else {
        throw CocoaError(.fileNoSuchFile)
      }
      return Volume(
        id: UUID().uuidString, root: root, name: root.lastPathComponent, physical: "fixture",
        free: 0, encrypted: encrypted, ssd: true, format: "apfs", linkMbps: nil, device: st.st_dev)
    }
  }
#endif
