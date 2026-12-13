import CoreServices
import Foundation

/// Watches a checkout and its Git directories for changes that can alter a comparison: any file in
/// the checkout, and HEAD, the index, refs, and ignore configuration in Git directories. Object writes, logs, and lock
/// files are ignored. The caller debounces delivery and checks a fingerprint before refreshing.
final class RepositoryChangeWatcher {
  enum Change { case contentOrRefs, membership }

  private final class Callback: @unchecked Sendable {
    let gitDirectories: [String]
    let changed: @Sendable (Change) -> Void

    init(gitDirectories: [String], changed: @escaping @Sendable (Change) -> Void) {
      self.gitDirectories = gitDirectories
      self.changed = changed
    }

    func receive(count: Int, paths: UnsafeMutableRawPointer, flags: UnsafePointer<UInt32>) {
      let names = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
      var relevant = false
      for index in 0..<count {
        switch RepositoryChangeWatcher.change(
          path: String(cString: names[index]), flags: flags[index], gitDirectories: gitDirectories)
        {
        case .membership:
          changed(.membership)
          return
        case .contentOrRefs: relevant = true
        case nil: break
        }
      }
      if relevant { changed(.contentOrRefs) }
    }
  }

  static func change(path: String, flags: UInt32, gitDirectories: [String]) -> Change? {
    let rescan = UInt32(kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagMustScanSubDirs)
    if flags & rescan != 0 { return .membership }
    for directory in gitDirectories where path == directory || path.hasPrefix(directory + "/") {
      let relative = path.dropFirst(directory.count + 1)
      switch relative {
      case "", "index", "info", "info/exclude", "config", "config.worktree": return .membership
      case "HEAD", "shallow", "packed-refs", "reftable/tables.list": return .contentOrRefs
      default:
        return relative.hasPrefix("refs/") && !relative.hasSuffix(".lock") ? .contentOrRefs : nil
      }
    }
    // Coalesced rename/create/remove flags win over a simultaneous modification. Ambiguous
    // or directory events get a full scan; a known file content edit only needs new stats.
    let entries = UInt32(
      kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved
        | kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemIsDir)
    if flags & entries == 0, flags & UInt32(kFSEventStreamEventFlagItemModified) != 0,
      !path.hasSuffix("/.gitignore"), !path.hasSuffix("/.git")
    {
      return .contentOrRefs
    }
    return .membership
  }

  private let stream: FSEventStreamRef
  let coversCheckout: Bool

  init?(
    root: URL? = nil, gitDirectories: [URL], queue: DispatchQueue,
    changed: @escaping @Sendable (Change) -> Void
  ) {
    // FSEvents reports physical paths; Foundation may spell /private/var as /var.
    func physical(_ url: URL) -> String? {
      guard let path = realpath(url.path, nil) else { return nil }
      defer { free(path) }
      return String(cString: path)
    }
    let directories = gitDirectories.compactMap(physical)
    let checkout = root.flatMap(physical)
    coversCheckout =
      checkout != nil && !directories.isEmpty && directories.count == gitDirectories.count
    let paths = Set([checkout].compactMap { $0 } + directories)
    guard !paths.isEmpty else { return nil }
    let callback = Callback(gitDirectories: directories, changed: changed)
    var context = FSEventStreamContext(
      version: 0, info: Unmanaged.passUnretained(callback).toOpaque(),
      retain: { UnsafeRawPointer(Unmanaged<Callback>.fromOpaque($0!).retain().toOpaque()) },
      release: { Unmanaged<Callback>.fromOpaque($0!).release() }, copyDescription: nil)
    // A document needs only Git metadata, not a stream over its entire checkout.
    let watched = paths.filter { path in !paths.contains { path.hasPrefix($0 + "/") } }
    let stream = withExtendedLifetime(callback) {
      FSEventStreamCreate(
        nil,
        { _, info, count, paths, flags, _ in
          guard let info else { return }
          Unmanaged<Callback>.fromOpaque(info).takeUnretainedValue()
            .receive(count: count, paths: paths, flags: flags)
        }, &context, Array(watched) as CFArray,
        FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.3,
        FSEventStreamCreateFlags(
          kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot))
    }
    guard let stream else { return nil }
    FSEventStreamSetDispatchQueue(stream, queue)
    guard FSEventStreamStart(stream) else {
      FSEventStreamInvalidate(stream)
      FSEventStreamRelease(stream)
      return nil
    }
    self.stream = stream
  }

  deinit {
    FSEventStreamStop(stream)
    FSEventStreamInvalidate(stream)
    FSEventStreamRelease(stream)
  }
}
