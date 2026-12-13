import Foundation
import XCTest

@testable import GalleyProof

final class AgentReviewGitTests: XCTestCase {
  @MainActor
  func testCanonicalCheckoutClaimAndPinnedCommitEndpointsWithoutSourcePersistence() throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("source.txt", "source body not persisted\n")
    try git.commit("base")
    let base = try git.git(["rev-parse", "HEAD"]).trimmingCharacters(in: .newlines)
    try git.write("source.txt", "changed source body not persisted\n")
    try git.commit("change")
    let target = try git.git(["rev-parse", "HEAD"]).trimmingCharacters(in: .newlines)
    let f = try AgentReviewFixture()
    defer { f.remove() }
    try f.heartbeat()
    let link = f.directory.appendingPathComponent("checkout-link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: git.root)
    let first = try XCTUnwrap(f.send(.claim(checkout: link.path)).workspaces.first)
    let second = try XCTUnwrap(f.send(.claim(checkout: git.root.path)).workspaces.first)
    XCTAssertEqual(first.id, git.root.resolvingSymlinksInPath().path)
    XCTAssertEqual(first.id, second.id)
    XCTAssertEqual(first.epoch, second.epoch)
    try f.send(
      .stage(
        workspaceID: first.id, epoch: first.epoch!,
        checkpoint: ReviewCheckpoint(id: "pinned", comparison: ReviewComparison(scope: .committed)))
    )
    try git.write("source.txt", "newer source\n")
    try git.commit("newer")
    try f.send(.publish(workspaceID: first.id, epoch: first.epoch!, checkpointID: "pinned"))
    let application = try XCTUnwrap(f.controller.readyApplication(workspaceID: first.id))
    XCTAssertEqual(application.resolvedComparison?.oldEndpoint.revision, base)
    XCTAssertEqual(application.resolvedComparison?.newEndpoint.revision, target)
    XCTAssertEqual(application.resolvedComparison?.provisional, false)
    let cells = try f.database.rows().values.joined().joined().compactMap { $0 }
    func contains(_ text: String) -> Bool {
      cells.contains { $0.range(of: Data(text.utf8)) != nil }
    }
    XCTAssertTrue(contains(base), "The stored endpoints should include the pinned commit")
    XCTAssertFalse(contains("source body not persisted"))
    XCTAssertFalse(contains("newer source"))
  }

