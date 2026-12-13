import Foundation
import XCTest

@testable import GalleyProof

final class GitHubWorkspaceMonitorTests: XCTestCase {
  private let older = "2026-10-23T12:00:00Z"
  private let newer = "2026-10-23T12:01:00Z"
  private let issue = GitHubWorkspaceTarget(
    url: URL(string: "https://github.com/org/repo/issues/7")!)!
  private let pr = GitHubWorkspaceTarget(url: URL(string: "https://github.com/org/repo/pull/8")!)!

  func testBindingAcceptsOnlyAnExplicitNumberedResourceAndPersistsItsCanonicalURL() throws {
    let target = try XCTUnwrap(
      GitHubWorkspaceTarget(url: URL(string: "https://GitHub.com/Org/Repo/pull/8/#discussion")!))
    XCTAssertEqual(target, pr)
    XCTAssertEqual(target.url.absoluteString, "https://github.com/org/repo/pull/8")
    for input in [
      "http://hub.example/org/repo/issues/7", "https://login@hub.example/org/repo/issues/7",
      "https://hub.example:8443/org/repo/issues/7", "https://hub.example/org/repo/issues/0",
      "https://hub.example/org/repo/issues/1/files", "https://hub.example/org/repo/discussions/7",
      "https://hub.example//org/repo/issues/7", "https://hub.example/org/%2E%2E/issues/7",
    ] {
      XCTAssertNil(GitHubWorkspaceTarget(url: try XCTUnwrap(URL(string: input))), input)
    }
    let encoded = try JSONEncoder().encode(target)
    XCTAssertEqual(try JSONDecoder().decode(GitHubWorkspaceTarget.self, from: encoded), target)
  }

  func testEnterpriseBindingRequiresKnownAuthenticatedHostBeforeMakingAPIRequests() async throws {
    let target = try XCTUnwrap(
      GitHubWorkspaceTarget(url: URL(string: "https://hub.example/o/r/issues/1")!))
    let unknown = try fixture([false])
    do {
      _ = try await unknown.client.poll(target: target)
      XCTFail("Unconfigured host accepted")
    } catch is Fixture.Exhausted { XCTFail("An API request reached an unknown host") } catch {}
    let rejected = await unknown.calls
    XCTAssertEqual(rejected.count, 1)
    XCTAssertTrue(rejected[0].starts(with: ["auth", "status", "--hostname", target.host]))
    let known = try fixture([
      true,
      object(
        [
          "timelineItems": page([]), "userContentEdits": page([]), "includesCreatedEdit": false,
        ], state: "CLOSED"),
    ])
    let observation = try await known.client.poll(target: target)
    XCTAssertEqual(observation.lifecycle, .closed)
    let accepted = await known.calls
    XCTAssertTrue(
      accepted.last?.starts(with: ["api", "graphql", "--hostname", target.host]) == true)
  }

  func testPrimaryLifecycleReadsOnlyTheVerifiedObject() async throws {
    let api = try fixture([object([:], state: "MERGED", head: "abc")])
    let state = try await api.client.lifecycle(of: pr)
    XCTAssertEqual(state, .merged)
    let calls = await api.calls
    let query = try XCTUnwrap(calls.first?.first { $0.hasPrefix("query=") })
    XCTAssertTrue(query.contains("pullRequest(number: $number)"))
    XCTAssertFalse(query.contains("$cursor"))
    XCTAssertFalse(query.contains("timelineItems"))
  }

  func testIssuePaginatesPastSelfAndIgnoresOriginalBodyEntry() async throws {
    let first = object([
      "timelineItems": page([comment("self", "mE", newer)], next: "older"),
      "includesCreatedEdit": true,
      "userContentEdits": page(
        [
          edit("own-edit", "me", newer), edit("body-edit", "editor", older),
        ], next: "creation"),
    ])
    let timeline = object([
      "timelineItems": page([
        [
          "kind": "RenamedTitleEvent", "id": "rename", "createdAt": newer,
          "actor": ["login": "editor"],
        ],
        comment("comment", "other", newer), comment("unknown", nil, newer),
      ])
    ])
    let history = object([
      "includesCreatedEdit": true, "userContentEdits": page([edit("original", "author", older)]),
    ])
    let api = try fixture([first, timeline, history])
    let observation = try await api.client.poll(target: issue)
    XCTAssertEqual(observation.lifecycle, .open)
    XCTAssertEqual(observation.latestActivity?.ids, ["rename", "comment"])
    XCTAssertEqual(observation.activity["edits"]?.ids, ["body-edit"])
    XCTAssertEqual(observation.viewerLogin, "me")
    let calls = await api.calls
    XCTAssertEqual(
      calls.compactMap { $0.first(where: { $0.hasPrefix("cursor=") }) },
      ["cursor=older", "cursor=creation"])
    XCTAssertTrue(calls[0].joined().contains("RENAMED_TITLE_EVENT"))
    XCTAssertFalse(calls[1].joined().contains("userContentEdits"))
    XCTAssertFalse(calls[2].joined().contains("timelineItems"))
    XCTAssertTrue(
      calls.allSatisfy { $0.starts(with: ["api", "graphql", "--hostname", issue.host]) })
  }

