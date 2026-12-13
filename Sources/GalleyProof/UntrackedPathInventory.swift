import Foundation
import os.lock

/// One checkout's untracked filenames, never file contents. Only background Git readers enter
/// the scan lock; delivering a filesystem event never waits for a directory walk.
final class UntrackedPathInventory: Sendable {
  private struct State {
    var generation = 0
    var externalIgnoreSignature: String?
    var paths: [String]?
  }
  private let state = OSAllocatedUnfairLock(initialState: State())
  private let scan = NSLock()

  func invalidate() {
    state.withLock {
      $0.generation += 1
      $0.paths = nil
    }
  }

  func read(externalIgnoreSignature: String, _ load: () throws -> [String]) throws -> [String] {
    try scan.withLock {
      try Task.checkCancellation()
      let before = state.withLock { $0 }
      if before.externalIgnoreSignature == externalIgnoreSignature, let paths = before.paths {
        return paths
      }
      let paths = try load()
      // An event during Git's walk makes it usable only for this observation. The watcher
      // schedules a follow-up; another reader already waiting will serve that newer generation.
      state.withLock {
        if $0.generation == before.generation {
          $0.paths = paths
          $0.externalIgnoreSignature = externalIgnoreSignature
        }
      }
      return paths
    }
  }
}
