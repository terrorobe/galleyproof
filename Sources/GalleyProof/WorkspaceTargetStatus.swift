import Combine
import Foundation

/// Check names belong to the base repository's organization, including for fork PRs.
@MainActor
final class WorkspaceCheckSettings: ObservableObject {
  static let shared = WorkspaceCheckSettings()
  private let defaults: UserDefaults
  private let key = "WorkspaceIgnoredRequiredChecks"
  @Published private var overrides: [String: [String]]

  init(defaults: UserDefaults = ViewerProfile.defaults) {
    self.defaults = defaults
    overrides = defaults.dictionary(forKey: key) as? [String: [String]] ?? [:]
  }

  func names(for target: GitHubWorkspaceTarget) -> [String] {
    overrides["\(target.host)/\(target.owner)"] ?? []
  }

  func setNames(_ names: [String], for target: GitHubWorkspaceTarget) {
    overrides["\(target.host)/\(target.owner)"] = Set(names.filter { !$0.isEmpty }).sorted()
    defaults.set(overrides, forKey: key)
  }
}

/// Keep the rendered wording and its meaning together, including when the badge and link
/// describe different GitHub objects. Colors never depend on parsing a label.
struct WorkspaceTargetLabel: Equatable {
  let text: String
  let tone: WorkspaceTone

  init(_ text: String, _ tone: WorkspaceTone) {
    self.text = text
    self.tone = tone
  }

  static func verification(error: String?) -> Self {
    error == nil ? Self("Checking", .progress) : Self("Unverified", .attention)
  }
}

extension GitHubWorkspaceLifecycle {
  fileprivate func tone(for kind: GitHubWorkspaceTarget.Kind) -> WorkspaceTone {
    switch self {
    case .open: .positive
    case .closed: kind == .pullRequest ? .negative : .neutral
    case .merged: .merged
    }
  }
}

@MainActor
final class WorkspaceTargetStatus: ObservableObject {
  typealias Poll = @Sendable (GitHubWorkspaceTarget) async throws -> GitHubWorkspaceObservation

  private struct Record: Codable {
    var target: GitHubWorkspaceTarget?
    var allowsPrimary = true
    var deliveredChange: UUID?
    var read = GitHubWorkspaceReadState()
    var last: GitHubWorkspaceObservation?
    var checked: Date?
  }

  @Published var showingEditor = false
  @Published private var record: Record
  @Published private(set) var error: String?
  @Published private(set) var refreshing = false
  private struct PrimaryBody: Equatable {
    let kind: DraftPostingDescriptor.ArtifactKind
    let state: DraftPostingState
    let verified: GitHubWorkspaceTarget?
  }

  @Published private var primary: PrimaryBody?
  @Published private var primaryLifecycle: GitHubWorkspaceLifecycle?
  @Published private var primaryError: String?
  private var separatePrimary: GitHubWorkspaceTarget? {
    guard let verified = primary?.verified, verified != target else { return nil }
    return verified
  }
  private let fetchLifecycle:
    @Sendable (GitHubWorkspaceTarget) async throws -> GitHubWorkspaceLifecycle
  private let defaults: UserDefaults
  private let key: String
  let settings: WorkspaceCheckSettings
  private var settingsObservation: AnyCancellable?
  private let poll: Poll
  private let automatic: Bool
  private var task: Task<Void, Never>?
  private var stopped = false

  static func storageKey(_ id: String) -> String { "workspace-target:" + id }

  init(
    id: String, automatic: Bool, defaults: UserDefaults = ViewerProfile.defaults,
    settings: WorkspaceCheckSettings = .shared,
    fetchLifecycle:
      @escaping @Sendable (GitHubWorkspaceTarget) async throws -> GitHubWorkspaceLifecycle = {
        try await GitHubWorkspaceMonitor().lifecycle(of: $0)
      },
    poll: @escaping Poll = { try await GitHubWorkspaceMonitor().poll(target: $0) }
  ) {
    self.automatic = automatic
    self.defaults = defaults
    self.settings = settings
    self.poll = poll
    self.fetchLifecycle = fetchLifecycle
    key = Self.storageKey(id)
    if let data = defaults.data(forKey: key) {
      do { record = try JSONDecoder().decode(Record.self, from: data) } catch {
        record = Record(allowsPrimary: false)
        self.error = "Cannot read the saved workspace link. Set the link explicitly to replace it."
      }
    } else {
      record = Record()
    }
    settingsObservation = settings.objectWillChange.sink { [weak self] in
      self?.objectWillChange.send()
    }
    if automatic { refresh() }
  }

  isolated deinit { task?.cancel() }

  var target: GitHubWorkspaceTarget? { record.target }
  var unread: Bool { record.read.isUnread }
  var lastChecked: Date? { record.checked }
  var canUsePrimary: Bool { separatePrimary != nil }
  var isTrackingIssue: Bool { primary?.kind == .pullRequest && target?.kind == .issue }
  var linkState: WorkspaceTargetLabel {
    guard let lifecycle = record.last?.lifecycle, let target else {
      return .verification(error: error)
    }
    return .init(lifecycle.rawValue.capitalized, lifecycle.tone(for: target.kind))
  }

