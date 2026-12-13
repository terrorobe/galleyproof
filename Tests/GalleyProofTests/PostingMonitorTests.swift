import Foundation
import XCTest

@testable import GalleyProof

@MainActor
final class PostingMonitorTests: XCTestCase {
  func testMatchesActivityMarksEditsStaleAndStopsAfterRemoteCatchesUp() async throws {
    let fixture = try PostingMonitorFixture()
    defer { fixture.remove() }
    let clock = TestClock(Date(timeIntervalSince1970: 2_000_000_000))
    let original = fixture.candidate()
    let updated = fixture.candidate(body: "Updated body\n")
    let api = FakePostingAPI(feedCandidates: [original], fetchedCandidate: original)
    let monitor = PostingMonitor(
      api: api,
      stateStore: fixture.stateStore,
      now: { clock.date },
      startTimer: false
    )
    let tab = DocumentTab(fileURL: fixture.fileURL, postingMonitor: monitor)
    defer { tab.prepareForClose() }

    monitor.tick()
    try await waitUntil { tab.postingStatus?.state == .upToDate }

    XCTAssertEqual(tab.postingStatus?.remoteURL?.absoluteString, original.htmlURL)
    var counts = await api.counts()
    XCTAssertEqual(counts.activity, 1)

    await api.setFetchedCandidate(updated)
    try fixture.write("Title\n\nUpdated body\n")
    tab.forceRefresh()

    XCTAssertEqual(tab.postingStatus?.state, .stale)

    clock.advance(by: 61)
    monitor.tick()
    try await waitUntil { tab.postingStatus?.state == .upToDate }
    counts = await api.counts()
    XCTAssertEqual(counts.activity, 2)

    clock.advance(by: 3_600)
    monitor.tick()
    try await Task.sleep(for: .milliseconds(100))
    counts = await api.counts()
    XCTAssertEqual(counts.activity, 2)
  }

  func testHistoricalEventDoesNotConfirmChangedRemoteContent() async throws {
    let fixture = try PostingMonitorFixture()
    defer { fixture.remove() }
    let clock = TestClock(Date(timeIntervalSince1970: 2_000_000_000))
    let historicalEvent = fixture.candidate()
    let currentRemote = fixture.candidate(body: "Changed remotely\n")
    let api = FakePostingAPI(
      feedCandidates: [historicalEvent],
      fetchedCandidate: currentRemote,
      discoveredCandidates: [currentRemote]
    )
    let monitor = PostingMonitor(
      api: api,
      stateStore: fixture.stateStore,
      now: { clock.date },
      startTimer: false
    )
    let tab = DocumentTab(fileURL: fixture.fileURL, postingMonitor: monitor)
    defer { tab.prepareForClose() }

    monitor.tick()
    try await waitUntil { tab.postingStatus?.state != .checking }

    XCTAssertEqual(tab.postingStatus?.state, .unposted)
    XCTAssertNil(tab.postingStatus?.remoteURL)
  }

  func testDoesNotGuessWhenMultiplePostsHaveIdenticalContent() async throws {
    let fixture = try PostingMonitorFixture()
    defer { fixture.remove() }
    let clock = TestClock(Date(timeIntervalSince1970: 2_000_000_000))
    let first = fixture.candidate()
    let second = RemotePostingCandidate(
      repository: first.repository,
      artifactKind: first.artifactKind,
      artifactNumber: 43,
      contentKind: first.contentKind,
      author: first.author,
      title: first.title,
      body: first.body,
      htmlURL: "https://github.com/sample-user/project/issues/43",
      apiURL: "https://api.github.com/repos/sample-user/project/issues/43",
      databaseID: 43,
      inReplyToID: nil,
      createdAt: first.createdAt
    )
    let api = FakePostingAPI(feedCandidates: [first, second], fetchedCandidate: nil)
    let monitor = PostingMonitor(
      api: api,
      stateStore: fixture.stateStore,
      now: { clock.date },
      startTimer: false
    )
    let tab = DocumentTab(fileURL: fixture.fileURL, postingMonitor: monitor)
    defer { tab.prepareForClose() }

    monitor.tick()
    try await waitUntil { tab.postingStatus?.state == .unableToVerify }

    XCTAssertNil(tab.postingStatus?.remoteURL)
  }

  func testExistingEditedCommentIsNotRejectedByCreationDate() async throws {
    let fixture = try PostingMonitorFixture()
    defer { fixture.remove() }
    let commentURL = fixture.root.appendingPathComponent(
      "sample-user--project--issue-42--comment-initial.md")
    try FileManager.default.moveItem(at: fixture.fileURL, to: commentURL)
    try "Existing comment\n".write(to: commentURL, atomically: true, encoding: .utf8)
    let clock = TestClock(Date(timeIntervalSince1970: 2_000_000_000))
    let candidate = RemotePostingCandidate(
      repository: "sample-user/project",
      artifactKind: .issue,
      artifactNumber: 42,
      contentKind: .issueComment,
      author: "sample-user",
      title: nil,
      body: "Existing comment\n",
      htmlURL: "https://github.com/sample-user/project/issues/42#issuecomment-1",
      apiURL: "https://api.github.com/repos/sample-user/project/issues/comments/1",
      databaseID: 1,
      inReplyToID: nil,
      createdAt: clock.date.addingTimeInterval(-10 * 24 * 60 * 60)
    )
    let api = FakePostingAPI(feedCandidates: [candidate], fetchedCandidate: candidate)
    let monitor = PostingMonitor(
      api: api,
      stateStore: fixture.stateStore,
      now: { clock.date },
      startTimer: false
    )
    let tab = DocumentTab(fileURL: commentURL, postingMonitor: monitor)
    defer { tab.prepareForClose() }

    monitor.tick()
    try await waitUntil { tab.postingStatus?.state == .upToDate }

    XCTAssertEqual(tab.postingStatus?.remoteURL?.absoluteString, candidate.htmlURL)
  }

