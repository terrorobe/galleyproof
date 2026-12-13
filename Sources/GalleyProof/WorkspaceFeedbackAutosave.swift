import Foundation

/// One sleeper per burst, even during continuous typing. Persistence (including ordering
/// with synchronous barriers) belongs to the controller, not to the timer task.
@MainActor
final class WorkspaceFeedbackAutosave {
  private var deadline: ContinuousClock.Instant = .now
  private var latest: ContinuousClock.Instant = .now
  private var sleeper: Task<Void, Never>?
  private let flush: @MainActor () async -> Void

  init(flush: @escaping @MainActor () async -> Void) { self.flush = flush }

  func edited() {
    let now = ContinuousClock.now
    latest = now + .milliseconds(500)
    guard sleeper == nil else { return }
    deadline = now + .seconds(2)
    sleeper = Task { [weak self] in
      guard let self else { return }
      while !Task.isCancelled {
        let next = min(latest, deadline)
        if ContinuousClock.now >= next {
          sleeper = nil  // Newer edits start their own burst while this write is in flight.
          await flush()
          return
        }
        do { try await Task.sleep(until: next, clock: .continuous) } catch { return }
      }
    }
  }

  func cancel() {
    sleeper?.cancel()
    sleeper = nil
  }
}