  func testOpenPRIncludesPublishedTextRepliesUnresolvedThreadsAndOnlyRequiredHeadFailures()
    async throws
  {
    let timeline = object(
      [
        "timelineItems": page([
          comment("conversation", "other", newer),
          review("submitted", "reviewer", newer, "private review text"),
          review("submitted-drafts", "reviewer", newer, "", inlineCount: 1),
          review("empty", "reviewer", newer, " \n"), review("own", "Me", newer, "self"),
          review("pending", "other", nil, "private pending review text"),
        ])
      ], head: "abc")
    let inline = Array(repeating: ["id": "own", "actor": "Me", "created": newer], count: 100)
    let first = object(
      [
        "reviewThreads": page([["isResolved": true]], next: "threads-2"),
        "commits": commits(
          page(
            [
              check("not-required", "FAILURE", required: false), check("Ignore", "FAILURE"),
              check("ignore", "FAILURE"), check("ok", "SUCCESS"), check("not-started", nil),
              check("cancelled", "CANCELLED"), check("skipped", "SKIPPED"),
            ], next: "checks-2")),
      ], head: "abc")
    let threads = object(["reviewThreads": page([["isResolved": false]])], head: "abc")
    let checks = object(
      [
        "commits": commits(
          page([
            context("status", "ERROR"), context("pending", "PENDING"), check("ignore", "FAILURE"),
          ]))
      ], head: "abc")
    let api = try fixture([
      timeline, inline, [["id": "reply", "actor": "someone", "created": older]], first, threads,
      checks,
    ])
    let result = try await api.client.poll(target: pr, excludingRequiredChecks: ["Ignore"])
    XCTAssertTrue(result.hasUnresolvedThreads)
    XCTAssertEqual(result.failingRequiredChecks, ["ignore", "status"])
    XCTAssertEqual(result.latestActivity?.ids, ["conversation", "submitted", "submitted-drafts"])
    XCTAssertEqual(result.activity["inline"]?.ids, ["reply"])
    XCTAssertFalse(
      String(decoding: try JSONEncoder().encode(result), as: UTF8.self).contains("private"))
    let calls = await api.calls
    XCTAssertTrue(calls[0].joined().contains("PULL_REQUEST_REVIEW"))
    XCTAssertFalse(calls[0].joined().contains("RENAMED_TITLE_EVENT"))
    XCTAssertTrue(
      calls[1].contains(
        "/repos/org/repo/pulls/8/comments?sort=created&direction=desc&per_page=100&page=1"))
    XCTAssertTrue(calls[2].joined().contains("page=2"))
    XCTAssertTrue(calls[3].joined().contains("isRequired(pullRequestId: $pr)"))
    XCTAssertTrue(calls[3].contains("pr=node"))
    XCTAssertTrue(calls[4].contains("cursor=threads-2"))
    XCTAssertFalse(calls[4].joined().contains("statusCheckRollup"))
    XCTAssertTrue(calls[5].contains("cursor=checks-2"))
    XCTAssertFalse(calls[5].joined().contains("reviewThreads"))
  }

  func testClosedAndMergedPRsStillObserveNewActivityButNeverReadChecksOrThreads() async throws {
    for lifecycle in [GitHubWorkspaceLifecycle.closed, .merged] {
      let state = lifecycle.rawValue.uppercased()
      let api = try fixture([
        object(["timelineItems": page([])], state: state, head: "abc"), [],
        object(
          ["timelineItems": page([comment("later", "peer", newer)])], state: state, head: "abc"),
        [],
      ])
      var read = GitHubWorkspaceReadState()
      read.observe(try await api.client.poll(target: pr))
      XCTAssertFalse(read.isUnread)
      let observation = try await api.client.poll(target: pr)
      XCTAssertEqual(observation.lifecycle, lifecycle)
      XCTAssertFalse(observation.hasUnresolvedThreads)
      XCTAssertEqual(observation.failingRequiredChecks, [])
      read.observe(observation)
      XCTAssertTrue(read.isUnread)
      let calls = await api.calls
      XCTAssertTrue(
        calls.allSatisfy {
          !$0.joined().contains("reviewThreads") && !$0.joined().contains("statusCheckRollup")
        })
    }
  }