  func testReviewReplyRequiresMatchingAnchor() async throws {
    let fixture = try PostingMonitorFixture()
    defer { fixture.remove() }
    let replyURL = fixture.root.appendingPathComponent(
      "sample-user--project--pr-42--reply-reviewcomment-123.md")
    try FileManager.default.moveItem(at: fixture.fileURL, to: replyURL)
    try "Reply text\n".write(to: replyURL, atomically: true, encoding: .utf8)
    let clock = TestClock(Date(timeIntervalSince1970: 2_000_000_000))
    let wrong = fixture.reviewCommentCandidate(
      htmlURL: "https://github.com/sample-user/project/pull/42#discussion_r1",
      databaseID: 1,
      inReplyToID: 999
    )
    let right = fixture.reviewCommentCandidate(
      htmlURL: "https://github.com/sample-user/project/pull/42#discussion_r2",
      databaseID: 2,
      inReplyToID: 123
    )
    let api = FakePostingAPI(feedCandidates: [wrong, right], fetchedCandidate: right)
    let monitor = PostingMonitor(
      api: api,
      stateStore: fixture.stateStore,
      now: { clock.date },
      startTimer: false
    )
    let tab = DocumentTab(fileURL: replyURL, postingMonitor: monitor)
    defer { tab.prepareForClose() }

    monitor.tick()
    try await waitUntil { tab.postingStatus?.state == .upToDate }

    XCTAssertEqual(tab.postingStatus?.remoteURL?.absoluteString, right.htmlURL)

    let differentAnchorURL = fixture.root.appendingPathComponent(
      "sample-user--project--pr-42--reply-reviewcomment-456.md")
    try FileManager.default.moveItem(at: replyURL, to: differentAnchorURL)
    try await waitUntil { tab.fileURL == differentAnchorURL.canonicalFileURL }
    XCTAssertEqual(tab.postingStatus?.state, .unableToVerify)
    XCTAssertNil(tab.postingStatus?.remoteURL)
  }

  func testPersistsConfirmedBindingWithoutPollingAfterRestart() async throws {
    let fixture = try PostingMonitorFixture()
    defer { fixture.remove() }
    let clock = TestClock(Date(timeIntervalSince1970: 2_000_000_000))
    try fixture.write("Title\nOriginal body\n")
    let candidate = fixture.candidate()
    let firstAPI = FakePostingAPI(feedCandidates: [candidate], fetchedCandidate: candidate)
    var firstMonitor: PostingMonitor? = PostingMonitor(
      api: firstAPI,
      stateStore: fixture.stateStore,
      now: { clock.date },
      startTimer: false
    )
    var firstTab: DocumentTab? = DocumentTab(
      fileURL: fixture.fileURL,
      postingMonitor: firstMonitor
    )
    firstMonitor?.tick()
    try await waitUntil { firstTab?.postingStatus?.state == .upToDate }
    firstTab?.prepareForClose()
    firstTab = nil
    firstMonitor = nil

    // The verified remote fingerprint predates the local separator edit.
    try fixture.write("Title\n\nOriginal body\n")
    let secondAPI = FakePostingAPI(feedCandidates: [], fetchedCandidate: candidate)
    let secondMonitor = PostingMonitor(
      api: secondAPI,
      stateStore: fixture.stateStore,
      now: { clock.date },
      startTimer: false
    )
    let secondTab = DocumentTab(
      fileURL: fixture.fileURL,
      postingMonitor: secondMonitor
    )
    defer { secondTab.prepareForClose() }

    XCTAssertEqual(secondTab.postingStatus?.state, .upToDate)
    XCTAssertEqual(secondTab.postingStatus?.remoteURL?.absoluteString, candidate.htmlURL)
    secondMonitor.tick()
    try await Task.sleep(for: .milliseconds(50))
    let counts = await secondAPI.counts()
    XCTAssertEqual(counts.activity, 0)
  }

  func testDueExactFallbackRunsWhenActivityFeedFails() async throws {
    let fixture = try PostingMonitorFixture()
    defer { fixture.remove() }
    let numberedURL = fixture.root.appendingPathComponent(
      "sample-user--project--issue-42--body.md")
    try FileManager.default.moveItem(at: fixture.fileURL, to: numberedURL)
    let clock = TestClock(Date(timeIntervalSince1970: 2_000_000_000))
    let candidate = fixture.candidate()
    let api = FakePostingAPI(
      feedCandidates: [],
      fetchedCandidate: candidate,
      failActivity: true
    )
    let monitor = PostingMonitor(
      api: api,
      stateStore: fixture.stateStore,
      now: { clock.date },
      startTimer: false
    )
    let tab = DocumentTab(fileURL: numberedURL, postingMonitor: monitor)
    defer { tab.prepareForClose() }

    monitor.tick()
    try await waitUntil { tab.postingStatus?.state == .upToDate }

    let counts = await api.counts()
    XCTAssertEqual(counts.activity, 1)
    XCTAssertEqual(counts.fetch, 1)
  }

