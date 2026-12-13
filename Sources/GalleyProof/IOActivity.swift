import Foundation
import OSLog
import os.lock

/// Local diagnostics for actual operations; no timer, file identity, or content is recorded.
enum IOActivity {
  enum Operation: String, Sendable {
    case documentRead, assetCheck, persistence
  }

  private struct Counters {
    var start = SuspendingClock.now
    var counts: [Operation: Int] = [:]
  }

  private static let counts = OSAllocatedUnfairLock(initialState: Counters())
  private static let logger = Logger(
    subsystem: "io.github.terrorobe.GalleyProof", category: "FileActivity")

  static func measure<T>(_ operation: Operation, _ work: () throws -> T) rethrows -> T {
    let start = SuspendingClock.now
    defer { record(operation, since: start) }
    return try work()
  }

  private static func record(_ operation: Operation, since start: SuspendingClock.Instant) {
    let now = SuspendingClock.now
    let elapsed = start.duration(to: now)
    if elapsed >= .milliseconds(500) {
      logger.notice(
        "Slow \(operation.rawValue, privacy: .public): \(elapsed.description, privacy: .public)")
    }
    let summary = counts.withLock { state -> Counters? in
      state.counts[operation, default: 0] += 1
      guard state.start.duration(to: now) >= .seconds(60) else { return nil }
      let summary = state
      state = Counters(start: now)
      return summary
    }
    if let summary {
      logger.info(
        "Window \(summary.start.duration(to: now).description, privacy: .public): documentRead=\(summary.counts[.documentRead, default: 0]) assetCheck=\(summary.counts[.assetCheck, default: 0]) persistence=\(summary.counts[.persistence, default: 0])"
      )
    }
  }
}