  func testReadAcknowledgmentUsesOnlyObservedEventsIncludingTiesAndSeparateCollections() throws {
    func observed(_ events: [String: (Double, Set<String>)], viewer: String = "me")
      -> GitHubWorkspaceObservation
    {
      .init(
        lifecycle: .open, viewerLogin: viewer, hasUnresolvedThreads: false,
        failingRequiredChecks: [],
        activity: events.mapValues {
          .init(timestamp: Date(timeIntervalSince1970: $0.0), ids: $0.1)
        })
    }
    var state = GitHubWorkspaceReadState()
    state.markSeen()  // Never stamp wall-clock time, even while a poll is in flight.
    state.observe(observed(["timeline": (200, ["a"])]))
    XCTAssertFalse(state.isUnread)
    state.observe(observed(["timeline": (200, ["a", "b"])]))
    XCTAssertTrue(state.isUnread)
    state = try JSONDecoder().decode(
      GitHubWorkspaceReadState.self, from: JSONEncoder().encode(state))
    XCTAssertTrue(state.isUnread)
    state.markSeen()
    state.observe(observed(["timeline": (150, ["old"])]))  // Deletions can't rewind the cursor.
    XCTAssertFalse(state.isUnread)
    state.observe(observed(["inline": (199, ["reply"])]))
    XCTAssertTrue(state.isUnread)
    state.observe(observed(["timeline": (250, ["existing"])], viewer: "different"))
    XCTAssertFalse(state.isUnread, "A different authenticated account needs its own baseline.")
  }

  func testPartialDataAndChangedHeadCannotProduceAHealthyObservation() async throws {
    let first = object(["timelineItems": page([])], head: "abc")
    var partial = first
    partial["errors"] = [["message": "one connection was inaccessible"]]
    let conditions = ["reviewThreads": page([]), "commits": commits(page([]))]
    let cases: [[Any]] = [
      [partial], [first, [], object(conditions, head: "def")],
      [
        first, [],
        object(["reviewThreads": page([]), "commits": commits(page([]), oid: "old")], head: "abc"),
      ],
      [first, [], object(["reviewThreads": page([])], head: "abc")],
    ]
    for responses in cases {
      let api = try fixture(responses)
      do {
        _ = try await api.client.poll(target: pr)
        XCTFail("Incomplete poll succeeded")
      } catch is Fixture.Exhausted { XCTFail("Unexpected request") } catch {}
    }
  }

  private func fixture(_ objects: [Any]) throws -> Fixture {
    try Fixture(
      objects.map { try JSONSerialization.data(withJSONObject: $0, options: .fragmentsAllowed) })
  }

  private func object(_ fields: [String: Any], state: String = "OPEN", head: String? = nil)
    -> [String: Any]
  {
    var item = fields
    item["id"] = "node"
    item["state"] = state
    item["headRefOid"] = head
    return ["data": ["viewer": ["login": "me"], "repository": ["item": item]]]
  }

  private func page(_ nodes: [[String: Any]], next: String? = nil) -> [String: Any] {
    ["nodes": nodes, "pageInfo": ["more": next != nil, "cursor": next as Any]]
  }

  private func commits(_ contexts: [String: Any], oid: String = "abc") -> [String: Any] {
    ["nodes": [["commit": ["oid": oid, "statusCheckRollup": ["contexts": contexts]]]]]
  }

  private func comment(_ id: String, _ login: String?, _ date: String) -> [String: Any] {
    [
      "kind": "IssueComment", "id": id, "author": login.map { ["login": $0] } as Any,
      "createdAt": date,
    ]
  }

  private func review(
    _ id: String, _ login: String, _ date: String?, _ body: String, inlineCount: Int = 0
  ) -> [String: Any] {
    [
      "kind": "PullRequestReview", "id": id, "author": ["login": login],
      "submittedAt": date as Any, "body": body, "comments": ["totalCount": inlineCount],
    ]
  }

  private func edit(_ id: String, _ login: String, _ date: String) -> [String: Any] {
    ["id": id, "editor": ["login": login], "editedAt": date]
  }

  private func check(_ name: String, _ conclusion: String?, required: Bool = true) -> [String: Any]
  {
    [
      "kind": "CheckRun", "name": name, "status": conclusion == nil ? "QUEUED" : "COMPLETED",
      "isRequired": required, "conclusion": conclusion as Any,
    ]
  }

  private func context(_ name: String, _ state: String) -> [String: Any] {
    ["kind": "StatusContext", "context": name, "state": state, "isRequired": true]
  }
}

private actor Fixture {
  struct Exhausted: Error {}
  private var responses: [Data]
  private(set) var calls: [[String]] = []

  init(_ responses: [Data]) { self.responses = responses }

  nonisolated var client: GitHubWorkspaceMonitor {
    GitHubWorkspaceMonitor { arguments, timeout in
      XCTAssertGreaterThan(timeout, 0)
      XCTAssertLessThanOrEqual(timeout, 12)
      return try await self.next(arguments)
    }
  }

  private func next(_ arguments: [String]) throws -> Data {
    calls.append(arguments)
    guard !responses.isEmpty else { throw Exhausted() }
    return responses.removeFirst()
  }
}