  func testActivePiEditSuspendsPollingUntilSettlement() async throws {
    let fixture = try PostingMonitorFixture()
    defer { fixture.remove() }
    let clock = TestClock(Date(timeIntervalSince1970: 2_000_000_000))
    let original = fixture.candidate()
    let updated = fixture.candidate(body: "Updated body\n")
    let api = FakePostingAPI(feedCandidates: [original], fetchedCandidate: original)
    let monitor = PostingMonitor(
      api: api,
      stateStore: fixture.stateStore,
      now: { clock.date },
      startTimer: false
    )
    let tab = DocumentTab(fileURL: fixture.fileURL, postingMonitor: monitor)
    defer { tab.prepareForClose() }
    monitor.tick()
    try await waitUntil { tab.postingStatus?.state == .upToDate }

    tab.beginSessionActivity()
    await api.setFetchedCandidate(updated)
    try fixture.write("Title\n\nUpdated body\n")
    tab.forceRefresh()
    clock.advance(by: 61)
    monitor.tick()
    try await Task.sleep(for: .milliseconds(100))

    var counts = await api.counts()
    XCTAssertEqual(counts.activity, 1)
    XCTAssertEqual(tab.postingStatus?.state, .stale)

    tab.settleSessionActivity()
    monitor.tick()
    try await waitUntil { tab.postingStatus?.state == .upToDate }
    counts = await api.counts()
    XCTAssertEqual(counts.activity, 2)
  }

  func testAsyncFallbackDoesNotOverwriteNewerFocusState() async throws {
    let fixture = try PostingMonitorFixture()
    defer { fixture.remove() }
    let numberedURL = fixture.root.appendingPathComponent(
      "sample-user--project--issue-42--body.md")
    try FileManager.default.moveItem(at: fixture.fileURL, to: numberedURL)
    let clock = TestClock(Date(timeIntervalSince1970: 2_000_000_000))
    let candidate = fixture.candidate()
    let api = FakePostingAPI(
      feedCandidates: [],
      fetchedCandidate: candidate,
      fetchDelay: .milliseconds(200)
    )
    let monitor = PostingMonitor(
      api: api,
      stateStore: fixture.stateStore,
      now: { clock.date },
      startTimer: false
    )
    let tab = DocumentTab(fileURL: numberedURL, postingMonitor: monitor)
    defer { tab.prepareForClose() }

    monitor.tick()
    try await Task.sleep(for: .milliseconds(50))
    monitor.documentDidFocus(tab)
    try await Task.sleep(for: .milliseconds(250))

    let record = try XCTUnwrap(fixture.stateStore.load().documents[numberedURL.path])
    XCTAssertNil(record.deselectedAt)
    XCTAssertNotEqual(tab.postingStatus?.state, .upToDate)
  }

  func testRevertingAnEditStartsANewUpToDateInterval() async throws {
    let fixture = try PostingMonitorFixture()
    defer { fixture.remove() }
    let clock = TestClock(Date(timeIntervalSince1970: 2_000_000_000))
    let candidate = fixture.candidate()
    let api = FakePostingAPI(feedCandidates: [candidate], fetchedCandidate: candidate)
    let monitor = PostingMonitor(
      api: api,
      stateStore: fixture.stateStore,
      now: { clock.date },
      startTimer: false
    )
    let tab = DocumentTab(fileURL: fixture.fileURL, postingMonitor: monitor)
    defer { tab.prepareForClose() }
    monitor.tick()
    try await waitUntil { tab.postingStatus?.state == .upToDate }
    clock.advance(by: 120)

    try fixture.write("Title\n\nChanged locally\n")
    tab.forceRefresh()
    try fixture.write("Title\n\nOriginal body\n")
    tab.forceRefresh()

    let record = try XCTUnwrap(fixture.stateStore.load().documents[fixture.fileURL.path])
    XCTAssertEqual(record.state, .upToDate)
    XCTAssertEqual(record.upToDateSince, clock.date)
  }

  func testOnlyServerBackoffStopsRemainingFallbackRequests() async throws {
    for (status, delay, expected) in [(404, nil as TimeInterval?, 2), (429, 3_600, 1)] {
      try await checkFallbackRequests(status: status, retryAfter: delay, expected: expected)
    }
  }

  private func checkFallbackRequests(status: Int, retryAfter: TimeInterval?, expected: Int)
    async throws
  {
    let fixture = try PostingMonitorFixture()
    defer { fixture.remove() }
    let firstURL = fixture.root.appendingPathComponent(
      "sample-user--project--issue-42--body.md")
    let secondURL = fixture.root.appendingPathComponent(
      "sample-user--project--issue-43--body.md")
    try FileManager.default.moveItem(at: fixture.fileURL, to: firstURL)
    try "Second title\n\nSecond body\n".write(
      to: secondURL, atomically: true, encoding: .utf8)
    let clock = TestClock(Date(timeIntervalSince1970: 2_000_000_000))
    let error = GitHubPostingAPIRequestError(
      status: status, retryAfter: retryAfter, minimumPollInterval: nil)
    let api = FakePostingAPI(
      feedCandidates: [],
      fetchedCandidate: nil,
      fetchRequestError: error
    )
    let monitor = PostingMonitor(
      api: api,
      stateStore: fixture.stateStore,
      now: { clock.date },
      startTimer: false
    )
    let firstTab = DocumentTab(fileURL: firstURL, postingMonitor: monitor)
    let secondTab = DocumentTab(fileURL: secondURL, postingMonitor: monitor)
    defer {
      firstTab.prepareForClose()
      secondTab.prepareForClose()
    }

    monitor.tick()
    try await waitUntil {
      [firstTab, secondTab].filter { $0.postingStatus?.state == .unableToVerify }.count == expected
    }
    let counts = await api.counts()
    XCTAssertEqual(counts.fetch, expected)
  }

