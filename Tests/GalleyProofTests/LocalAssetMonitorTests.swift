import Foundation
import XCTest

@testable import GalleyProof

@MainActor
final class LocalAssetMonitorTests: XCTestCase {
  // Mutated and inspected only on the injected monitor queue.
  private final class Probe: @unchecked Sendable {
    var reads: [URL] = []
    var opened: [URL] = []
    weak var handle: NSObject?
    var notify: LocalAssetMonitor.DirectoryEvent?

    func watch(
      _ url: URL, _ queue: DispatchQueue, _ notify: @escaping LocalAssetMonitor.DirectoryEvent
    ) -> AnyObject? {
      let handle = NSObject()
      self.handle = handle
      self.notify = notify
      opened.append(url)
      return handle
    }

    func read(_ url: URL) -> LocalAssetState {
      XCTAssertFalse(Thread.isMainThread)
      reads.append(url)
      return LocalAssetReference.state(at: url)
    }
  }

  func testDirectoryBurstChecksSharedAssetsOnceAndNotifiesEachLiveDocumentOnce() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let first = try reference("first.png", in: root)
    let second = try reference("second.png", in: root)
    let firstURL = try first.resolve()
    let secondURL = try second.resolve()
    let queue = DispatchQueue(label: "asset-monitor-test")
    let probe = Probe()
    let monitor = LocalAssetMonitor(
      queue: queue, debounce: 0.02, fallbackInterval: 300,
      watch: probe.watch, readState: probe.read)
    var firstChanges = 0
    var secondChanges = 0
    var a = monitor.observe(
      [first, second], isForeground: { true }, onChange: { firstChanges += 1 })
    var b = monitor.observe([first], isForeground: { false }, onChange: { secondChanges += 1 })
    XCTAssertNotNil(a)
    XCTAssertNotNil(b)
    queue.sync {
      XCTAssertEqual(probe.opened.map(\.path), [root.path])
      XCTAssertEqual(probe.reads.count, 2)
    }
    // Missing files becoming available, including both references of the first subscriber.
    try Data([1]).write(to: firstURL)
    try Data([2]).write(to: secondURL)
    queue.async { for _ in 0..<20 { probe.notify?(false) } }
    try await waitUntil { firstChanges > 0 && secondChanges > 0 }
    XCTAssertEqual([firstChanges, secondChanges], [1, 1])
    queue.sync { XCTAssertEqual(probe.reads.count, 4) }

    a = nil
    queue.sync { XCTAssertNotNil(probe.handle) }
    try FileManager.default.removeItem(at: firstURL)
    queue.async { probe.notify?(false) }
    try await waitUntil { secondChanges == 2 }
    XCTAssertEqual(firstChanges, 1)
    queue.sync { XCTAssertEqual(probe.reads.count, 5) }
    b = nil
    queue.sync { XCTAssertNil(probe.handle) }
  }

  func testDirectoryStreamFindsInPlaceEditAndAtomicReplacement() async throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let key = try reference("pixel.png", in: root)
    let url = try key.resolve()
    try Data([1]).write(to: url)
    let queue = DispatchQueue(label: "asset-monitor-real-events-test")
    let monitor = LocalAssetMonitor(queue: queue, fallbackInterval: 300)
    var changes = 0
    let observation = monitor.observe([key], isForeground: { false }, onChange: { changes += 1 })
    defer { withExtendedLifetime(observation) {} }
    queue.sync {}  // Wait for the baseline and stream registration.
    try Data([1, 2]).write(to: url)
    try await waitUntil { changes == 1 }
    let date = try XCTUnwrap(
      FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)
    try Data([3, 4]).write(to: url, options: .atomic)
    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    try await waitUntil { changes == 2 }
  }

  func testFallbackChecksForegroundMoreOftenAndFindsBackgroundReplacementWithoutEvents()
    async throws
  {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let first = try reference("foreground.png", in: root)
    let second = try reference("background.png", in: root)
    let firstURL = try first.resolve()
    let secondURL = try second.resolve()
    try Data([1]).write(to: firstURL)
    try Data([1]).write(to: secondURL)
    let probe = Probe()
    let queue = DispatchQueue(label: "asset-monitor-fallback-test")
    let monitor = LocalAssetMonitor(
      queue: queue, fallbackInterval: 0.15, backgroundTicks: 4,
      watch: { _, _, _ in nil }, readState: probe.read)
    var changed: [String] = []
    let a = monitor.observe(
      [first], isForeground: { true }, onChange: { changed.append("foreground") })
    let b = monitor.observe(
      [second], isForeground: { false }, onChange: { changed.append("background") })
    defer { withExtendedLifetime((a, b)) {} }
    queue.sync { XCTAssertEqual(probe.reads.count, 2) }
    try Data([2]).write(to: firstURL, options: .atomic)
    try Data([2]).write(to: secondURL, options: .atomic)
    try await waitUntil { changed.contains("background") }
    XCTAssertEqual(changed, ["foreground", "background"])
    queue.sync {
      XCTAssertGreaterThan(
        probe.reads.filter { $0 == firstURL }.count, probe.reads.filter { $0 == secondURL }.count)
    }
  }

  func testSymlinkRetargetIsRevalidatedWithoutCheckingOutsideTarget() async throws {
    let root = try temporaryDirectory()
    let outside = try temporaryDirectory()
    defer { for dir in [root, outside] { try? FileManager.default.removeItem(at: dir) } }
    let link = root.appendingPathComponent("link.png")
    let inside = root.appendingPathComponent("inside.png")
    let secret = outside.appendingPathComponent("outside.png")
    try Data([1]).write(to: inside)
    try Data([2]).write(to: secret)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: inside)
    let key = try reference("link.png", in: root)
    let queue = DispatchQueue(label: "asset-monitor-symlink-test")
    let probe = Probe()
    let monitor = LocalAssetMonitor(
      queue: queue, debounce: 0.02, fallbackInterval: 0.15,
      watch: probe.watch, readState: probe.read)
    var changes = 0
    let subscription = monitor.observe([key], isForeground: { true }, onChange: { changes += 1 })
    defer { withExtendedLifetime(subscription) {} }
    queue.sync { XCTAssertEqual(probe.reads, [inside]) }
    try FileManager.default.removeItem(at: link)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: secret)
    queue.async { probe.notify?(false) }
    try await waitUntil { changes == 1 }
    queue.sync {
      XCTAssertFalse(probe.reads.contains(secret))
      XCTAssertFalse(probe.opened.contains(outside))
      XCTAssertNil(probe.handle)
    }
    try FileManager.default.removeItem(at: link)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: inside)
    try await waitUntil { changes == 2 }
    queue.sync { XCTAssertNotNil(probe.handle) }
  }

  func testMissingAssetUnderEscapingDirectorySymlinkIsNotAWatchTarget() throws {
    let root = try temporaryDirectory()
    let outside = try temporaryDirectory()
    defer { for dir in [root, outside] { try? FileManager.default.removeItem(at: dir) } }
    try FileManager.default.createSymbolicLink(
      at: root.appendingPathComponent("images"), withDestinationURL: outside)
    XCTAssertThrowsError(try reference("images/missing.png", in: root).resolve())
  }

  private func temporaryDirectory() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root.canonicalFileURL
  }

  private func reference(_ path: String, in root: URL) throws -> LocalAssetReference {
    try XCTUnwrap(
      LocalAssetReference(
        rootDirectory: root, requestURL: URL(string: "galley://document/\(path)")!))
  }

  private func waitUntil(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(4)
    while !condition() && .now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertTrue(condition())
  }
}
