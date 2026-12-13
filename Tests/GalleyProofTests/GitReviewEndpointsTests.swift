import AppKit
import Combine
import Foundation
import WebKit
import XCTest

@testable import GalleyProof

@MainActor
final class GitReviewEndpointsTests: XCTestCase {
  func testResolvedCommitsSurviveHEADMovementAndIgnoreRevisionNames() async throws {
    let git = try fixture()
    defer { git.remove() }
    let repository = try GitReviewRepository.discover(at: git.root)
    let selection = GitReviewSelection(scope: .custom)
    let resolved = try repository.compare(selection)
    let endpoints = GitReviewEndpoints(old: resolved.oldEndpoint, new: resolved.newEndpoint)
    try git.write("a.swift", "let value = 4\n")
    try git.commit("later")
    var unavailableNames = selection
    unavailableNames.base = "missing-base"
    unavailableNames.target = "missing-target"
    unavailableNames.sinceDivergence = true
    let prepared = try await Task.detached {
      try RepositoryReviewModel.prepareComparison(
        repository: repository, selection: unavailableNames, endpoints: endpoints)
    }.value
    XCTAssertEqual(prepared.preparation.comparison.files, resolved.files)
    XCTAssertEqual(prepared.preparation.preloaded["a.swift"]?.content.oldContent, "let value = 1\n")
    XCTAssertEqual(prepared.preparation.preloaded["a.swift"]?.content.newContent, "let value = 2\n")
    let choices = try await repository.revisionChoices(pinned: endpoints)
    XCTAssertEqual(choices.commits.first?.revision, endpoints.new.revision)
    XCTAssertEqual(prepared.paths, ["a.swift", "b.swift"])
    XCTAssertTrue(
      prepared.preparation.comparison.oldEndpoint.label.contains(
        try XCTUnwrap(endpoints.old.revision)))
    XCTAssertTrue(
      prepared.preparation.comparison.newEndpoint.label.contains(
        try XCTUnwrap(endpoints.new.revision)))

    // Even ancillary menu preparation must not resolve HEAD for explicit endpoints.
    try git.git(["symbolic-ref", "HEAD", "refs/heads/unborn"])
    let withoutHEAD = try RepositoryReviewModel.prepareComparison(
      repository: repository, selection: unavailableNames, endpoints: endpoints)
    XCTAssertEqual(withoutHEAD.preparation.preloaded, prepared.preparation.preloaded)
    let withoutHEADChoices = try await repository.revisionChoices(pinned: endpoints)
    XCTAssertEqual(withoutHEADChoices.commits, choices.commits)
  }