  func testServerBackoffBlocksWakeupsAndDirectFallback() async throws {
    let fixture = try PostingMonitorFixture()
    defer { fixture.remove() }
    let numberedURL = fixture.root.appendingPathComponent(
      "sample-user--project--issue-42--body.md")
    try FileManager.default.moveItem(at: fixture.fileURL, to: numberedURL)
    let clock = TestClock(Date(timeIntervalSince1970: 2_000_000_000))
    let error = GitHubPostingAPIRequestError(
      status: 429,
      retryAfter: 3_600,
      minimumPollInterval: 60
    )
    let api = FakePostingAPI(
      feedCandidates: [],
      fetchedCandidate: fixture.candidate(),
      activityRequestError: error
    )
    let monitor = PostingMonitor(
      api: api,
      stateStore: fixture.stateStore,
      now: { clock.date },
      startTimer: false
    )
    let tab = DocumentTab(fileURL: numberedURL, postingMonitor: monitor)
    defer { tab.prepareForClose() }

    monitor.tick()
    try await waitUntil { tab.postingStatus?.state == .unableToVerify }
    var counts = await api.counts()
    XCTAssertEqual(counts.activity, 1)
    XCTAssertEqual(counts.fetch, 0)

    clock.advance(by: 61)
    monitor.documentDidFocus(tab)
    monitor.tick()
    try await Task.sleep(for: .milliseconds(50))
    counts = await api.counts()
    XCTAssertEqual(counts.activity, 1)
    XCTAssertEqual(counts.fetch, 0)

    clock.advance(by: 3_539)
    monitor.tick()
    try await waitUntil { await api.counts().activity == 2 }
  }

  func testServerPollMinimumAlsoConstrainsSlowCohort() async throws {
    let fixture = try PostingMonitorFixture()
    defer { fixture.remove() }
    let clock = TestClock(Date(timeIntervalSince1970: 2_000_000_000))
    let api = FakePostingAPI(
      feedCandidates: [],
      fetchedCandidate: nil,
      minimumPollInterval: 1_200
    )
    let monitor = PostingMonitor(
      api: api,
      stateStore: fixture.stateStore,
      now: { clock.date },
      startTimer: false
    )
    let tab = DocumentTab(fileURL: fixture.fileURL, postingMonitor: monitor)
    defer { tab.prepareForClose() }

    monitor.tick()
    try await waitUntil { await api.counts().activity == 1 }
    clock.advance(by: 1_199)
    monitor.tick()
    try await Task.sleep(for: .milliseconds(50))
    var counts = await api.counts()
    XCTAssertEqual(counts.activity, 1)

    clock.advance(by: 1)
    monitor.tick()
    try await waitUntil { await api.counts().activity == 2 }
    clock.advance(by: 1_199)
    monitor.tick()
    try await Task.sleep(for: .milliseconds(50))
    counts = await api.counts()
    XCTAssertEqual(counts.activity, 2)

    clock.advance(by: 1)
    monitor.tick()
    try await waitUntil { await api.counts().activity == 3 }
  }

  func testProgrammaticFocusRecordsPreviousTabDeselection() throws {
    let fixture = try PostingMonitorFixture()
    defer { fixture.remove() }
    let secondURL = fixture.root.appendingPathComponent(
      "sample-user--project--issue-new-second--body.md")
    try "Second title\n\nSecond body\n".write(
      to: secondURL, atomically: true, encoding: .utf8)
    let clock = TestClock(Date(timeIntervalSince1970: 2_000_000_000))
    let api = FakePostingAPI(feedCandidates: [], fetchedCandidate: nil)
    let monitor = PostingMonitor(
      api: api,
      stateStore: fixture.stateStore,
      now: { clock.date },
      startTimer: false
    )
    let workspace = WorkspaceController(postingMonitor: monitor, suppressWindowPresentation: true)
    defer { workspace.closeAll() }

    workspace.open(fixture.fileURL)
    XCTAssertNil(fixture.stateStore.load().documents[fixture.fileURL.path]?.deselectedAt)
    clock.advance(by: 10)
    workspace.open(secondURL, focus: false)

    XCTAssertEqual(
      fixture.stateStore.load().documents[fixture.fileURL.path]?.deselectedAt,
      clock.date
    )
  }

