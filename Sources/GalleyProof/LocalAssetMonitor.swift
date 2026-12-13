import CoreServices
import Foundation

/// Registry, directory events, and filesystem I/O are confined to one utility queue. Only visibility
/// queries and change delivery run on the main actor. Releasing a token unsubscribes its whole render.
final class LocalAssetMonitor: @unchecked Sendable {
  static let shared = LocalAssetMonitor()

  final class Observation: Sendable {
    fileprivate let id = UUID()
    private let monitor: LocalAssetMonitor
    fileprivate let isForeground: @MainActor @Sendable () -> Bool
    fileprivate let onChange: @MainActor @Sendable () -> Void

    fileprivate init(
      monitor: LocalAssetMonitor, isForeground: @escaping @MainActor @Sendable () -> Bool,
      onChange: @escaping @MainActor @Sendable () -> Void
    ) {
      self.monitor = monitor
      self.isForeground = isForeground
      self.onChange = onChange
    }

    deinit { monitor.remove(id) }
  }

  private struct Subscriber: Sendable {
    weak var observation: Observation?
    let references: Set<LocalAssetReference>
  }

  private struct Sample {
    let state: LocalAssetState
    let directory: URL?
  }

  // Watch callbacks run on the supplied queue. Dropping the handle stops delivery.
  typealias DirectoryEvent = @Sendable (_ rootChanged: Bool) -> Void
  typealias Watch = @Sendable (URL, DispatchQueue, @escaping DirectoryEvent) -> AnyObject?
  private let queue: DispatchQueue
  private let watch: Watch
  private let readState: @Sendable (URL) -> LocalAssetState
  private let debounce: TimeInterval
  private let fallbackInterval: TimeInterval
  private let backgroundTicks: Int
  private var tick = 0
  private var fallback: DispatchSourceTimer?
  private var visibilityQueryPending = false
  private var subscribers: [UUID: Subscriber] = [:]
  private var samples: [LocalAssetReference: Sample] = [:]
  private var watches: [URL: AnyObject] = [:]
  private var flushTimer: DispatchSourceTimer?
  private var flushBy = DispatchTime.distantFuture
  private var dirtyDirectories: Set<URL> = []
  private var invalidatedDirectories: Set<URL> = []

  init(
    queue: DispatchQueue = DispatchQueue(label: "GalleyProof.asset-monitor", qos: .utility),
    debounce: TimeInterval = 0.2, fallbackInterval: TimeInterval = 10, backgroundTicks: Int = 6,
    watch: @escaping Watch = { AssetDirectoryWatch($0, queue: $1, changed: $2) },
    readState: @escaping @Sendable (URL) -> LocalAssetState = LocalAssetReference.state
  ) {
    self.queue = queue
    self.debounce = debounce
    self.fallbackInterval = fallbackInterval
    self.backgroundTicks = backgroundTicks
    self.watch = watch
    self.readState = readState
  }

  @MainActor
  func observe(
    _ references: Set<LocalAssetReference>, isForeground: @escaping @MainActor @Sendable () -> Bool,
    onChange: @escaping @MainActor @Sendable () -> Void
  ) -> Observation? {
    guard !references.isEmpty else { return nil }
    let observation = Observation(monitor: self, isForeground: isForeground, onChange: onChange)
    let id = observation.id
    queue.async { [weak observation, self] in
      guard observation != nil else { return }
      subscribers[id] = Subscriber(observation: observation, references: references)
      check(references.filter { samples[$0] == nil })
      if fallback == nil { startFallback() }
    }
    return observation
  }

  private func remove(_ id: UUID) {
    queue.async { [self] in
      guard let removed = subscribers.removeValue(forKey: id) else { return }
      for key in removed.references
      where !subscribers.values.contains(where: { $0.references.contains(key) }) {
        samples.removeValue(forKey: key)
      }
      reconcileWatches()
      if subscribers.isEmpty {
        fallback?.cancel()
        fallback = nil
        flushTimer?.cancel()
        flushTimer = nil
        dirtyDirectories.removeAll()
        invalidatedDirectories.removeAll()
        tick = 0
      }
    }
  }

  private func startFallback() {
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(
      deadline: .now() + fallbackInterval, repeating: fallbackInterval,
      leeway: .milliseconds(100))
    timer.setEventHandler { [weak self] in self?.fallbackTick() }
    fallback = timer
    timer.resume()
  }

  private func fallbackTick() {
    guard !visibilityQueryPending else { return }
    tick = (tick + 1) % backgroundTicks
    if tick == 0 {
      check(Set(samples.keys))
      return
    }
    visibilityQueryPending = true
    let candidates = subscribers
    DispatchQueue.main.async { [self] in
      let visible = candidates.keys.filter { candidates[$0]?.observation?.isForeground() == true }
      queue.async { [self] in
        visibilityQueryPending = false
        let keys = visible.reduce(into: Set<LocalAssetReference>()) {
          if let current = subscribers[$1] { $0.formUnion(current.references) }
        }
        check(keys)
      }
    }
  }

