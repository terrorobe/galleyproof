import XCTest

@testable import GalleyProof

@MainActor
final class WorkspaceTargetStatusTests: XCTestCase {
  func testSeenStatusSurvivesRestartAndCheckSettingsFollowOrganization() async throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = WorkspaceCheckSettings(defaults: defaults)
    let target = try target("github.com/Example/atlas/pull/42")
    let sibling = try self.target("github.com/example/another/pull/3")
    let other = try self.target("example.org/example/another/pull/3")
    let approval = "release/manual-approval"
    XCTAssertTrue(settings.names(for: target).isEmpty)
    settings.setNames([approval], for: sibling)
    let polls = Polls()
    func model() -> WorkspaceTargetStatus {
      WorkspaceTargetStatus(
        id: "sample", automatic: false, defaults: defaults, settings: settings,
        poll: { _ in try await polls.fetch() })
    }
    let status = model()
    func update(_ status: WorkspaceTargetStatus, _ observation: GitHubWorkspaceObservation?)
      async throws
    {
      await polls.set(observation)
      status.refresh()
      try await waitUntil { !status.refreshing }
    }
    XCTAssertNil(status.badge)
    status.bind(target)
    try await update(status, sample(at: 1, failures: [approval]))
    XCTAssertEqual(status.badge, .init("PR open", .positive))
    XCTAssertFalse(status.unread)
    try await update(status, sample(at: 2, failures: [approval, "build"]))
    XCTAssertEqual(status.badge, .init("Needs attention", .attention))
    XCTAssertTrue(status.unread)
    status.markSeen()
    XCTAssertEqual(status.reasons, [.init("Failing required check: build", .negative)])
    settings.setNames([approval, "build"], for: sibling)
    XCTAssertEqual(status.badge, .init("PR open", .positive))
    XCTAssertTrue(settings.names(for: other).isEmpty)
    XCTAssertEqual(
      WorkspaceCheckSettings(defaults: defaults).names(for: target), ["build", approval])
    try await update(status, sample(at: 2, unresolved: true))
    status.markSeen()
    XCTAssertEqual(status.reasons, [.init("Unresolved review threads", .attention)])
    try await update(status, nil)
    XCTAssertNotNil(status.error)
    XCTAssertEqual(status.badge, .init("Needs attention", .attention))
    let restored = model()
    XCTAssertEqual(restored.target, target)
    XCTAssertEqual(restored.badge, .init("Needs attention", .attention))
    try await update(restored, sample(at: 3, lifecycle: .closed))
    XCTAssertEqual(restored.badge, .init("PR closed •", .negative))
    restored.markSeen()
    XCTAssertEqual(restored.badge, .init("PR closed", .negative))
    try await update(restored, sample(at: 3, lifecycle: .merged))
    XCTAssertEqual(restored.badge, .init("PR merged", .merged))
    try await update(restored, sample(at: 4, lifecycle: .merged))
    XCTAssertEqual(model().badge, .init("PR merged •", .merged))
    restored.bind(try self.target("github.com/example/atlas/issues/7"))
    try await update(restored, sample(at: 5, lifecycle: .closed))
    XCTAssertEqual(restored.linkState, .init("Closed", .neutral))
    XCTAssertEqual(restored.badge, .init("Issue closed", .neutral))
  }

  func testPrimaryPublicationDoesNotFollowTrackingIssueOrReplaceExplicitLink() async throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let primary = try target("github.com/org/repo/pull/1")
    let manual = try target("github.com/org/repo/issues/2")
    let issuePolls = Polls()
    let bodyPolls = Polls()
    let status = WorkspaceTargetStatus(
      id: "body", automatic: false, defaults: defaults,
      fetchLifecycle: { target in
        XCTAssertEqual(target, primary)
        return try await bodyPolls.fetch().lifecycle
      },
      poll: { target in
        XCTAssertEqual(target, manual)
        return try await issuePolls.fetch()
      })
    func refresh() async throws {
      status.refresh()
      try await waitUntil { !status.refreshing }
    }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("org--repo--pr-new-topic--body.md")
    try Data("Title\n\nBody".utf8).write(to: url)
    let tab = DocumentTab(fileURL: url)
    defer { tab.prepareForClose() }
    func observe(_ state: DraftPostingState, _ target: GitHubWorkspaceTarget?) {
      tab.setPostingStatus(
        .init(
          state: state, remoteURL: target?.url, detail: nil, lastCheckedAt: nil, nextCheckAt: nil))
      status.primaryChanged(tab)
    }
    observe(.unposted, nil)
    XCTAssertEqual(status.badge, .init("Unposted PR", .pendingPublication))
    status.bind(manual)
    await issuePolls.set(sample(at: 1))
    try await refresh()
    XCTAssertEqual(status.linkState, .init("Open", .positive))
    XCTAssertTrue(status.isTrackingIssue)
    XCTAssertEqual(status.badge, .init("Unposted PR", .pendingPublication))
    observe(.checking, nil)
    XCTAssertEqual(status.badge, .init("Checking", .progress))
    observe(.unableToVerify, primary)
    XCTAssertEqual(status.badge, .init("Unverified", .attention))
    observe(.stale, primary)
    XCTAssertEqual(status.badge, .init("Checking", .progress))
    await issuePolls.set(sample(at: 2))
    try await refresh()
    XCTAssertEqual(status.badge, .init("Unverified", .attention))
    XCTAssertTrue(status.unread)
    XCTAssertTrue(status.badgeReasons.isEmpty)
    let states: [(GitHubWorkspaceLifecycle, WorkspaceTone)] = [
      (.open, .positive), (.closed, .negative), (.merged, .merged),
    ]
    for (state, tone) in states {
      await bodyPolls.set(sample(at: 3, lifecycle: state))
      try await refresh()
      XCTAssertEqual(status.badge, .init("PR \(state.rawValue)", tone))
      XCTAssertEqual(status.linkState, .init("Open", .positive))
    }
    observe(.upToDate, primary)
    XCTAssertEqual(status.target, manual)
    let unlinked = WorkspaceTargetStatus(id: "automatic-link", automatic: false, defaults: defaults)
    unlinked.primaryChanged(tab)
    XCTAssertEqual(unlinked.target, primary)
    status.primaryChanged(nil)
    XCTAssertEqual(status.badge, .init("Needs attention", .attention))
    observe(.upToDate, primary)
    status.bind(nil)
    observe(.upToDate, primary)
    XCTAssertNil(status.target)
    status.usePrimary()
    XCTAssertEqual(status.target, primary)
    status.primaryChanged(nil)
    XCTAssertEqual(status.target, primary)
  }

  private func target(_ address: String) throws -> GitHubWorkspaceTarget {
    try XCTUnwrap(GitHubWorkspaceTarget(url: XCTUnwrap(URL(string: "https://" + address))))
  }

  private func sample(
    at time: TimeInterval, lifecycle: GitHubWorkspaceLifecycle = .open,
    failures: [String] = [], unresolved: Bool = false
  ) -> GitHubWorkspaceObservation {
    .init(
      lifecycle: lifecycle, viewerLogin: "me", hasUnresolvedThreads: unresolved,
      failingRequiredChecks: failures,
      activity: ["timeline": .init(timestamp: Date(timeIntervalSince1970: time), ids: ["event"])])
  }

  private actor Polls {
    var result: GitHubWorkspaceObservation?
    func set(_ result: GitHubWorkspaceObservation?) { self.result = result }
    func fetch() throws -> GitHubWorkspaceObservation {
      guard let result else { throw URLError(.notConnectedToInternet) }
      return result
    }
  }
}