  func testAutoCloseAbortsAfterRefocusDuringRemoteCheck() async throws {
    let fixture = try PostingMonitorFixture()
    defer { fixture.remove() }
    let clock = TestClock(Date(timeIntervalSince1970: 2_000_000_000))
    let candidate = fixture.candidate()
    let api = FakePostingAPI(
      feedCandidates: [candidate],
      fetchedCandidate: candidate,
      fetchDelay: .milliseconds(200)
    )
    let monitor = PostingMonitor(
      api: api,
      stateStore: fixture.stateStore,
      now: { clock.date },
      startTimer: false
    )
    let tab = DocumentTab(fileURL: fixture.fileURL, postingMonitor: monitor)
    defer { tab.prepareForClose() }
    var closed = false
    monitor.canAutoClose = { _ in true }
    monitor.onAutoClose = { _ in closed = true }
    monitor.tick()
    try await waitUntil { tab.postingStatus?.state == .upToDate }
    clock.advance(by: PostingMonitor.autoCloseAge + PostingMonitor.autoCloseFocusGrace)

    monitor.tick()
    try await Task.sleep(for: .milliseconds(50))
    monitor.documentDidFocus(tab)
    monitor.documentDidLoseFocus(tab)
    try await Task.sleep(for: .milliseconds(250))

    XCTAssertFalse(closed)
  }

  func testAutoCloseAbortsForUnobservedDiskEdit() async throws {
    let fixture = try PostingMonitorFixture()
    defer { fixture.remove() }
    let clock = TestClock(Date(timeIntervalSince1970: 2_000_000_000))
    let candidate = fixture.candidate()
    let api = FakePostingAPI(
      feedCandidates: [candidate],
      fetchedCandidate: candidate,
      fetchDelay: .milliseconds(200)
    )
    let monitor = PostingMonitor(
      api: api,
      stateStore: fixture.stateStore,
      now: { clock.date },
      startTimer: false
    )
    let tab = DocumentTab(fileURL: fixture.fileURL, postingMonitor: monitor)
    defer { tab.prepareForClose() }
    var closed = false
    monitor.canAutoClose = { _ in true }
    monitor.onAutoClose = { _ in closed = true }
    monitor.tick()
    try await waitUntil { tab.postingStatus?.state == .upToDate }
    clock.advance(by: PostingMonitor.autoCloseAge + PostingMonitor.autoCloseFocusGrace)

    monitor.tick()
    try fixture.write("Title\n\nUnobserved edit\n")
    try await Task.sleep(for: .milliseconds(300))

    XCTAssertFalse(closed)
    XCTAssertEqual(tab.postingStatus?.state, .stale)
  }

  func testReopeningStaleDraftResetsAutoCloseAge() async throws {
    let fixture = try PostingMonitorFixture()
    defer { fixture.remove() }
    let clock = TestClock(Date(timeIntervalSince1970: 2_000_000_000))
    let candidate = fixture.candidate()
    let api = FakePostingAPI(feedCandidates: [candidate], fetchedCandidate: candidate)
    let monitor = PostingMonitor(
      api: api,
      stateStore: fixture.stateStore,
      now: { clock.date },
      startTimer: false
    )
    var tab: DocumentTab? = DocumentTab(fileURL: fixture.fileURL, postingMonitor: monitor)
    var closedTabID: UUID?
    monitor.canAutoClose = { _ in true }
    monitor.onAutoClose = { closedTabID = $0 }
    monitor.tick()
    try await waitUntil { tab?.postingStatus?.state == .upToDate }

    try fixture.write("Title\n\nChanged locally\n")
    tab?.forceRefresh()
    XCTAssertEqual(tab?.postingStatus?.state, .stale)
    clock.advance(by: PostingMonitor.autoCloseAge)

    tab?.prepareForClose()
    tab = DocumentTab(fileURL: fixture.fileURL, postingMonitor: monitor)
    let reopenedTab = try XCTUnwrap(tab)
    defer { reopenedTab.prepareForClose() }
    monitor.documentDidFocus(reopenedTab)
    monitor.documentDidLoseFocus(reopenedTab)

    clock.advance(by: PostingMonitor.autoCloseAge - 1)
    monitor.tick()
    try await Task.sleep(for: .milliseconds(50))
    XCTAssertNil(closedTabID)

    clock.advance(by: 1)
    monitor.tick()
    try await waitUntil { closedTabID == reopenedTab.id }
  }

  func testAutoClosesStaleDraftAfterOneHour() async throws {
    let fixture = try PostingMonitorFixture()
    defer { fixture.remove() }
    let clock = TestClock(Date(timeIntervalSince1970: 2_000_000_000))
    let candidate = fixture.candidate()
    let api = FakePostingAPI(feedCandidates: [candidate], fetchedCandidate: candidate)
    let monitor = PostingMonitor(
      api: api,
      stateStore: fixture.stateStore,
      now: { clock.date },
      startTimer: false
    )
    let tab = DocumentTab(fileURL: fixture.fileURL, postingMonitor: monitor)
    defer { tab.prepareForClose() }
    var closed = false
    monitor.canAutoClose = { _ in true }
    monitor.onAutoClose = { _ in closed = true }
    monitor.tick()
    try await waitUntil { tab.postingStatus?.state == .upToDate }

    try fixture.write("Title\n\nChanged locally\n")
    tab.forceRefresh()
    XCTAssertEqual(tab.postingStatus?.state, .stale)

    clock.advance(by: PostingMonitor.autoCloseAge - 1)
    monitor.tick()
    try await Task.sleep(for: .milliseconds(50))
    XCTAssertFalse(closed)

    clock.advance(by: 1)
    monitor.tick()
    try await waitUntil { closed }
  }