  @MainActor
  func testLegacyPiPinsAreRetainedButAManualPinnedViewDoesNotInventPi() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("first.txt", "first\n")
    try git.commit("first")
    let comparison = try AgentReviewResolvedComparison.resolve(
      root: git.root.path,
      comparison: ReviewComparison(scope: .custom, base: "HEAD^", target: "HEAD"))
    let store = AgentReviewStore(fileURL: f.file)
    var state = AgentReviewPersistedState(profile: "preview-tests", savedAt: f.now)
    var row = AgentReviewWorkspace(id: git.root.path, title: "Pinned", root: git.root.path)
    row.comparison = comparison
    row.comparisonPinned = true
    row.displayedCheckpointID = "checkpoint"
    // Pre-bar rows omitted the preference; a migrated Pi view can lack a separate agentComparison.
    for view in [nil, ReviewComparisonView.pi, .other] {
      row.comparisonPreference = view.map { ReviewComparisonPreference(view: $0) }
      state.workspaces[row.id] = row
      try store.save(state)
      f.reload()
      let restored = try XCTUnwrap(f.controller.committedComparison(workspaceID: row.id))
      XCTAssertEqual(restored.endpoints, comparison.endpoints)
      XCTAssertEqual(restored.preference.view, view ?? .pi)
      XCTAssertEqual(restored.agentComparison, view == .other ? nil : comparison)
      XCTAssertEqual(f.controller.followsAgentComparison(workspaceID: row.id), view != .other)
    }
  }

  func testGUIAndAgentShareEndpointSemantics() throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    let repository = GitReviewRepository(root: git.root)
    for scope in [GitReviewScope.staged, .uncommitted] {
      XCTAssertEqual(
        try repository.compare(GitReviewSelection(scope: scope)).oldEndpoint.kind, .empty)
    }
    try git.write("file.txt", "base")
    try git.commit("Base")
    try git.write("file.txt", "next")
    try git.commit("Next")
    for scope in GitReviewScope.allCases {
      for divergence in [false, true] {
        let choice = ReviewComparison(scope: scope, sinceDivergence: divergence)
        let native = try repository.resolveEndpoints(choice.selection)
        let agent = try AgentReviewResolvedComparison.resolve(
          root: git.root.path, comparison: choice)
        XCTAssertEqual(native.old, agent.oldEndpoint)
        XCTAssertEqual(native.new, agent.newEndpoint)
      }
    }
  }

  func testBrokenHEADIsNeverAnUnbornBase() throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("file.txt", "base")
    try git.commit("Base")
    try git.write("file.txt", "changed")
    let repository = GitReviewRepository(root: git.root)
    for invalid in [String(repeating: "1", count: 40), "broken ref"] {
      try git.write(".git/refs/heads/main", invalid + "\n")
      for scope in [GitReviewScope.staged, .uncommitted] {
        XCTAssertThrowsError(try repository.compare(GitReviewSelection(scope: scope)))
        XCTAssertThrowsError(
          try AgentReviewResolvedComparison.resolve(
            root: git.root.path,
            comparison: ReviewComparison(scope: scope)))
      }
      // Comparing index and working tree needs no HEAD lookup at all.
      XCTAssertEqual(
        try repository.compare(GitReviewSelection(scope: .unstaged)).files.map(\.path), ["file.txt"]
      )
    }
    try git.write(".git/HEAD", String(repeating: "2", count: 40) + "\n")
    XCTAssertThrowsError(try repository.compare(GitReviewSelection(scope: .uncommitted)))
  }

  func testMutableEndpointsAreProvisionalAndUnbornBaseIsEmpty() throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    let unborn = try AgentReviewResolvedComparison.resolve(
      root: git.root.path, comparison: ReviewComparison(scope: .staged))
    XCTAssertEqual(unborn.oldEndpoint.kind, .empty)
    XCTAssertEqual(unborn.newEndpoint.kind, .index)
    XCTAssertTrue(unborn.provisional)
    let encoded = try XCTUnwrap(
      JSONSerialization.jsonObject(with: JSONEncoder().encode(unborn)) as? [String: Any])
    XCTAssertEqual(encoded["provisional"] as? Bool, true)
    try git.write("a.txt", "base")
    try git.commit("base")
    try git.write("a.txt", "next")
    try git.commit("next")
    for scope in [GitReviewScope.staged, .unstaged, .uncommitted, .branchAndLocal] {
      let comparison = try AgentReviewResolvedComparison.resolve(
        root: git.root.path, comparison: ReviewComparison(scope: scope))
      XCTAssertTrue(comparison.provisional)
    }
    let custom = try AgentReviewResolvedComparison.resolve(
      root: git.root.path,
      comparison: ReviewComparison(
        scope: .custom, base: "HEAD~1", target: "HEAD", sinceDivergence: true))
    XCTAssertFalse(custom.provisional)
    XCTAssertEqual(
      custom.oldEndpoint.revision,
      try git.git(["rev-parse", "HEAD~1"]).trimmingCharacters(in: .newlines))
    XCTAssertThrowsError(
      try AgentReviewResolvedComparison.resolve(
        root: git.root.path, comparison: ReviewComparison(scope: .custom, base: "--help")))
    XCTAssertThrowsError(
      try AgentReviewResolvedComparison.resolve(
        root: git.root.path, comparison: ReviewComparison(scope: .custom, base: "missing")))
  }
}