  var reasons: [WorkspaceTargetLabel] {
    var reasons: [WorkspaceTargetLabel] = []
    if unread { reasons.append(.init("New activity from someone else", .attention)) }
    if record.last?.hasUnresolvedThreads == true {
      reasons.append(.init("Unresolved review threads", .attention))
    }
    if let target {
      let ignored = Set(settings.names(for: target))
      reasons += (record.last?.failingRequiredChecks ?? []).filter { !ignored.contains($0) }
        .map { .init("Failing required check: \($0)", .negative) }
    }
    return reasons
  }

  var badge: WorkspaceTargetLabel? {
    if let primary {
      let kind = primary.kind == .pullRequest ? "PR" : "issue"
      switch primary.state {
      case .unposted: return .init("Unposted \(kind)", .pendingPublication)
      case .checking: return .init("Checking", .progress)
      case .unableToVerify: return .init("Unverified", .attention)
      case .upToDate, .stale:
        guard let verified = primary.verified else { return .init("Unverified", .attention) }
        if separatePrimary != nil {
          return primaryLifecycle.map {
            .init("\(kind) \($0.rawValue)", $0.tone(for: verified.kind))
          }
            ?? .verification(error: primaryError)
        }
      }
    }
    guard let target else { return nil }
    guard let lifecycle = record.last?.lifecycle else { return linkState }
    if lifecycle == .open, !reasons.isEmpty { return .init("Needs attention", .attention) }
    let kind = target.kind == .pullRequest ? "PR" : "Issue"
    return .init(
      "\(kind) \(lifecycle.rawValue)" + (unread ? " •" : ""), lifecycle.tone(for: target.kind))
  }

  private var badgeDescribesLink: Bool {
    target != nil && (primary == nil || primary?.verified == target)
  }
  var badgeReasons: [String] { badgeDescribesLink ? reasons.map(\.text) : [] }
  var badgeError: String? { badgeDescribesLink ? error : primaryError }

  func primaryChanged(_ tab: DocumentTab?) {
    var next: PrimaryBody?
    if let tab, let descriptor = DraftPostingDescriptor.parse(tab.fileURL),
      descriptor.contentKind == .body
    {
      let status = tab.visiblePostingStatus
      let url = status?.state == .upToDate || status?.state == .stale ? status?.remoteURL : nil
      next = PrimaryBody(
        kind: descriptor.artifactKind, state: status?.state ?? .unableToVerify,
        verified: url.flatMap(GitHubWorkspaceTarget.init(url:)))
    }
    guard next != primary else { return }
    let previous = separatePrimary
    primary = next
    if record.allowsPrimary, target == nil, let verified = next?.verified {
      bind(verified)
    } else if previous != separatePrimary {
      restartPolling()
    }
  }

  func usePrimary() { if let separatePrimary { bind(separatePrimary) } }

  /// Persist the delivery ID with the binding. Replaying a committed Pi checkpoint must not
  /// override a subsequent human edit, including an explicit removal.
  func bind(_ target: GitHubWorkspaceTarget?, changeID: UUID? = nil) {
    if let changeID, changeID == record.deliveredChange { return }
    var next = record
    if target != next.target {
      next = Record(target: target, deliveredChange: record.deliveredChange)
    }
    next.allowsPrimary = false
    if let changeID { next.deliveredChange = changeID }
    let changed = self.target != target
    guard save(next) else { return }
    if changed {
      error = nil
      restartPolling()
    }
  }

  func markSeen() {
    var next = record
    next.read.markSeen()
    _ = save(next)
  }

  private func save(_ next: Record) -> Bool {
    do {
      defaults.set(try JSONEncoder().encode(next), forKey: key)
      record = next
      return true
    } catch {
      self.error = "Cannot save workspace status: \(error.localizedDescription)"
      return false
    }
  }

  private func restartPolling() {
    task?.cancel()
    refreshing = false
    primaryLifecycle = nil
    primaryError = nil
    if automatic { refresh() }
  }

  func refresh() {
    let linked = target
    let body = separatePrimary
    guard !stopped, !refreshing, linked != nil || body != nil else { return }
    task?.cancel()
    refreshing = true
    task = Task { [weak self, poll, fetchLifecycle] in
      if let body {
        do {
          let state = try await fetchLifecycle(body)
          guard !Task.isCancelled else { return }
          self?.primaryLifecycle = state
          self?.primaryError = nil
        } catch {
          guard !Task.isCancelled else { return }
          self?.primaryError = error.localizedDescription
        }
      }
      if let linked {
        do {
          let observation = try await poll(linked)
          guard !Task.isCancelled, let self else { return }
          var next = record
          next.read.observe(observation)
          next.last = observation
          next.checked = Date()
          if save(next) { error = nil }
        } catch {
          guard !Task.isCancelled else { return }
          self?.error = error.localizedDescription
        }
      }
      guard !Task.isCancelled, let self else { return }
      refreshing = false
      if automatic { scheduleRefresh(after: error == nil && primaryError == nil ? 300 : 900) }
    }
  }

  private func scheduleRefresh(after seconds: Int) {
    task = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
      self?.refresh()
    }
  }

  func stop() {
    stopped = true
    task?.cancel()
    task = nil
  }
}