  func testUnpostedAutoCloseIgnoresSaturdayAndSunday() async throws {
    let fixture = try PostingMonitorFixture()
    defer { fixture.remove() }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
    let fridayAtNoon = try XCTUnwrap(
      calendar.date(from: DateComponents(year: 2024, month: 1, day: 5, hour: 12)))
    let clock = TestClock(fridayAtNoon)
    let api = FakePostingAPI(feedCandidates: [], fetchedCandidate: nil)
    let monitor = PostingMonitor(
      api: api,
      stateStore: fixture.stateStore,
      now: { clock.date },
      calendar: calendar,
      startTimer: false
    )
    let tab = DocumentTab(fileURL: fixture.fileURL, postingMonitor: monitor)
    defer { tab.prepareForClose() }
    var closed = false
    monitor.canAutoClose = { _ in true }
    monitor.onAutoClose = { _ in closed = true }
    monitor.tick()
    try await waitUntil { tab.postingStatus?.state == .unposted }

    clock.advance(by: 3 * 24 * 60 * 60)
    monitor.tick()
    try await Task.sleep(for: .milliseconds(50))
    XCTAssertFalse(closed)

    clock.advance(by: 24 * 60 * 60 - 1)
    monitor.tick()
    try await Task.sleep(for: .milliseconds(50))
    XCTAssertFalse(closed)

    clock.advance(by: 1)
    monitor.tick()
    try await waitUntil { closed }
  }

  func testUsesHotThenSlowSingleFeedCadence() async throws {
    let fixture = try PostingMonitorFixture()
    defer { fixture.remove() }
    let clock = TestClock(Date(timeIntervalSince1970: 2_000_000_000))
    let api = FakePostingAPI(feedCandidates: [], fetchedCandidate: nil)
    let monitor = PostingMonitor(
      api: api,
      stateStore: fixture.stateStore,
      now: { clock.date },
      startTimer: false
    )
    let tab = DocumentTab(fileURL: fixture.fileURL, postingMonitor: monitor)
    defer { tab.prepareForClose() }

    monitor.tick()
    try await waitUntil { await api.counts().activity == 1 }
    XCTAssertEqual(tab.postingStatus?.state, .unposted)

    clock.advance(by: 59)
    monitor.tick()
    try await Task.sleep(for: .milliseconds(50))
    var counts = await api.counts()
    XCTAssertEqual(counts.activity, 1)

    clock.advance(by: 1)
    monitor.tick()
    try await waitUntil { await api.counts().activity == 2 }

    clock.advance(by: 540)
    monitor.tick()
    try await waitUntil { await api.counts().activity == 3 }

    clock.advance(by: PostingMonitor.slowPollInterval - 1)
    monitor.tick()
    try await Task.sleep(for: .milliseconds(50))
    counts = await api.counts()
    XCTAssertEqual(counts.activity, 3)

    clock.advance(by: 1)
    monitor.tick()
    try await waitUntil { await api.counts().activity == 4 }
  }

  func testNumberedDraftUsesExactTargetWithoutActivityMatch() async throws {
    let fixture = try PostingMonitorFixture()
    defer { fixture.remove() }
    let numberedURL = fixture.root.appendingPathComponent(
      "sample-user--project--issue-42--body.md")
    try FileManager.default.moveItem(at: fixture.fileURL, to: numberedURL)
    let clock = TestClock(Date(timeIntervalSince1970: 2_000_000_000))
    let candidate = fixture.candidate()
    let api = FakePostingAPI(feedCandidates: [], fetchedCandidate: candidate)
    let monitor = PostingMonitor(
      api: api,
      stateStore: fixture.stateStore,
      now: { clock.date },
      startTimer: false
    )
    let tab = DocumentTab(fileURL: numberedURL, postingMonitor: monitor)
    defer { tab.prepareForClose() }

    monitor.tick()
    try await waitUntil { tab.postingStatus?.state == .upToDate }

    XCTAssertEqual(tab.postingStatus?.remoteURL?.absoluteString, candidate.htmlURL)
  }

  func testVerifiedNumberedDraftReportsWhichFieldDiffers() async throws {
    for (content, expected) in [
      ("Changed title\n\nOriginal body\n", "Title differs"),
      ("Title\n\nChanged body\n", "Body differs"),
      ("Changed title\n\nChanged body\n", "Title and body differ"),
    ] {
      let fixture = try PostingMonitorFixture()
      defer { fixture.remove() }
      let numberedURL = fixture.root.appendingPathComponent(
        "sample-user--project--issue-42--body.md")
      try Data(content.utf8).write(to: numberedURL)
      let monitor = PostingMonitor(
        api: FakePostingAPI(feedCandidates: [], fetchedCandidate: fixture.candidate()),
        stateStore: fixture.stateStore, startTimer: false)
      let tab = DocumentTab(fileURL: numberedURL, postingMonitor: monitor)
      defer { tab.prepareForClose() }
      monitor.tick()
      try await waitUntil { tab.postingStatus?.state == .stale }
      XCTAssertEqual(tab.postingStatus?.detail, expected)
    }
  }