  func testStagedComparisonUsesFixedBaseAndCurrentIndexWithoutHEAD() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("file.txt", "base\n")
    try git.commit("base")
    let base = try git.git(["rev-parse", "HEAD"]).trimmingCharacters(in: .newlines)
    let endpoints = GitReviewEndpoints(
      old: GitReviewEndpoint(kind: .commit, revision: base, label: "HEAD"),
      new: GitReviewEndpoint(kind: .index, revision: nil, label: "Index"))
    try git.write("file.txt", "later HEAD\n")
    try git.commit("later")
    try git.write("file.txt", "current index\n")
    try git.git(["add", "file.txt"])
    try git.write("file.txt", "working tree\n")
    let repository = try GitReviewRepository.discover(at: git.root)
    let selection = GitReviewSelection(scope: .staged)
    let prepared = try repository.prepare(selection, endpoints: endpoints)
    XCTAssertEqual(prepared.preloaded["file.txt"]?.content.oldContent, "base\n")
    XCTAssertEqual(prepared.preloaded["file.txt"]?.content.newContent, "current index\n")
    XCTAssertEqual(prepared.comparison.oldEndpoint.label, "HEAD (\(base))")
    try git.git(["symbolic-ref", "HEAD", "refs/heads/unborn"])
    let withoutHEAD = try RepositoryReviewModel.prepareComparison(
      repository: repository, selection: selection, endpoints: endpoints)
    XCTAssertEqual(withoutHEAD.preparation.preloaded, prepared.preloaded)
    let choices = try await repository.revisionChoices(pinned: endpoints)
    XCTAssertEqual(choices.commits.first?.revision, base)
  }

  func testExplicitUnbornBaseRemainsEmptyAfterFirstCommit() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("file.txt", "staged\n")
    try git.git(["add", "file.txt"])
    let repository = try GitReviewRepository.discover(at: git.root)
    let staged = GitReviewSelection(scope: .staged)
    let initial = try repository.compare(staged)
    let endpoints = GitReviewEndpoints(old: initial.oldEndpoint, new: initial.newEndpoint)
    try git.commit("first commit")
    let prepared = try RepositoryReviewModel.prepareComparison(
      repository: repository, selection: staged, endpoints: endpoints)
    XCTAssertEqual(prepared.preparation.comparison.files.map(\.status), ["A"])
    XCTAssertNil(prepared.preparation.preloaded["file.txt"]?.content.oldContent)
    XCTAssertEqual(prepared.preparation.preloaded["file.txt"]?.content.newContent, "staged\n")
    let choices = try await repository.revisionChoices(pinned: endpoints)
    XCTAssertTrue(choices.commits.isEmpty)
    let working = GitReviewEndpoints(
      old: endpoints.old,
      new: GitReviewEndpoint(kind: .workingTree, revision: nil, label: "Working tree"))
    try git.write("file.txt", "working\n")
    let local = try repository.prepare(GitReviewSelection(), endpoints: working)
    XCTAssertNil(local.preloaded["file.txt"]?.content.oldContent)
    XCTAssertEqual(local.preloaded["file.txt"]?.content.newContent, "working\n")
  }

  func testEndpointValidationRejectsNamesNonCommitsAndUnsupportedCombinations() throws {
    let git = try fixture()
    defer { git.remove() }
    let repository = try GitReviewRepository.discover(at: git.root)
    let selection = GitReviewSelection(scope: .custom)
    let comparison = try repository.compare(selection)
    let old = comparison.oldEndpoint
    let new = comparison.newEndpoint
    let invalidIDs = [
      "HEAD", String(try XCTUnwrap(old.revision).prefix(10)), String(repeating: "a", count: 41),
      String(repeating: "0", count: 40), try XCTUnwrap(old.revision) + "\n",
      try git.git(["rev-parse", "HEAD:a.swift"]).trimmingCharacters(in: .newlines),
      try git.git(["rev-parse", "HEAD^{tree}"]).trimmingCharacters(in: .newlines),
    ]
    for revision in invalidIDs {
      let endpoints = GitReviewEndpoints(
        old: GitReviewEndpoint(kind: .commit, revision: revision, label: "base"), new: new)
      XCTAssertThrowsError(try repository.compare(selection, endpoints: endpoints), revision)
    }
    XCTAssertThrowsError(
      try repository.compare(
        GitReviewSelection(scope: .staged), endpoints: GitReviewEndpoints(old: old, new: new)))
    XCTAssertThrowsError(
      try repository.compare(
        GitReviewSelection(scope: .staged),
        endpoints: GitReviewEndpoints(
          old: old, new: GitReviewEndpoint(kind: .index, revision: new.revision, label: "Index"))))
    XCTAssertThrowsError(
      try repository.compare(
        selection,
        endpoints: GitReviewEndpoints(
          old: new, new: GitReviewEndpoint(kind: .empty, revision: nil, label: "Empty"))))
    for scope in GitReviewScope.allCases {
      let choice = GitReviewSelection(scope: scope)
      let expected = try repository.compare(choice)
      let pinned = try repository.compare(
        choice, endpoints: GitReviewEndpoints(old: expected.oldEndpoint, new: expected.newEndpoint))
      XCTAssertEqual(pinned.files, expected.files, scope.rawValue)
    }
  }

  func testPreparationFailureRetainsRenderedComparisonSelectionAndCache() async throws {
    let git = try fixture()
    defer { git.remove() }
    let view = try TreeViewFixture(root: git.root, includeControls: true)
    defer { view.close() }
    let model = view.model
    model.refresh()
    try await waitUntil { !model.isLoading && model.location != nil }
    try await waitForJavaScript(
      model.webView,
      "window.reviewDiagnostics?.().activeTasks === 0 && document.querySelector('diffs-container') != null"
    )
    let location = try XCTUnwrap(model.location)
    try await selectLine(model, location: location)
    let comparison = try XCTUnwrap(model.comparison)
    let endpoints = GitReviewEndpoints(
      old: GitReviewEndpoint(
        kind: .commit, revision: String(repeating: "0", count: 40), label: "missing"),
      new: comparison.newEndpoint)
    _ = try await model.webView.evaluateJavaScript(
      """
      window.retainedDiff = document.querySelector('diffs-container');
      window.comparisonInstalls = 0;
      const begin = window.prepareReviewComparison;
      window.prepareReviewComparison = payload => { window.comparisonInstalls++; begin(payload); };
      true
      """)
    let repository = model.repository
    do {
      _ = try await Task.detached {
        try RepositoryReviewModel.prepareComparison(
          repository: repository, selection: comparison.selection, endpoints: endpoints)
      }.value
      XCTFail("Missing commit must fail preparation")
    } catch {}
    XCTAssertEqual(model.location, location)
    XCTAssertEqual(model.selection, comparison.selection)
    XCTAssertNil(model.endpoints)
    XCTAssertFalse(model.isLoading)
    XCTAssertNil(model.error)

    // The ordinary refresh path also leaves the old view usable when preparation fails.
    model.applyComparison(comparison.selection, endpoints: endpoints)
    XCTAssertEqual(model.location, location)
    XCTAssertEqual(model.selectedRange?.start, 1)
    try await waitUntil { !model.isLoading }
    XCTAssertNotNil(model.error)
    XCTAssertEqual(model.comparison?.identity, comparison.identity)
    XCTAssertEqual(model.location, location)
    XCTAssertEqual(model.selectedRange?.start, 1)
    try await waitForJavaScript(
      model.webView,
      "window.retainedDiff === document.querySelector('diffs-container') && window.comparisonInstalls === 0"
    )
    model.refresh()
    try await waitUntil { !model.isLoading }
    try await waitForJavaScript(model.webView, "window.comparisonInstalls === 1")
    assertHidden(view)
  }

  func testPreparedInstallationIsSynchronousCancelsRefreshAndPreservesNavigation() async throws {
    let git = try fixture()
    defer { git.remove() }
    let view = try TreeViewFixture(root: git.root, includeControls: true)
    defer { view.close() }
    let model = view.model
    model.refresh()
    try await waitUntil { !model.isLoading && model.location != nil }
    model.selectFile("b.swift")
    model.navigate(backwards: true)
    XCTAssertTrue(model.canGoForward)
    let location = try XCTUnwrap(model.location)
    try await waitForJavaScript(model.webView, "typeof window.reviewDiagnostics === 'function'")
    try await selectLine(model, location: location)
    let comparison = try XCTUnwrap(model.comparison)
    let endpoints = GitReviewEndpoints(old: comparison.oldEndpoint, new: comparison.newEndpoint)
    let repository = model.repository
    let prepared = try await Task.detached {
      try RepositoryReviewModel.prepareComparison(
        repository: repository, selection: comparison.selection, endpoints: endpoints)
    }.value
    var interactions = 0
    var notesChanged = 0
    var refreshes = 0
    model.onInteraction = { interactions += 1 }
    model.onNotesChanged = { _ in notesChanged += 1 }
    let subscription = model.$isLoading.dropFirst().sink { if $0 { refreshes += 1 } }
    defer { subscription.cancel() }
    try git.write("a.swift", "let obsolete = 99\n")
    model.refresh()
    model.applyPreparedComparison(prepared, selection: comparison.selection, endpoints: endpoints)
    // No suspension is needed to observe all installed native state and cached selected content.
    XCTAssertFalse(model.isLoading)
    XCTAssertFalse(model.isLoadingFile)
    XCTAssertEqual(model.endpoints, endpoints)
    XCTAssertEqual(model.location, location)
    XCTAssertEqual(model.selectedRange?.start, 1)
    XCTAssertTrue(model.canGoForward)
    XCTAssertEqual(model.paths, prepared.paths)
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertEqual(model.location, location)
    XCTAssertEqual(refreshes, 1)  // Only the deliberately superseded refresh.
    XCTAssertEqual(interactions, 0)
    XCTAssertEqual(notesChanged, 0)
    model.navigate(backwards: false)
    XCTAssertEqual(model.selectedPath, "b.swift")
    XCTAssertFalse(model.isLoadingFile)
    assertHidden(view)
  }

  func testMetadataRestoresPinsRefreshRetainsThemAndNamedChoiceClearsThem() async throws {
    let git = try fixture()
    defer { git.remove() }
    let repository = try GitReviewRepository.discover(at: git.root)
    let selection = GitReviewSelection(scope: .custom)
    let original = try repository.compare(selection)
    let endpoints = GitReviewEndpoints(old: original.oldEndpoint, new: original.newEndpoint)
    let store = ReviewMetadataStore(
      directory: git.root.appendingPathComponent(".git/review-test-state"))
    try store.save(
      ReviewMetadata(selection: selection, endpoints: endpoints), root: repository.root.path)
    XCTAssertEqual(try store.load(root: repository.root.path).endpoints, endpoints)
    let encoded = try JSONEncoder().encode(
      ReviewMetadata(selection: selection, endpoints: endpoints))
    XCTAssertEqual(
      try JSONDecoder().decode(ReviewMetadata.self, from: encoded).endpoints, endpoints)
    var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    legacy.removeValue(forKey: "endpoints")
    let restoredLegacy = try JSONDecoder().decode(
      ReviewMetadata.self, from: JSONSerialization.data(withJSONObject: legacy))
    XCTAssertNil(restoredLegacy.endpoints)
    try git.write("a.swift", "let newest = 4\n")
    try git.commit("later")
    let latest = try git.git(["rev-parse", "HEAD"]).trimmingCharacters(in: .newlines)
    let view = try TreeViewFixture(root: git.root, includeControls: true)
    defer { view.close() }
    let model = view.model
    XCTAssertEqual(model.endpoints, endpoints)
    model.refresh()
    try await waitUntil { !model.isLoading && model.location != nil }
    XCTAssertEqual(model.comparison?.newEndpoint.revision, endpoints.new.revision)
    model.refresh()
    try await waitUntil { !model.isLoading }
    XCTAssertEqual(model.endpoints, endpoints)
    XCTAssertEqual(model.comparison?.newEndpoint.revision, endpoints.new.revision)
    var interactions = 0
    var refreshes = 0
    model.onInteraction = { interactions += 1 }
    let subscription = model.$isLoading.dropFirst().sink { if $0 { refreshes += 1 } }
    defer { subscription.cancel() }
    model.recordInteraction()  // The native control owns reporting the human choice.
    model.applyComparison(selection)
    // The displayed comparison keeps its pins until the replacement is ready.
    XCTAssertEqual(model.endpoints, endpoints)
    try await waitUntil { !model.isLoading }
    XCTAssertNil(model.endpoints)
    try await Task.sleep(for: .milliseconds(250))
    XCTAssertEqual(model.comparison?.newEndpoint.revision, latest)
    XCTAssertEqual(refreshes, 1)
    XCTAssertEqual(interactions, 1)
    XCTAssertNil(try store.load(root: repository.root.path).endpoints)
    XCTAssertNil(model.error)
    assertHidden(view)
  }

  private func fixture() throws -> GitReviewFixture {
    let git = try GitReviewFixture()
    for path in ["a.swift", "b.swift"] { try git.write(path, "let value = 1\n") }
    try git.commit("base")
    for path in ["a.swift", "b.swift"] { try git.write(path, "let value = 2\n") }
    try git.commit("change")
    for path in ["a.swift", "b.swift"] { try git.write(path, "let value = 3\n") }
    return git
  }

  private func assertHidden(_ view: TreeViewFixture) {
    XCTAssertFalse(view.window.isKeyWindow)
    XCTAssertEqual(view.window.alphaValue, 0)
    XCTAssertTrue(view.window.ignoresMouseEvents)
  }

  private func selectLine(_ model: RepositoryReviewModel, location: ReviewLocation) async throws {
    _ = try await model.webView.evaluateJavaScript(
      """
      window.webkit.messageHandlers.reviewEvent.postMessage({type:'selection', id:'\(location.id)', range:{side:'additions', start:1, end:1}});
      true
      """)
    try await waitUntil { model.selectedRange?.start == 1 }
  }

}
