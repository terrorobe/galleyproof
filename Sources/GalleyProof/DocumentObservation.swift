import Foundation
import os.lock

struct DocumentDiskSnapshot: Sendable {
  let modificationDate: Date?
  let bytes: Result<Data, Error>

  static func readBytes(at url: URL) throws -> Data {
    try IOActivity.measure(.documentRead) { try Data(contentsOf: url) }
  }

  init(url: URL, read: (URL) throws -> Data = { try Data(contentsOf: $0) }) {
    (modificationDate, bytes) = IOActivity.measure(.documentRead) {
      let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
      return (attributes?[.modificationDate] as? Date, Result { try read(url) })
    }
  }
}

/// Blocking file reads use a bounded pool, not the main actor or Swift's cooperative executor.
enum DocumentObservationIO {
  private static let queue: OperationQueue = {
    let queue = OperationQueue()
    queue.name = "GalleyProof.document-observation"
    queue.qualityOfService = .utility
    queue.maxConcurrentOperationCount = 4
    return queue
  }()

  static func perform<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
      queue.addOperation { continuation.resume(returning: work()) }
    }
  }
}

/// At most one background read per tab. Invalidating a read doesn't release its slot until the
/// blocking operation returns; subsequent notifications collapse into one new request.
@MainActor
final class DocumentObservation {
  typealias Reader = @Sendable (URL) throws -> Data
  private let reader: Reader
  private let receive: (DocumentDiskSnapshot) -> Void
  private let generation = OSAllocatedUnfairLock(initialState: 0)
  private var scheduled: Task<Void, Never>?
  private var requested: (url: URL, delay: Duration)?
  private var reading = false

  var isBusy: Bool { scheduled != nil || reading }

  init(reader: @escaping Reader, receive: @escaping (DocumentDiskSnapshot) -> Void) {
    self.reader = reader
    self.receive = receive
  }

  func invalidate() {
    generation.withLock { $0 += 1 }
    scheduled?.cancel()
    scheduled = nil
    requested = nil
  }

  func request(_ url: URL, after delay: Duration) {
    invalidate()
    requested = (url, delay)
    guard !reading else { return }
    scheduled = Task { [weak self] in
      if delay > .zero { try? await Task.sleep(for: delay) }
      guard !Task.isCancelled else { return }
      self?.start(url)
    }
  }

  private func start(_ url: URL) {
    scheduled = nil
    requested = nil
    reading = true
    let expected = generation.withLock { $0 }
    Task { [weak self, reader, generation] in
      let snapshot = await DocumentObservationIO.perform { () -> DocumentDiskSnapshot? in
        // The tab may have closed or moved while this operation waited for a worker.
        guard generation.withLock({ $0 == expected }) else { return nil }
        return DocumentDiskSnapshot(url: url, read: reader)
      }
      guard let self else { return }
      reading = false
      if let requested {
        request(requested.url, after: requested.delay)
      } else if let snapshot, generation.withLock({ $0 == expected }) {
        receive(snapshot)
      }
    }
  }
}