  func testNumberedRenameVerifiesImmediatelyDuringPiActivity() async throws {
    let fixture = try PostingMonitorFixture()
    defer { fixture.remove() }
    let clock = TestClock(Date(timeIntervalSince1970: 2_000_000_000))
    let candidate = fixture.candidate()
    let api = FakePostingAPI(feedCandidates: [], fetchedCandidate: candidate)
    let monitor = PostingMonitor(
      api: api,
      stateStore: fixture.stateStore,
      now: { clock.date },
      startTimer: false
    )
    let tab = DocumentTab(fileURL: fixture.fileURL, postingMonitor: monitor)
    defer { tab.prepareForClose() }
    monitor.tick()
    try await waitUntil { tab.postingStatus?.state == .unposted }
    let countsBeforeRename = await api.counts()
    tab.beginSessionActivity()
    let numberedURL = fixture.root.appendingPathComponent(
      "sample-user--project--issue-42--body.md")

    try FileManager.default.moveItem(at: fixture.fileURL, to: numberedURL)
    try await waitUntil { tab.postingStatus?.state == .upToDate }

    let countsAfterRename = await api.counts()
    XCTAssertEqual(tab.fileURL, numberedURL.canonicalFileURL)
    XCTAssertTrue(tab.isSessionActivityActive)
    XCTAssertEqual(tab.postingStatus?.remoteURL?.absoluteString, candidate.htmlURL)
    XCTAssertEqual(countsAfterRename.activity, countsBeforeRename.activity)
    XCTAssertEqual(countsAfterRename.fetch, countsBeforeRename.fetch + 1)
  }

  func testNumberedRenameKeepsConfirmedPostingState() async throws {
    let fixture = try PostingMonitorFixture()
    defer { fixture.remove() }
    let clock = TestClock(Date(timeIntervalSince1970: 2_000_000_000))
    let candidate = fixture.candidate()
    let api = FakePostingAPI(feedCandidates: [candidate], fetchedCandidate: candidate)
    let monitor = PostingMonitor(
      api: api,
      stateStore: fixture.stateStore,
      now: { clock.date },
      startTimer: false
    )
    let tab = DocumentTab(fileURL: fixture.fileURL, postingMonitor: monitor)
    defer { tab.prepareForClose() }
    monitor.tick()
    try await waitUntil { tab.postingStatus?.state == .upToDate }
    let numberedURL = fixture.root.appendingPathComponent(
      "sample-user--project--issue-42--body.md")

    try FileManager.default.moveItem(at: fixture.fileURL, to: numberedURL)
    try await waitUntil { tab.fileURL == numberedURL.canonicalFileURL }

    XCTAssertEqual(tab.postingStatus?.state, .upToDate)
    XCTAssertEqual(tab.postingStatus?.remoteURL?.absoluteString, candidate.htmlURL)
  }

  func testConflictingNumberedRenameDoesNotGuessTheTarget() async throws {
    let fixture = try PostingMonitorFixture()
    defer { fixture.remove() }
    let clock = TestClock(Date(timeIntervalSince1970: 2_000_000_000))
    let candidate = fixture.candidate()
    let api = FakePostingAPI(feedCandidates: [candidate], fetchedCandidate: candidate)
    let monitor = PostingMonitor(
      api: api,
      stateStore: fixture.stateStore,
      now: { clock.date },
      startTimer: false
    )
    let tab = DocumentTab(fileURL: fixture.fileURL, postingMonitor: monitor)
    defer { tab.prepareForClose() }
    monitor.tick()
    try await waitUntil { tab.postingStatus?.state == .upToDate }
    let conflictingURL = fixture.root.appendingPathComponent(
      "sample-user--project--issue-43--body.md")

    try FileManager.default.moveItem(at: fixture.fileURL, to: conflictingURL)
    try await waitUntil { tab.fileURL == conflictingURL.canonicalFileURL }

    XCTAssertEqual(tab.postingStatus?.state, .unableToVerify)
    XCTAssertTrue(tab.postingStatus?.detail?.contains("disagree") == true)
  }

  func testAutoClosesOnlyAfterFreshMatchingCheck() async throws {
    let fixture = try PostingMonitorFixture()
    defer { fixture.remove() }
    let clock = TestClock(Date(timeIntervalSince1970: 2_000_000_000))
    let candidate = fixture.candidate()
    let api = FakePostingAPI(feedCandidates: [candidate], fetchedCandidate: candidate)
    let monitor = PostingMonitor(
      api: api,
      stateStore: fixture.stateStore,
      now: { clock.date },
      startTimer: false
    )
    let tab = DocumentTab(fileURL: fixture.fileURL, postingMonitor: monitor)
    defer { tab.prepareForClose() }
    var closedTabID: UUID?
    monitor.canAutoClose = { _ in true }
    monitor.onAutoClose = { closedTabID = $0 }

    monitor.tick()
    try await waitUntil { tab.postingStatus?.state == .upToDate }

    clock.advance(by: PostingMonitor.autoCloseAge)
    monitor.documentDidFocus(tab)
    monitor.documentDidLoseFocus(tab)
    monitor.tick()
    try await Task.sleep(for: .milliseconds(50))
    XCTAssertNil(closedTabID)

    clock.advance(by: PostingMonitor.autoCloseFocusGrace - 1)
    monitor.tick()
    try await Task.sleep(for: .milliseconds(50))
    XCTAssertNil(closedTabID)

    clock.advance(by: 1)
    monitor.tick()
    try await waitUntil { closedTabID == tab.id }

    let counts = await api.counts()
    XCTAssertGreaterThanOrEqual(counts.fetch, 1)
  }

  private func waitUntil(
    timeout: Duration = .seconds(3),
    condition: @escaping @MainActor () async -> Bool
  ) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while clock.now < deadline {
      if await condition() { return }
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTFail("Timed out waiting for posting monitor state")
  }
}

@MainActor
private final class TestClock {
  var date: Date