  private func directoryChanged(_ url: URL, rootChanged: Bool) {
    if rootChanged { invalidatedDirectories.insert(url) }
    // Let a burst settle, but don't let a busy directory indefinitely postpone the others.
    let now = DispatchTime.now()
    if dirtyDirectories.isEmpty { flushBy = now + 4 * debounce }
    dirtyDirectories.insert(url)
    if flushTimer == nil {
      let timer = DispatchSource.makeTimerSource(queue: queue)
      timer.setEventHandler { [weak self] in self?.flushEvents() }
      flushTimer = timer
      timer.resume()
    }
    flushTimer?.schedule(deadline: min(now + debounce, flushBy))
  }

  private func flushEvents() {
    for directory in invalidatedDirectories { watches.removeValue(forKey: directory) }
    invalidatedDirectories.removeAll()
    let keys = samples.compactMap { key, sample in
      sample.directory.map(dirtyDirectories.contains) == true ? key : nil
    }
    dirtyDirectories.removeAll()
    check(Set(keys))
  }

  private func check(_ keys: Set<LocalAssetReference>) {
    guard !keys.isEmpty else { return }
    var states: [URL: LocalAssetState] = [:]
    var changed: Set<LocalAssetReference> = []
    for key in keys {
      let sample: Sample = IOActivity.measure(.assetCheck) {
        guard let url = try? key.resolve() else {
          return Sample(state: .unavailable, directory: nil)
        }
        // Distinct authorities or symlinks can resolve to the same image within a batch.
        let state = states[url] ?? readState(url)
        states[url] = state
        return Sample(state: state, directory: url.deletingLastPathComponent())
      }
      if let old = samples.updateValue(sample, forKey: key), old.state != sample.state {
        changed.insert(key)
      }
    }
    reconcileWatches(for: Set(keys.compactMap { samples[$0]?.directory }))
    guard !changed.isEmpty else { return }
    let affected = subscribers.values.filter { !$0.references.isDisjoint(with: changed) }
    DispatchQueue.main.async {
      for subscriber in affected { subscriber.observation?.onChange() }
    }
  }

  private func reconcileWatches(for checkedDirectories: Set<URL> = []) {
    let needed = Set(samples.values.compactMap(\.directory))
    watches = watches.filter { needed.contains($0.key) }
    // Bound system resources as well as concurrent checks. Excess or unwatchable directories
    // still participate in the fallback and can acquire a watch when one is released.
    for url in checkedDirectories where watches[url] == nil {
      guard watches.count < 64 else { break }
      watches[url] = watch(url, queue) { [weak self] rootChanged in
        self?.directoryChanged(url, rootChanged: rootChanged)
      }
    }
  }
}

/// Directory-level FSEvents also cover in-place writes, not just changed directory entries.
private final class AssetDirectoryWatch {
  private final class Callback {
    let path: String
    let changed: LocalAssetMonitor.DirectoryEvent

    init(path: String, changed: @escaping LocalAssetMonitor.DirectoryEvent) {
      self.path = path
      self.changed = changed
    }

    func receive(count: Int, paths: UnsafeMutableRawPointer, flags: UnsafePointer<UInt32>) {
      // Streams are recursive; regular writes further down (e.g. into .git) need not check
      // images in this directory. Dropped/coalesced subtree events require a rescan.
      let names = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
      var needsCheck = false
      for i in 0..<count {
        if flags[i] & UInt32(kFSEventStreamEventFlagRootChanged) != 0 {
          changed(true)
          return
        }
        if flags[i] & UInt32(kFSEventStreamEventFlagMustScanSubDirs) != 0 { needsCheck = true }
        if !needsCheck {
          let name = String(cString: names[i])
          needsCheck = name == path || name == path + "/"
        }
      }
      if needsCheck { changed(false) }
    }
  }
  private let stream: FSEventStreamRef

  init?(_ directory: URL, queue: DispatchQueue, changed: @escaping LocalAssetMonitor.DirectoryEvent)
  {
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
      isDirectory.boolValue
    else { return nil }
    // Match the physical paths FSEvents reports (Foundation may spell /private/var as /var).
    guard let physicalPath = realpath(directory.path, nil) else { return nil }
    defer { free(physicalPath) }
    let path = String(cString: physicalPath)
    let callback = Callback(path: path, changed: changed)
    var context = FSEventStreamContext(
      version: 0, info: Unmanaged.passUnretained(callback).toOpaque(),
      retain: { UnsafeRawPointer(Unmanaged<Callback>.fromOpaque($0!).retain().toOpaque()) },
      release: { Unmanaged<Callback>.fromOpaque($0!).release() }, copyDescription: nil)
    let stream = withExtendedLifetime(callback) {
      FSEventStreamCreate(
        nil,
        { _, info, count, paths, flags, _ in
          guard let info else { return }
          Unmanaged<Callback>.fromOpaque(info).takeUnretainedValue()
            .receive(count: count, paths: paths, flags: flags)
        }, &context, [path] as CFArray,
        FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
        0.15, FSEventStreamCreateFlags(kFSEventStreamCreateFlagWatchRoot))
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
