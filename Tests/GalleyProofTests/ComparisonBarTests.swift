import AppKit
import Foundation
import XCTest

@testable import GalleyProof

@MainActor
final class ComparisonBarTests: XCTestCase {
  func testOneClickViewsStepThroughCommitsAndRememberPicksUntilHEADMoves() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("base.txt", "base\n")
    try git.commit("base")
    let base = try git.git(["rev-parse", "HEAD"]).trimmingCharacters(in: .newlines)
    try git.git(["checkout", "-b", "topic"])
    for name in ["one", "two", "three"] {
      try git.write("\(name).txt", "\(name)\n")
      try git.commit(name)
    }
    let revisions = try git.git(["rev-list", "--first-parent", "HEAD"])
      .split(separator: "\n").map(String.init)
    try git.write("three.txt", "three, edited\n")
    try git.write("untracked.txt", "new\n")
    let view = try TreeViewFixture(root: git.root)
    defer { view.close() }
    let model = view.model
    var committed: [ReviewComparisonPreference] = []
    model.onComparisonPrepared = { _, _, preference in committed.append(preference) }
    model.refresh()
    try await waitUntil { !model.isLoading && model.comparison != nil }
    XCTAssertEqual(model.comparisonView, .uncommitted)
    XCTAssertEqual(model.comparison?.files.map(\.path), ["three.txt", "untracked.txt"])
    let workingTotal = ReviewLineCounts(additions: 2, deletions: 1)
    XCTAssertEqual(model.comparison?.totalLineCounts, workingTotal)
    try await waitUntil { model.lineCounts == ReviewLineCounts(additions: 1, deletions: 1) }
    model.selectFile("untracked.txt")
    try await waitUntil { model.lineCounts == ReviewLineCounts(additions: 1, deletions: 0) }
    XCTAssertEqual(model.comparison?.totalLineCounts, workingTotal)
    // A sole local main is detected as the base on first use.
    XCTAssertEqual(model.preference.base, ReviewBaseChoice(ref: "main", source: .detected))
    XCTAssertEqual(model.branchCommitCount, 3)

    model.showView(.commits)
    try await waitUntil { !model.isLoading && model.comparisonView == .commits }
    XCTAssertEqual(model.comparison?.oldEndpoint.revision, revisions[1])
    XCTAssertEqual(model.comparison?.newEndpoint.revision, revisions[0])
    XCTAssertTrue(
      model.comparisonContext.hasPrefix("Last commit · \(revisions[0].prefix(7)) three"))
    XCTAssertFalse(model.canStepNewerCommit)

    model.stepCommit(older: true)
    try await waitUntil {
      !model.isLoading && model.comparison?.newEndpoint.revision == revisions[1]
    }
    XCTAssertEqual(model.comparison?.files.map(\.path), ["two.txt"])
    XCTAssertEqual(model.preference.commits?.newest, revisions[1])
    XCTAssertTrue(model.comparisonContext.contains("two · 2 of 3"))
    XCTAssertEqual(committed.last?.commits?.newest, revisions[1])

    // Another view and back keeps the pick while HEAD stays put.
    model.showView(.uncommitted)
    try await waitUntil { !model.isLoading && model.comparisonView == .uncommitted }
    model.showView(.commits)
    try await waitUntil { !model.isLoading && model.comparisonView == .commits }
    XCTAssertEqual(model.comparison?.newEndpoint.revision, revisions[1])
    // Choosing Commits again returns to the newest commit.
    model.showView(.commits)
    try await waitUntil { !model.isLoading && model.preference.commits == nil }
    XCTAssertEqual(model.comparison?.newEndpoint.revision, revisions[0])

    model.selectCommits([revisions[0], revisions[2]])
    try await waitUntil { !model.isLoading && model.preference.commits?.isRange == true }
    XCTAssertEqual(model.comparison?.oldEndpoint.revision, base)
    XCTAssertEqual(model.comparison?.files.map(\.path), ["one.txt", "three.txt", "two.txt"])
    XCTAssertTrue(model.comparisonContext.contains("· 3 commits"))
    XCTAssertEqual(model.comparison?.totalLineCounts, ReviewLineCounts(additions: 3, deletions: 0))
    XCTAssertEqual(model.selectedCommitIDs(in: model.history), Set(revisions[0...2]))
    XCTAssertFalse(model.canStepOlderCommit)

