import AVFoundation
import AppKit
import CryptoKit
import Foundation
import Photos
import UniformTypeIdentifiers
import os

enum PhotoEngine {
  private struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
  }
  struct Entry: Codable, Equatable {
    var size: Int64
    var date: Date
    var inode: UInt64
    var directory: Bool
    var change: Int64
    var nanos: Int64
  }
  private struct Item: Codable {
    var version: Date?
    var primary: String
    var bytes: Int64
    var hashes: [String: String]
    var originals: [String]
    var resources: [String]
    var stamps: [String: String]?
    var rendered = false
  }
  private struct Manifest: Codable {
    var recoveryStamps: [String: String]?
    var generation: String
    var token: Data
    var files: [String: Entry]
    var hashes: [String: String]
    var items: [String: Item]
  }
  private struct Metadata: Codable {
    var id: String
    var captured, modified: Date?
    var favourite, hidden: Bool
    var latitude, longitude, altitude: Double?
    var albums, names: [String]
    var width, height: Int
    var duration: Double
  }
  private static let fm = FileManager.default
  private static func hex(_ digest: SHA256.Digest) -> String {
    digest.map { String(format: "%02x", $0) }.joined()
  }
  private static func hash(_ data: Data) -> String { hex(SHA256.hash(data: data)) }
  private static func digest(_ file: URL) throws -> String {
    let f = try FileHandle(forReadingFrom: file)
    defer { try? f.close() }
    try Transfer.uncache(f)
    var h = SHA256()
    while let block = try f.read(upToCount: 4 << 20), !block.isEmpty {
      try Task.checkCancellation()
      h.update(data: block)
    }
    return hex(h.finalize())
  }
  private static func safe(_ url: URL, _ root: URL) throws {
    let base = root.standardizedFileURL.path
    var cursor = url.standardizedFileURL
    guard cursor.path.hasPrefix(base + "/") else {
      throw Failure("Choose an external destination inside the drive.")
    }
    var volume = stat()
    guard stat(base, &volume) == 0 else { throw Failure("Waiting for drive.") }
    while cursor.path != base {
      var info = stat()
      if lstat(cursor.path, &info) == 0 {
        guard info.st_mode & S_IFMT != S_IFLNK, info.st_dev == volume.st_dev else {
          throw Failure("Unsafe link or nested mount in Photos destination.")
        }
      } else if errno != ENOENT {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
      }
      cursor.deleteLastPathComponent()
    }
  }
  static func inventory(_ library: URL) throws -> [String: Entry] {
    var problem: Error?
    guard
      let list = fm.enumerator(
        at: library, includingPropertiesForKeys: nil,
        errorHandler: { _, e in
          problem = e
          return false
        })
    else {
      throw Failure("Allow access to your local Photos library.")
    }
    var result = [String: Entry]()
    for case let file as URL in list {
      try Task.checkCancellation()
      var info = stat()
      guard lstat(file.path, &info) == 0, [S_IFDIR, S_IFREG].contains(info.st_mode & S_IFMT) else {
        throw Failure(
          "Library contains an inaccessible item or reference. Consolidate referenced files in Photos."
        )
      }
      result[String(file.path.dropFirst(library.path.count + 1))] = Entry(
        size: info.st_size,
        date: Date(
          timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(
            info.st_mtimespec.tv_nsec) / 1e9),
        inode: info.st_ino, directory: info.st_mode & S_IFMT == S_IFDIR,
        change: Int64(info.st_ctimespec.tv_sec), nanos: Int64(info.st_ctimespec.tv_nsec))
    }
    if let problem { throw problem }
    guard result.keys.contains("database/Photos.sqlite") else {
      throw Failure("Select your System Photo Library and grant read access.")
    }
    return result
  }
  private static func check(_ valid: () -> Bool) throws {
    guard valid(), !Task.isCancelled else {
      throw Failure("Photos paused. Reconnect the drive and quit Photos.")
    }
  }
  private static var closed: Bool {
    NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Photos").isEmpty
  }
  private static func store(_ root: URL) -> URL {
    root.appendingPathComponent(".LetThatSyncIn/Photos")
  }
  private static func key(_ library: URL, _ media: URL, _ root: URL) -> String {
    let id =
      (try? root.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString) ?? root.path
    return "photos."
      + hash(Data((id + library.path + String(media.path.dropFirst(root.path.count))).utf8))
  }
  private static func previous(_ key: String, _ root: URL) throws -> Manifest? {
    guard let anchor = UserDefaults.standard.string(forKey: key) else { return nil }
    let file = store(root).appendingPathComponent(anchor + ".json")
    try safe(file, root)
    let data = try Data(contentsOf: file)
    guard hash(data) == anchor else {
      throw Failure("Photos recovery index damaged. Keep the Mac originals.")
    }
    return try JSONDecoder().decode(Manifest.self, from: data)
  }
  private static func snapshot(_ generation: String, _ root: URL) -> URL {
    store(root).appendingPathComponent(generation + "/Library.photoslibrary")
  }
  private static func metadata(_ asset: PHAsset, _ resources: [PHAssetResource]) throws -> Data {
    var albums = [String]()
    PHAssetCollection.fetchAssetCollectionsContaining(asset, with: .album, options: nil)
      .enumerateObjects { album, _, _ in
        albums.append(album.localizedTitle ?? album.localIdentifier)
      }
    let loc = asset.location
    let data = Metadata(
      id: asset.localIdentifier, captured: asset.creationDate, modified: asset.modificationDate,
      favourite: asset.isFavorite, hidden: asset.isHidden, latitude: loc?.coordinate.latitude,
      longitude: loc?.coordinate.longitude, altitude: loc?.altitude, albums: albums.sorted(),
      names: resources.map(\.originalFilename), width: asset.pixelWidth, height: asset.pixelHeight,
      duration: asset.duration)
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    return try encoder.encode(data)
  }
  // PhotoKit serializes these callbacks. Stream originals directly to the external disk.
  private static func stream(
    _ resource: PHAssetResource, _ out: URL?, _ valid: @escaping () -> Bool,
    _ progress: @escaping (String, Int64) -> Void
  ) async throws -> String {
    let file: FileHandle?
    if let out {
      try Data().write(to: out, options: .withoutOverwriting)
      file = try FileHandle(forWritingTo: out)
    } else {
      file = nil
    }
    defer { try? file?.close() }
    var h = SHA256()
    var failure: Error?
    let options = PHAssetResourceRequestOptions()
    options.isNetworkAccessAllowed = false
    // PhotoKit calls back outside the task, where Task.isCancelled is always false.
    let stopped = OSAllocatedUnfairLock(initialState: false)
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        PHAssetResourceManager.default().requestData(
          for: resource, options: options,
          dataReceivedHandler: { data in
            guard failure == nil else { return }
            do {
              try check { !stopped.withLock { $0 } && valid() }
              try file?.write(contentsOf: data)
              h.update(data: data)
              progress("Copying", Int64(data.count))
            } catch { failure = error }
          },
          completionHandler: { error in
            do {
              if let e = failure ?? error { throw e }
              try file?.synchronize()
              continuation.resume(returning: hex(h.finalize()))
            } catch { continuation.resume(throwing: error) }
          })
      }
    } onCancel: {
      stopped.withLock { $0 = true }
    }
  }
  static func intact(_ file: URL, in folder: URL, stamp: String?, hash: String) throws -> Bool {
    try safe(file, folder)
    guard fm.fileExists(atPath: file.path) else { return false }
    let current = try fingerprint(file)
    // Stamps saved by 0.1.x start with the device number.
    if let stamp, stamp == current || stamp.hasSuffix(":" + current) { return true }
    guard try digest(file) == hash else { return false }
    return try fingerprint(file) == current
  }
  private static func allIntact(
    _ hashes: [String: String], _ stamps: [String: String]?, in folder: URL
  ) -> Bool {
    parallelMap(Array(hashes), skip: false) { path, sha in
      (try? intact(folder.appendingPathComponent(path), in: folder, stamp: stamps?[path], hash: sha))
        == true
    }.allSatisfy { $0 }
  }
  private static func movie(_ source: URL, _ target: URL) async throws {
    let asset = AVURLAsset(url: source)
    for preset in [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality] {
      guard let session = AVAssetExportSession(asset: asset, presetName: preset),
        session.supportedFileTypes.contains(.mp4)
      else { continue }
      let temporary = target.deletingLastPathComponent().appendingPathComponent(
        UUID().uuidString + ".mp4")
      do {
        try await session.export(to: temporary, as: .mp4)
        let result = AVURLAsset(url: temporary)
        guard try await result.load(.isPlayable),
          !(try await result.loadTracks(withMediaType: .video)).isEmpty
        else { continue }
        try fm.moveItem(at: temporary, to: target)
        return
      } catch { if preset == AVAssetExportPresetHighestQuality { throw error } }
    }
    throw Failure("MP4 export failed. The original is preserved.")
  }
  private static func export(
    _ asset: PHAsset, _ media: URL, _ root: URL, _ seeds: [String: Seed],
    _ valid: @escaping () -> Bool,
    _ progress: @escaping (String, Int64) -> Void
  ) async throws -> Item {
    let resources = PHAssetResource.assetResources(for: asset)
    let primaryType: PHAssetResourceType =
      asset.mediaType == .video ? .video : (asset.mediaType == .audio ? .audio : .photo)
    guard let main = resources.first(where: { $0.type == primaryType }),
      !asset.mediaSubtypes.contains(.photoLive)
        || resources.contains(where: { $0.type == .pairedVideo })
    else {
      throw Failure("Missing original or Live Photo motion. Keep the Mac copy.")
    }
    let components = Calendar(identifier: .gregorian).dateComponents(
      [.year, .month], from: asset.creationDate ?? .distantPast)
    let month = String(format: "%04d/%02d", components.year ?? 0, components.month ?? 0)
    let name = String(
      URL(fileURLWithPath: main.originalFilename).deletingPathExtension().lastPathComponent.prefix(
        48))
    let folder = media.appendingPathComponent(month).appendingPathComponent(
      name + "-" + UUID().uuidString.prefix(8))
    try safe(folder, root)
    try fm.createDirectory(
      at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    func relative(_ url: URL) -> String { String(url.path.dropFirst(media.path.count + 1)) }
    var item = Item(
      version: asset.modificationDate, primary: "", bytes: 0, hashes: [:], originals: [],
      resources: [])
    for (index, r) in resources.enumerated() {
      try check(valid)
      let filename = URL(fileURLWithPath: r.originalFilename).lastPathComponent
      guard !filename.isEmpty, ![".", "..", "/"].contains(filename) else {
        throw Failure("Invalid photo name.")
      }
      let rendered = [PHAssetResourceType.fullSizePhoto, .fullSizeVideo, .fullSizePairedVideo]
        .contains(r.type)
      let url = folder.appendingPathComponent(
        "\(index+1)-" + (rendered ? "Edited-" : "") + filename)
      try safe(url, root)
      let sha = try await stream(r, nil, valid, progress)
      var cloned = false
      if let seed = seeds[sha] {
        try safe(seed.url, root)
        if clonefile(seed.url.path, url.path, UInt32(CLONE_NOFOLLOW)) != 0 {
          throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        // The clone shares blocks that were verified under this stamp.
        cloned = try fingerprint(seed.url) == seed.stamp
      } else {
        guard try await stream(r, url, valid, progress) == sha else {
          throw Failure("Photo changed during export.")
        }
      }
      guard try cloned || digest(url) == sha else { throw Failure("Photo verification failed.") }
      let size = try fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber
      item.bytes += size?.int64Value ?? 0
      progress("Verifying", size?.int64Value ?? 0)
      item.hashes[relative(url)] = sha
      item.resources.append(sha)
      if r.type == primaryType || r.type == .pairedVideo || r.type == .alternatePhoto {
        item.originals.append(sha)
        if r.type == primaryType { item.primary = relative(url) }
      }
      if [PHAssetResourceType.video, .fullSizeVideo, .pairedVideo, .fullSizePairedVideo].contains(
        r.type), url.pathExtension.lowercased() != "mp4"
      {
        let mp4 = url.deletingPathExtension().appendingPathExtension("mp4")
        try await movie(url, mp4)
        item.hashes[relative(mp4)] = try digest(mp4)
      }
    }
    if asset.hasAdjustments {
      if resources.contains(where: { $0.type == .fullSizePhoto || $0.type == .fullSizeVideo }) {
        item.rendered = true
      } else if asset.mediaType == .image {
        let options = PHImageRequestOptions()
        options.version = .current
        options.isNetworkAccessAllowed = false
        options.deliveryMode = .highQualityFormat
        let edited: (Data, String) = try await withCheckedThrowingContinuation { continuation in
          PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) {
            data, type, _, info in
            if let data, let type, let ext = UTType(type)?.preferredFilenameExtension {
              continuation.resume(returning: (data, ext))
            } else {
              continuation.resume(throwing: Failure("Could not export the edited image."))
            }
          }
        }
        let file = folder.appendingPathComponent("Edited." + edited.1)
        try check(valid)
        try edited.0.write(to: file, options: .withoutOverwriting)
        let checksum = hash(edited.0)
        guard try digest(file) == checksum else {
          throw Failure("Edited image verification failed.")
        }
        item.hashes[relative(file)] = checksum
        item.rendered = true
      } else if asset.mediaType == .video {
        let options = PHVideoRequestOptions()
        options.version = .current
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = false
        let session: AVAssetExportSession = try await withCheckedThrowingContinuation {
          continuation in
          PHImageManager.default().requestExportSession(
            forVideo: asset, options: options, exportPreset: AVAssetExportPresetHighestQuality
          ) { session, _ in
            if let session {
              continuation.resume(returning: session)
            } else {
              continuation.resume(throwing: Failure("Could not render the edited video."))
            }
          }
        }
        try check(valid)
        let file = folder.appendingPathComponent("Edited.mp4")
        try await session.export(to: file, as: .mp4)
        guard try await AVURLAsset(url: file).load(.isPlayable) else {
          throw Failure("Edited video is unplayable.")
        }
        item.hashes[relative(file)] = try digest(file)
        item.rendered = true
      }
    }
    let sidecar = folder.appendingPathComponent("Metadata.json")
    let data = try metadata(asset, resources)
    try data.write(to: sidecar, options: .withoutOverwriting)
    guard try Data(contentsOf: sidecar) == data else {
      throw Failure("Metadata verification failed.")
    }
    item.hashes[relative(sidecar)] = hash(data)
    return item
  }
  struct Seed { let url: URL, stamp: String }
  struct Copy: Codable { var file: Entry, sha: String, stamp: String }
  /// macOS edits the library's own databases in the background, so an attempt often has to be
  /// repeated. Every finished file is recorded beside the snapshot and skipped the next time.
  static func mirror(
    _ library: URL, _ files: [String: Entry], to target: URL, seed: URL, root: URL, width: Int,
    trusted: @escaping (String) -> (String, String?)?, valid: @escaping () -> Bool,
    progress: @escaping (String, Int64) -> Void
  ) async throws -> [String: Copy] {
    struct Line: Codable { var path: String, copy: Copy }
    let base = target.deletingLastPathComponent()
    let log = base.appendingPathComponent("verified.ndjson")
    try safe(log, root)
    var recorded = [String: Copy]()
    if let data = try? Data(contentsOf: log) {
      let decoder = JSONDecoder()
      for part in data.split(separator: 10) {
        if let line = try? decoder.decode(Line.self, from: Data(part)) {
          recorded[line.path] = line.copy
        }
      }
    } else {
      try Data().write(to: log, options: .withoutOverwriting)
    }
    let output = try FileHandle(forWritingTo: log)
    defer { try? output.close() }
    try output.seekToEnd()
    try output.write(contentsOf: Data([10]))
    // Set aside items the library no longer has. Nothing on the drive is deleted.
    let aside = base.appendingPathComponent("Removed/" + UUID().uuidString)
    if let list = fm.enumerator(at: target, includingPropertiesForKeys: nil) {
      while let url = list.nextObject() as? URL {
        try Task.checkCancellation()
        guard files[String(url.path.dropFirst(target.path.count + 1))] == nil else { continue }
        try check(valid)
        try safe(url, root)
        try safe(aside, root)
        // After a file this would drop the rest of its folder.
        if (try? inspect(url.path).st_mode & S_IFMT) == S_IFDIR { list.skipDescendants() }
        try fm.createDirectory(at: aside, withIntermediateDirectories: true)
        try fm.moveItem(
          at: url, to: aside.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
        )
      }
    }
    for (path, file) in files.sorted(by: { $0.key < $1.key }) where file.directory {
      let folder = target.appendingPathComponent(path)
      try safe(folder, root)
      try fm.createDirectory(at: folder, withIntermediateDirectories: true)
      progress("Done", 1)
    }
    let regular = files.filter { !$0.value.directory }.map { ($0.key, $0.value) }
    let done = recorded
    let kept = parallelMap(regular, skip: false) { path, file in
      done[path]?.file == file
        && (try? fingerprint(target.appendingPathComponent(path))) == done[path]?.stamp
    }
    var result = [String: Copy]()
    for ((path, _), kept) in zip(regular, kept) where kept {
      result[path] = done[path]
      progress("Done", 1)
    }
    let encoder = JSONEncoder()
    try await forEachParallel(zip(regular, kept).filter { !$0.1 }.map(\.0), width: width) {
      path, file -> Line in
      try check(valid)
      defer { progress("Done", 1) }
      let destination = target.appendingPathComponent(path)
      let saved = seed.appendingPathComponent(path)
      try safe(destination, root)
      try safe(saved, root)
      let cloned = clonefile(saved.path, destination.path, UInt32(CLONE_NOFOLLOW)) == 0
      let sha: String
      if cloned, let (hash, stamp) = trusted(path),
        try intact(saved, in: seed, stamp: stamp, hash: hash)
      {
        sha = hash
      } else {
        sha = try Transfer.copy(
          library.appendingPathComponent(path), to: destination, root: base, valid: valid,
          progress: progress)
      }
      return Line(
        path: path, copy: Copy(file: file, sha: sha, stamp: try fingerprint(destination)))
    } receive: { line in
      result[line.path] = line.copy
      try output.write(contentsOf: encoder.encode(line) + Data([10]))
    }
    return result
  }
  private static func token() throws -> Data {
    try NSKeyedArchiver.archivedData(
      withRootObject: PHPhotoLibrary.shared().currentChangeToken, requiringSecureCoding: true)
  }
  private static func current(_ data: Data) throws -> Bool {
    guard
      let prior = try NSKeyedUnarchiver.unarchivedObject(
        ofClass: PHPersistentChangeToken.self, from: data)
    else { return false }
    if prior.isEqual(PHPhotoLibrary.shared().currentChangeToken) { return true }
    guard let result = try? PHPhotoLibrary.shared().fetchPersistentChanges(since: prior) else {
      return false
    }
    return result.makeIterator().next() == nil
  }
  private static func access() async throws {
    guard closed else { throw Failure("Waiting for Photos to close.") }
    guard await PHPhotoLibrary.requestAuthorization(for: .readWrite) == .authorized else {
      throw Failure("Allow full Photos access to verify originals.")
    }
  }
  private static func space(_ root: URL, _ minimum: Int64) throws {
    let available =
      try root.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity ?? 0
    guard Int64(available) > minimum + (256 << 20) else {
      throw Failure(
        "Photos paused. Need at least "
          + ByteCountFormatter.string(fromByteCount: minimum, countStyle: .file)
          + " free for this step.")
    }
  }
  // PhotoKit operates only on the System Photo Library. Bind it to the selected
  // package using a local resource URL rather than guessing from its name.
  static func belongs(_ resource: URL, to library: URL) -> Bool {
    resource.resolvingSymlinksInPath().path.hasPrefix(library.resolvingSymlinksInPath().path + "/")
  }
  private static func requireSystemLibrary(_ library: URL) async throws {
    let options = PHContentEditingInputRequestOptions()
    options.isNetworkAccessAllowed = false
    let assets = PHAsset.fetchAssets(with: nil)
    for i in 0..<min(assets.count, 16) {
      let url: URL? = await withCheckedContinuation { reply in
        assets.object(at: i).requestContentEditingInput(with: options) { input, _ in
          reply.resume(
            returning: input?.fullSizeImageURL ?? (input?.audiovisualAsset as? AVURLAsset)?.url)
        }
      }
      if let url, belongs(url, to: library) { return }
    }
    throw Failure(
      "Cannot confirm the selected System Photo Library from local originals. Check Photos settings and disk access."
    )
  }
  static func preflight(_ url: URL) async throws {
    try await access()
    try await requireSystemLibrary(url)
    let f = try FileHandle(forReadingFrom: url.appending(path: "database/Photos.sqlite"))
    try f.close()
  }
  static func sync(
    library: URL, media: URL, archive: URL, root: URL, width: Int,
    valid: @escaping () -> Bool, progress: @escaping (String, Int64) -> Void,
    report: @escaping (String, URL, Int64, String) throws -> Void
  ) async throws {
    try await access()
    try await requireSystemLibrary(library)
    let active = { valid() && closed }
    try check(active)
    try safe(media, root)
    try safe(archive, root)
    try safe(store(root), root)
    guard
      try root.resourceValues(forKeys: [.volumeSupportsFileCloningKey]).volumeSupportsFileCloning
        == true
    else {
      throw Failure(
        "Choose APFS to preserve Photos generations without duplicating unchanged originals.")
    }
    let anchor = key(library, media, root)
    let old = try previous(anchor, root)
    if let old, try current(old.token), fm.fileExists(atPath: snapshot(old.generation, root).path),
      allIntact(old.hashes, old.recoveryStamps, in: snapshot(old.generation, root)),
      old.items.values.allSatisfy({ allIntact($0.hashes, $0.stamps, in: media) })
    {
      for (id, item) in old.items {
        try report(
          id, media.appendingPathComponent(item.primary), item.bytes,
          item.hashes[item.primary] ?? "")
      }
      return
    }
    let start = try token()
    let options = PHFetchOptions()
    options.includeAllBurstAssets = true
    options.includeHiddenAssets = true
    let assets = PHAsset.fetchAssets(with: options)
    let before = try inventory(library)
    let seed = old.map { snapshot($0.generation, root) } ?? archive
    let checkpoint = anchor + ".pending"
    let pending = UserDefaults.standard.string(forKey: checkpoint)
    let generation =
      pending.flatMap { UUID(uuidString: $0)?.uuidString }.flatMap {
        $0 == old?.generation ? nil : $0
      } ?? UUID().uuidString
    UserDefaults.standard.set(generation, forKey: checkpoint)
    let target = snapshot(generation, root)
    try safe(target, root)
    let journal = target.deletingLastPathComponent().appendingPathComponent("inventory.json")
    try safe(journal, root)
    var manifest = Manifest(
      generation: generation, token: start, files: before, hashes: [:], items: [:])
    var estimated: Int64 = 0
    let files = Array(before)
    let missing = parallelMap(files, skip: false) { path, _ in
      !fm.fileExists(atPath: seed.appendingPathComponent(path).path)
        && !fm.fileExists(atPath: target.appendingPathComponent(path).path)
    }
    for ((path, file), missing) in zip(files, missing) where !file.directory {
      if missing { estimated += file.size }
      if ["mov", "avi", "m4v", "mts"].contains((path as NSString).pathExtension.lowercased()),
        path.hasPrefix("originals/"), old == nil
      {
        estimated += file.size
      }
    }
    try space(root, estimated)
    try check(active)
    try fm.createDirectory(at: target, withIntermediateDirectories: true)
    try JSONEncoder().encode(before).write(to: journal, options: .atomic)
    progress("Count", Int64(before.count + assets.count))
    let generationRoot = target.deletingLastPathComponent()
    let mirrored = try await mirror(
      library, before, to: target, seed: seed, root: root, width: width,
      trusted: { path in
        guard let old, old.files[path] == before[path], let sha = old.hashes[path] else {
          return nil
        }
        return (sha, old.recoveryStamps?[path])
      }, valid: active, progress: progress)
    manifest.hashes = mirrored.mapValues(\.sha)
    try check(active)
    guard try inventory(library) == before, Set(try inventory(target).keys) == Set(before.keys),
      try current(start)
    else { throw Failure("Photos changed during backup. Retry when idle.") }
    var seeds = [String: Seed]()
    for (filename, copy) in mirrored {
      seeds[copy.sha] = Seed(url: target.appendingPathComponent(filename), stamp: copy.stamp)
    }
    let partial = generationRoot.appendingPathComponent("exports")
    try safe(partial, root)
    try fm.createDirectory(at: partial, withIntermediateDirectories: true)
    try await forEachParallel(Array(0..<assets.count), width: min(width, 4)) {
      index -> (String, Item) in
      defer { progress("Done", 1) }
      try check(active)
      let asset = assets.object(at: index)
      let id = asset.localIdentifier
      let resume = partial.appendingPathComponent(hash(Data(id.utf8)) + ".json")
      try safe(resume, root)
      let partialItem = try? JSONDecoder().decode(Item.self, from: Data(contentsOf: resume))
      if let previous = partialItem ?? old?.items[id],
        Set(previous.resources).isSubset(of: Set(previous.hashes.values)),
        previous.hashes[previous.primary] != nil,
        previous.version == asset.modificationDate,
        let sidecar = previous.hashes.keys.first(where: { $0.hasSuffix("/Metadata.json") }),
        try hash(metadata(asset, PHAssetResource.assetResources(for: asset)))
          == previous.hashes[sidecar],
        try previous.hashes.allSatisfy({ path, sha in
          let file = media.appendingPathComponent(path)
          return try intact(file, in: media, stamp: previous.stamps?[path], hash: sha)
        })
      {
        return (id, previous)
      }
      try space(root, 0)
      var item = try await export(asset, media, root, seeds, active, progress)
      item.stamps = try Dictionary(
        uniqueKeysWithValues: item.hashes.keys.map { path in
          let file = media.appendingPathComponent(path)
          // Resuming trusts these stamps, so the data must reach the disk before the record does.
          let handle = try FileHandle(forReadingFrom: file)
          defer { try? handle.close() }
          try handle.synchronize()
          return (path, try fingerprint(file))
        })
      try JSONEncoder().encode(item).write(to: resume, options: .atomic)
      return (id, item)
    } receive: {
      manifest.items[$0.0] = $0.1
    }
    try check(active)
    guard try current(start), try inventory(library) == before else {
      throw Failure("Photos changed. Retry to complete verification.")
    }
    manifest.recoveryStamps = mirrored.mapValues(\.stamp)
    let data = try JSONEncoder().encode(manifest)
    let sha = hash(data)
    let destination = store(root).appendingPathComponent(sha + ".json")
    try data.write(to: destination, options: .withoutOverwriting)
    guard try digest(destination) == sha else {
      throw Failure("Could not verify the Photos recovery index.")
    }
    UserDefaults.standard.set(sha, forKey: anchor)
    UserDefaults.standard.removeObject(forKey: checkpoint)
    for (id, item) in manifest.items {
      try report(
        id, media.appendingPathComponent(item.primary), item.bytes, item.hashes[item.primary] ?? "")
    }
  }

  static func remove(
    ids: [String], library: URL, media: URL, archive: URL, root: URL, verifyOnly: Bool = false,
    valid: @escaping () -> Bool
  ) async throws {
    try await access()
    try await requireSystemLibrary(library)
    let active = { valid() && closed }
    try check(active)
    guard !ids.isEmpty, let manifest = try previous(key(library, media, root), root),
      try current(manifest.token)
    else {
      throw Failure("Sync Photos again before cleanup.")
    }
    let archived = snapshot(manifest.generation, root)
    try safe(media, root)
    try safe(archived, root)
    let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
    guard assets.count == ids.count else { throw Failure("The Photos selection changed.") }
    let originals = Set(manifest.hashes.filter { $0.key.hasPrefix("originals/") }.values)
    for i in 0..<assets.count {
      let asset = assets.object(at: i)
      let resources = PHAssetResource.assetResources(for: asset)
      let sidecar = try hash(metadata(asset, resources))
      guard asset.canPerform(.delete), asset.sourceType == .typeUserLibrary,
        asset.burstIdentifier == nil,
        let item = manifest.items[asset.localIdentifier], item.version == asset.modificationDate,
        !item.originals.isEmpty, Set(item.originals).isSubset(of: originals),
        item.hashes.contains(where: { $0.key.hasSuffix("/Metadata.json") && $0.value == sidecar }),
        resources.count == item.resources.count,
        !asset.hasAdjustments || item.rendered, item.hashes[item.primary] != nil,
        Set(item.resources).isSubset(of: Set(item.hashes.values))
      else {
        throw Failure(
          "Original, rendered edit or library reference missing. Keep this item on your Mac.")
      }
      for (path, sha) in item.hashes {
        try check(active)
        let url = media.appendingPathComponent(path)
        try safe(url, media)
        guard try digest(url) == sha else { throw Failure("Export changed. Cleanup cancelled.") }
      }
      for (resource, sha) in zip(resources, item.resources) {
        guard try await stream(resource, nil, active, { _, _ in }) == sha else {
          throw Failure("Original changed. Cleanup cancelled.")
        }
      }
    }
    try await finishRemoval(
      archive: archived, hashes: manifest.hashes, active: active,
      unchanged: { try current(manifest.token) }
    ) {
      if verifyOnly { return }
      try await PHPhotoLibrary.shared().performChanges {
        guard active() else { return }
        PHAssetChangeRequest.deleteAssets(assets)
      }
    }
    guard verifyOnly || PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil).count == 0
    else {
      throw Failure("Removal was interrupted. Review the remaining items in Photos.")
    }
  }

  static func finishRemoval(
    archive: URL, hashes: [String: String], active: @escaping () -> Bool,
    unchanged: () throws -> Bool, remove: () async throws -> Void
  ) async throws {
    guard !hashes.isEmpty else { throw Failure("Missing recovery archive.") }
    try await forEachParallel(Array(hashes), width: 4) { path, sha in
      try check(active)
      let file = archive.appendingPathComponent(path)
      try safe(file, archive)
      guard try digest(file) == sha else {
        throw Failure("Recovery archive changed. Cleanup cancelled.")
      }
    } receive: {
    }
    guard try unchanged() else {
      throw Failure("Photos changed during verification. Cleanup cancelled.")
    }
    try check(active)
    try await remove()
  }
}
