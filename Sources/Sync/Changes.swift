import CoreServices
import Foundation

/// The source is a Mac folder. Store its host cursor only after enqueuing the entire batch.
final class Changes {
  static var current: UInt64 { FSEventsGetCurrentEventId() }
  private let stream: FSEventStreamRef

  private final class Sink {
    let callback: ([String], UInt64, Bool) -> Void
    init(_ callback: @escaping ([String], UInt64, Bool) -> Void) { self.callback = callback }
  }

  init(url: URL, since: UInt64, callback: @escaping ([String], UInt64, Bool) -> Void) throws {
    let sink = Sink(callback)
    var context = FSEventStreamContext(
      version: 0, info: Unmanaged.passUnretained(sink).toOpaque(),
      retain: { ptr in
        guard let ptr else { return nil }
        _ = Unmanaged<Sink>.fromOpaque(ptr).retain()
        return ptr
      },
      release: { ptr in
        if let ptr { Unmanaged<Sink>.fromOpaque(ptr).release() }
      }, copyDescription: nil)
    let flags = FSEventStreamCreateFlags(
      kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagFileEvents
        | kFSEventStreamCreateFlagNoDefer)
    let now = Self.current
    let reset = since == 0 || since > now
    let handler: FSEventStreamCallback = { _, info, count, raw, flags, ids in
      guard let info, count > 0 else { return }
      let target = Unmanaged<Sink>.fromOpaque(info).takeUnretainedValue()
      let paths = raw.assumingMemoryBound(to: UnsafePointer<CChar>.self)
      let dropped = FSEventStreamEventFlags(
        kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
          | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagEventIdsWrapped
          | kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagMount
          | kFSEventStreamEventFlagUnmount)
      var rescan = false
      var changed = Set<String>()
      for i in 0..<count {
        if flags[i] & dropped != 0 { rescan = true }
        if flags[i] & FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone) == 0 {
          if let path = String(validatingUTF8: paths[i]) {
            changed.insert(path)
          } else {
            rescan = true
          }
        }
      }
      if rescan || !changed.isEmpty {
        target.callback(Array(changed), ids[count - 1], rescan)
      }
    }
    let created = withExtendedLifetime(sink) {
      FSEventStreamCreate(
        nil, handler, &context, [url.path] as CFArray, reset ? now : since, 0.7, flags)
    }
    guard let created else { throw CocoaError(.fileReadUnknown) }
    FSEventStreamSetDispatchQueue(created, DispatchQueue(label: "sync.changes", qos: .utility))
    guard FSEventStreamStart(created) else {
      FSEventStreamInvalidate(created)
      FSEventStreamRelease(created)
      throw CocoaError(.fileReadNoPermission)
    }
    stream = created
    if reset { callback([], now, true) }
  }

  deinit {
    FSEventStreamStop(stream)
    FSEventStreamInvalidate(stream)
    FSEventStreamRelease(stream)
  }
}