    // A pick made before HEAD moved returns to the newest commit.
    try git.git(["add", "three.txt"])
    try git.git(["commit", "-m", "four"])
    model.showView(.uncommitted)
    try await waitUntil { !model.isLoading && model.comparisonView == .uncommitted }
    model.showView(.commits)
    try await waitUntil { !model.isLoading && model.comparisonView == .commits }
    XCTAssertNil(model.preference.commits)
    XCTAssertEqual(model.comparison?.files.map(\.path), ["three.txt"])

    model.showView(.base)
    try await waitUntil { !model.isLoading && model.comparisonView == .base }
    XCTAssertEqual(model.comparison?.oldEndpoint.revision, base)
    XCTAssertEqual(model.comparison?.newEndpoint.kind, .workingTree)
    XCTAssertEqual(
      try model.repository.history(in: XCTUnwrap(model.displayedCommitRange), limit: 200).map(
        \.subject), ["four", "three", "two", "one"])
    XCTAssertEqual(
      model.comparison?.files.map(\.path), ["one.txt", "three.txt", "two.txt", "untracked.txt"])
    XCTAssertTrue(model.comparisonContext.hasPrefix("since \(base.prefix(7))"))
    XCTAssertNil(model.error)
  }

  func testCommitListUsesDisplayedEndpointsEvenOffBranchAndPicksFromThoseRows() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("root", "base\n")
    try git.commit("base")
    try git.git(["checkout", "-b", "topic"])
    for name in ["one", "two"] {
      try git.write(name, name)
      try git.commit(name)
    }
    try git.git(["checkout", "main"])
    try git.write("other", "other")
    try git.commit("checkout only")
    let view = try TreeViewFixture(root: git.root)
    defer { view.close() }
    let model = view.model
    model.refresh()
    try await waitUntil { model.comparison != nil && !model.isLoading }
    XCTAssertNil(model.displayedCommitRange)
    let selection = GitReviewSelection(
      scope: .custom, base: "main", target: "topic", sinceDivergence: true)
    let pins = try model.repository.resolveEndpoints(selection)
    try git.git(["branch", "-D", "topic"])
    model.applyComparison(selection, endpoints: pins)
    try await waitUntil { model.selection.scope == .custom && !model.isLoading }
    let range = try XCTUnwrap(model.displayedCommitRange)
    let rows = try model.repository.history(in: range, limit: 200)
    XCTAssertEqual(rows.map(\.subject), ["two", "one"])
    XCTAssertEqual(try model.repository.history(in: range, limit: 1), Array(rows.prefix(1)))
    XCTAssertEqual(model.history.map(\.subject), ["checkout only", "base"])
    // A pinned view can stay open while HEAD moves. Clicking a listed SHA still selects it.
    try git.write("later", "later")
    try git.commit("later")
    model.selectCommits([rows[0].revision], in: rows)
    try await waitUntil { model.comparisonView == .commits && !model.isLoading }
    XCTAssertEqual(model.comparison?.newEndpoint.revision, rows[0].revision)
    XCTAssertEqual(model.selectedCommitIDs(in: rows), [rows[0].revision])
    XCTAssertEqual(
      try model.repository.history(in: XCTUnwrap(model.displayedCommitRange), limit: 200), [rows[0]]
    )
    model.selectCommits(Set(rows.map(\.revision)), in: rows)
    try await waitUntil { model.preference.commits?.isRange == true && !model.isLoading }
    XCTAssertEqual(model.displayedCommitRange, range)
    XCTAssertEqual(model.selectedCommitIDs(in: rows), Set(rows.map(\.revision)))
  }

  func testIgnoreWhitespaceChangesFileDiffWithoutReplacingComparison() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("a.txt", "let a = 1\n")
    try git.commit("base")
    try git.write("a.txt", "  let a=1\n")
    let view = try TreeViewFixture(root: git.root)
    defer { view.close() }
    let model = view.model
    let exact = ReviewLineCounts(additions: 1, deletions: 1)
    model.refresh()
    try await waitUntil { model.lineCounts == exact }
    let anchor = try XCTUnwrap(model.location?.id)
    model.setIgnoreWhitespace(true)
    try await waitUntil { model.lineCounts == ReviewLineCounts() }
    XCTAssertEqual(model.location?.id, anchor)
    XCTAssertFalse(model.canNavigateChanges)
    XCTAssertEqual(model.comparison?.totalLineCounts, exact)
    try await waitForJavaScript(
      model.webView,
      "document.getElementById('review-notice').textContent.includes('Ignore Whitespace')")
    let reopened = try TreeViewFixture(root: git.root)
    XCTAssertTrue(reopened.model.ignoreWhitespace)
    reopened.close()
    model.setIgnoreWhitespace(false)
    try await waitUntil { model.lineCounts == exact }
  }

  func testLoadAnywayRendersOnlyTheSelectedLargeDiff() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    let context = String(repeating: "line\n", count: 5000)
    try git.write("a.txt", context + "before\n")
    try git.commit("base")
    try git.write("a.txt", context + "after\n")
    try git.write("b.txt", "another file\n")
    let view = try TreeViewFixture(root: git.root)
    defer { view.close() }
    let model = view.model
    model.refresh()
    let button = "document.querySelector('#review-notice button')"
    try await waitForJavaScript(model.webView, "!!\(button)")
    _ = try await model.webView.evaluateJavaScript("\(button).click()")
    try await waitUntil { model.lineCounts == ReviewLineCounts(additions: 1, deletions: 1) }
    model.selectFile("b.txt")
    try await waitUntil { model.lineCounts == ReviewLineCounts(additions: 1, deletions: 0) }
    model.selectFile("a.txt")
    try await waitForJavaScript(model.webView, "!!\(button)")
    XCTAssertNil(model.lineCounts)
  }

  func testInventoryOnlyClickLoadsOneFileThroughByteAndLineLimits() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    let context = String(repeating: String(repeating: "a", count: 210) + "\n", count: 10000)
    try git.write("a.txt", context + "before\n")
    try git.commit("base")
    try git.write("a.txt", context + "after\n")
    try git.write("b.txt", "small\n")
    let view = try TreeViewFixture(root: git.root)
    defer { view.close() }
    let model = view.model
    let selection = GitReviewSelection()
    let inventory = try model.repository.prepare(selection, patchByteLimit: 32)
    model.applyPreparedComparison(
      RepositoryReviewPreparedState(preparation: inventory, paths: []),
      selection: selection)
    let button = "document.querySelector('#review-notice button')"
    try await waitForJavaScript(model.webView, "!!\(button)")
    _ = try await model.webView.evaluateJavaScript("\(button).click()")
    try await waitUntil { model.lineCounts == ReviewLineCounts(additions: 1, deletions: 1) }
    XCTAssertEqual(model.location?.newDigest, ReviewLocation.digest(context + "after\n"))
    model.selectFile("b.txt")
    try await waitForJavaScript(model.webView, "!!\(button)")
    XCTAssertNil(model.location?.newDigest)
  }

  func testFailedChoiceKeepsTheDisplayedViewAndBase() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("a.txt", "a\n")
    try git.commit("a")
    try git.write("a.txt", "b\n")
    let view = try TreeViewFixture(root: git.root)
    defer { view.close() }
    let model = view.model
    model.refresh()
    try await waitUntil { !model.isLoading && model.comparison != nil }
    model.showView(.base)
    try await waitUntil { !model.isLoading && model.comparisonView == .base }
    let shown = model.comparison?.identity
    model.chooseBase("missing-ref")
    try await waitUntil { !model.isLoading }
    XCTAssertNotNil(model.error)
    XCTAssertEqual(model.comparisonView, .base)
    XCTAssertEqual(model.preference.base?.ref, "main")
    XCTAssertEqual(model.comparison?.identity, shown)
    XCTAssertTrue(model.showingBaseChooser)
    XCTAssertEqual(model.baseDraft, "missing-ref")
  }

  func testRootCommitAndEmptyResultsNameTheirView() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("first.txt", "first\n")
    try git.commit("first")
    let view = try TreeViewFixture(root: git.root)
    defer { view.close() }
    let model = view.model
    model.refresh()
    try await waitUntil { !model.isLoading && model.comparison != nil }
    XCTAssertTrue(model.isEmptyComparison)
    XCTAssertEqual(model.emptyComparisonMessage, "No uncommitted changes")
    XCTAssertEqual(model.comparison?.totalLineCounts, ReviewLineCounts())
    model.showView(.commits)
    try await waitUntil { !model.isLoading && model.comparisonView == .commits }
    XCTAssertEqual(model.comparison?.oldEndpoint.kind, .empty)
    XCTAssertEqual(
      try model.repository.history(in: XCTUnwrap(model.displayedCommitRange), limit: 200).map(
        \.subject), ["first"])
    XCTAssertEqual(model.comparison?.files.map(\.path), ["first.txt"])
    XCTAssertEqual(model.comparison?.totalLineCounts, ReviewLineCounts(additions: 1, deletions: 0))
    XCTAssertFalse(model.isEmptyComparison)
    XCTAssertFalse(model.canStepOlderCommit)
    XCTAssertNil(model.error)
  }

  func testUnbornCheckoutOffersNeitherCommitsNorBaseUntilItHasATip() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    let view = try TreeViewFixture(root: git.root)
    defer { view.close() }
    let model = view.model
    model.refresh()
    try await waitUntil { !model.isLoading && model.comparison != nil }
    XCTAssertEqual(model.comparison?.oldEndpoint.kind, .empty)
    XCTAssertNil(model.displayedCommitRange)
    XCTAssertTrue(model.comparisonContext.hasPrefix("No commits yet"))
    XCTAssertFalse(model.canShowCommits)
    XCTAssertFalse(model.canShowBase)
    model.showView(.commits)
    model.showView(.base)
    XCTAssertFalse(model.showingBaseChooser)
    XCTAssertEqual(model.comparisonView, .uncommitted)
    try git.write("first.txt", "first\n")
    try git.commit("first")
    model.refresh()
    try await waitUntil { !model.isLoading && model.canShowBase }
    model.showView(.base)
    try await waitUntil { !model.isLoading && model.comparisonView == .base }
    XCTAssertTrue(model.comparisonContext.hasPrefix("Same as Uncommitted"))
    XCTAssertNil(model.error)
  }

  func testRestoredRowsWithoutBarStateInferTheirView() {
    func view(_ selection: GitReviewSelection) -> ReviewComparisonView {
      ReviewComparisonPreference.inferred(from: selection, agent: false).view
    }
    XCTAssertEqual(view(GitReviewSelection()), .uncommitted)
    XCTAssertEqual(
      view(GitReviewSelection(scope: .branchAndLocal, base: "main", sinceDivergence: true)), .base)
    XCTAssertEqual(
      view(GitReviewSelection(scope: .custom, base: "HEAD^", target: "HEAD")), .commits)
    XCTAssertEqual(view(GitReviewSelection(scope: .custom, base: "HEAD~3", target: "HEAD")), .other)
    XCTAssertEqual(view(GitReviewSelection(scope: .staged)), .other)
    XCTAssertEqual(
      ReviewComparisonPreference.inferred(from: GitReviewSelection(scope: .staged), agent: true)
        .view, .pi)
    // Unknown views from a newer viewer decode to defaults instead of failing a restore.
    let decoded = try? JSONDecoder().decode(
      ReviewComparisonPreference.self, from: Data(#"{"view":"future","agentUnseen":true}"#.utf8))
    XCTAssertEqual(decoded?.view, .pi)
    XCTAssertEqual(decoded?.agentUnseen, true)
    XCTAssertEqual(decoded?.includeUntracked, true)
  }

}