  init(_ date: Date) {
    self.date = date
  }

  func advance(by interval: TimeInterval) {
    date = date.addingTimeInterval(interval)
  }
}

private actor FakePostingAPI: GitHubPostingAPIProtocol {
  private enum FakeError: Error {
    case activityUnavailable
  }

  private(set) var activityCallCount = 0
  private(set) var fetchCallCount = 0
  private(set) var discoverCallCount = 0
  private var feedCandidates: [RemotePostingCandidate]
  private var fetchedCandidate: RemotePostingCandidate?
  private let discoveredCandidates: [RemotePostingCandidate]
  private let failActivity: Bool
  private let activityRequestError: GitHubPostingAPIRequestError?
  private let fetchRequestError: GitHubPostingAPIRequestError?
  private let minimumPollInterval: TimeInterval
  private let fetchDelay: Duration?

  init(
    feedCandidates: [RemotePostingCandidate],
    fetchedCandidate: RemotePostingCandidate?,
    discoveredCandidates: [RemotePostingCandidate]? = nil,
    failActivity: Bool = false,
    activityRequestError: GitHubPostingAPIRequestError? = nil,
    fetchRequestError: GitHubPostingAPIRequestError? = nil,
    minimumPollInterval: TimeInterval = 60,
    fetchDelay: Duration? = nil
  ) {
    self.feedCandidates = feedCandidates
    self.fetchedCandidate = fetchedCandidate
    self.discoveredCandidates = discoveredCandidates ?? feedCandidates
    self.failActivity = failActivity
    self.activityRequestError = activityRequestError
    self.fetchRequestError = fetchRequestError
    self.minimumPollInterval = minimumPollInterval
    self.fetchDelay = fetchDelay
  }

  func setFetchedCandidate(_ candidate: RemotePostingCandidate?) {
    fetchedCandidate = candidate
  }

  func counts() -> (activity: Int, fetch: Int, discover: Int) {
    (activityCallCount, fetchCallCount, discoverCallCount)
  }

  func authenticatedLogin(host: String) async throws -> String {
    "sample-user"
  }

  func activityFeed(host: String, login: String, etag: String?) async throws
    -> GitHubActivityFeed
  {
    activityCallCount += 1
    if let activityRequestError { throw activityRequestError }
    if failActivity { throw FakeError.activityUnavailable }
    return GitHubActivityFeed(
      candidates: feedCandidates,
      etag: "etag-\(activityCallCount)",
      minimumPollInterval: minimumPollInterval
    )
  }

  func fetch(
    binding: RemotePostingBinding,
    descriptor: DraftPostingDescriptor
  ) async throws -> RemotePostingCandidate? {
    fetchCallCount += 1
    if let fetchRequestError { throw fetchRequestError }
    if let fetchDelay { try await Task.sleep(for: fetchDelay) }
    return fetchedCandidate
  }

  func fetchNumbered(_ descriptor: DraftPostingDescriptor) async throws
    -> RemotePostingCandidate?
  {
    fetchCallCount += 1
    if let fetchRequestError { throw fetchRequestError }
    if let fetchDelay { try await Task.sleep(for: fetchDelay) }
    return fetchedCandidate
  }

  func discover(
    _ descriptor: DraftPostingDescriptor,
    login: String,
    since: Date
  ) async throws -> [RemotePostingCandidate] {
    discoverCallCount += 1
    if let fetchRequestError { throw fetchRequestError }
    return discoveredCandidates
  }
}

@MainActor
private struct PostingMonitorFixture {
  let root: URL
  let fileURL: URL
  let stateStore: PostingStateStore

  init() throws {
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("galley-posting-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    fileURL = root.appendingPathComponent(
      "sample-user--project--issue-new-monitor--body.md")
    try "Title\n\nOriginal body\n".write(to: fileURL, atomically: true, encoding: .utf8)
    stateStore = PostingStateStore(fileURL: root.appendingPathComponent("PostingState.plist"))
  }

  func write(_ source: String) throws {
    try source.write(to: fileURL, atomically: true, encoding: .utf8)
  }

  func reviewCommentCandidate(
    htmlURL: String,
    databaseID: Int,
    inReplyToID: Int
  ) -> RemotePostingCandidate {
    RemotePostingCandidate(
      repository: "sample-user/project",
      artifactKind: .pullRequest,
      artifactNumber: 42,
      contentKind: .reviewComment,
      author: "sample-user",
      title: nil,
      body: "Reply text\n",
      htmlURL: htmlURL,
      apiURL:
        "https://api.github.com/repos/sample-user/project/pulls/comments/\(databaseID)",
      databaseID: databaseID,
      inReplyToID: inReplyToID,
      createdAt: Date(timeIntervalSince1970: 2_000_000_001)
    )
  }

  func candidate(body: String = "Original body\n") -> RemotePostingCandidate {
    RemotePostingCandidate(
      repository: "sample-user/project",
      artifactKind: .issue,
      artifactNumber: 42,
      contentKind: .body,
      author: "sample-user",
      title: "Title",
      body: body,
      htmlURL: "https://github.com/sample-user/project/issues/42",
      apiURL: "https://api.github.com/repos/sample-user/project/issues/42",
      databaseID: 42,
      inReplyToID: nil,
      createdAt: Date(timeIntervalSince1970: 2_000_000_001)
    )
  }

  func remove() {
    try? FileManager.default.removeItem(at: root)
  }
}
