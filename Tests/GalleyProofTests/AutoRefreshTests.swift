import AppKit
import Combine
import XCTest

@testable import GalleyProof

@MainActor
final class AutoRefreshTests: XCTestCase {
  func testFingerprintIgnoresIgnoredFilesAndNoticesRepeatEditsStagingAndCommits() throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write(".gitignore", "build/\n")
    try git.write("a.txt", "one\n")
    try git.commit("base")
    let repository = try GitReviewRepository.discover(at: git.root)
    let clean = try repository.changeFingerprint()

    try git.write("build/output.o", "binary")
    XCTAssertEqual(try repository.changeFingerprint(), clean)

    try git.write("a.txt", "two\n")
    let edited = try repository.changeFingerprint()
    XCTAssertNotEqual(edited, clean)
    // The changed path stays the same; the file's own stat still changes the fingerprint.
    try git.write("a.txt", "three\n")
    let editedAgain = try repository.changeFingerprint()
    XCTAssertNotEqual(editedAgain, edited)
    try git.git(["add", "a.txt"])
    let staged = try repository.changeFingerprint()
    XCTAssertNotEqual(staged, editedAgain)
    try git.git(["commit", "-m", "three"])
    XCTAssertNotEqual(try repository.changeFingerprint(), staged)
    try git.write("new.txt", "untracked\n")
    XCTAssertNotEqual(try repository.changeFingerprint(), clean)
    XCTAssertEqual(repository.gitDirectories().count, 1)
  }

  func testMutableViewsRefreshAfterChangesAndWaitForPiAndNotes() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write(".gitignore", "build/\n")
    try git.write("a.txt", "one\n")
    try git.commit("base")
    try git.write("a.txt", "two\n")
    let review = ReviewWorkspaceWindow(
      root: git.root, repository: try GitReviewRepository.discover(at: git.root),
      store: ReviewMetadataStore(directory: git.root.appendingPathComponent(".git/review")),
      suppressWindowPresentation: true, autoRefresh: true)
    defer { review.finishClosing() }
    let model = try XCTUnwrap(review.model)
    model.autoRefreshDelay = .milliseconds(150)
    try await waitUntil { !model.isLoading && model.location != nil }
    XCTAssertTrue(model.autoRefreshEnabled)
    XCTAssertTrue(model.followsLocalChanges)
    // Let the watcher start before changing files.
    try await Task.sleep(for: .milliseconds(600))
    var shown = try XCTUnwrap(model.location)

    try git.write("a.txt", "three\n")
    try await waitUntil { !model.isLoading && model.location != nil && model.location != shown }
    XCTAssertEqual(model.selectedPath, "a.txt")
    shown = try XCTUnwrap(model.location)

    // Ignored output never refreshes the view.
    try git.write("build/output.o", "binary")
    try await Task.sleep(for: .milliseconds(1200))
    XCTAssertEqual(model.location, shown)
    XCTAssertNil(model.refreshHold)

    // During a Pi turn, changes wait and the status says so.
    review.presentationModel.isWorking = true
    let readsBeforeHold = model.fingerprintReads
    try git.write("a.txt", "four\n")
    try await waitUntil { model.refreshHold == .piWorking }
    XCTAssertEqual(model.location, shown)
    XCTAssertEqual(model.fingerprintReads, readsBeforeHold)
    XCTAssertEqual(
      review.presentationModel.status(code: model.status)?.text,
      "Pi working · diff updates when Pi settles")
    review.presentationModel.isWorking = false
    try await waitUntil { !model.isLoading && model.location != nil && model.location != shown }
    XCTAssertNil(model.refreshHold)
    shown = try XCTUnwrap(model.location)

    // An open note keeps the view in place until it closes.
    model.addNote()
    XCTAssertNotNil(model.composingNoteID)
    try git.write("a.txt", "five\n")
    try await waitUntil { model.refreshHold == .editing }
    XCTAssertEqual(model.location, shown)
    XCTAssertEqual(model.status?.text, "Files changed · updates after this note")
    try await model.finishLiveComposer()
    try await waitUntil { !model.isLoading && model.location != nil && model.location != shown }
    XCTAssertNil(model.error)
  }

  func testHoldDuringPreparationDefersCommitAndRereadsAfterSettle() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("a.txt", "base\n")
    try git.commit("base")
    let review = ReviewWorkspaceWindow(
      root: git.root, repository: try GitReviewRepository.discover(at: git.root),
      store: ReviewMetadataStore(directory: git.root.appendingPathComponent(".git/review")),
      suppressWindowPresentation: true, autoRefresh: true)
    defer { review.finishClosing() }
    let model = try XCTUnwrap(review.model)
    model.autoRefreshDelay = .milliseconds(100)
    try await waitUntil { !model.isLoading && model.comparison != nil }
    let original = model.comparisonReadAt
    var commits = 0
    model.onComparisonPrepared = { _, _, _ in
      XCTAssertFalse(review.presentationModel.isWorking)
      commits += 1
    }
    var installations: [[String]] = []
    model.onComparisonInstalled = { [weak model] in
      installations.append(model?.comparison?.files.map(\.path) ?? [])
    }
    let loading = model.$isLoading.first(where: { $0 }).sink { _ in
      review.presentationModel.isWorking = true
    }
    defer { loading.cancel() }
    try git.write("before.txt", "before settle\n")
    model.noticeLocalChange()
    try await waitUntil { model.refreshHold == .piWorking && !model.isLoading }
    XCTAssertEqual(commits, 0)
    XCTAssertTrue(installations.isEmpty)
    XCTAssertEqual(model.comparisonReadAt, original)
    try FileManager.default.removeItem(at: git.root.appendingPathComponent("before.txt"))
    try git.write("after.txt", "after settle\n")
    review.presentationModel.isWorking = false
    try await waitUntil { !installations.isEmpty }
    XCTAssertEqual(installations, [["after.txt"]])
    XCTAssertEqual(commits, 1)
    XCTAssertNil(model.refreshHold)
  }

  func testWatchedUntrackedMembershipAndContentsFollowIndependentChanges() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("base", "base\n")
    try git.commit("base")
    let repo = try GitReviewRepository.discover(at: git.root)
    let model = RepositoryReviewModel(
      repository: repo,
      store: ReviewMetadataStore(directory: git.root.appendingPathComponent(".git/review")))
    defer { model.close() }
    model.autoRefreshDelay = .milliseconds(50)
    model.startAutoRefresh()
    model.refresh()
    try await waitUntil { model.isEmptyComparison && !model.isLoading }

    try git.write("new", "one\n")
    try await waitUntil {
      model.location?.file.path == "new" && model.location?.file.isUntracked == true
    }
    // In-place write changes the file, not its membership. Reuse filenames, never file contents.
    try "one\ntwo\n".write(
      to: git.root.appendingPathComponent("new"), atomically: false, encoding: .utf8)
    try await waitUntil { model.comparison?.totalLineCounts.additions == 2 }
    try FileManager.default.moveItem(
      at: git.root.appendingPathComponent("new"), to: git.root.appendingPathComponent("renamed"))
    try await waitUntil { model.comparison?.files.map(\.path) == ["renamed"] }
    try git.write(".git/info/exclude", "renamed\n")
    try await waitUntil { model.isEmptyComparison }
    try git.git(["add", "--force", "renamed"])
    try await waitUntil {
      model.location?.file.path == "renamed" && model.location?.file.isUntracked == false
    }
  }

  func testExplicitRefreshRebuildsInventoryWithoutAnEvent() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    let excludes = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: excludes) }
    try "".write(to: excludes, atomically: true, encoding: .utf8)
    let link = git.root.appendingPathComponent(".git/info/exclude")
    if FileManager.default.fileExists(atPath: link.path) {
      try FileManager.default.removeItem(at: link)
    }
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: excludes)
    try git.write("base", "base\n")
    try git.commit("base")
    try git.write("local", "local\n")
    let repo = try GitReviewRepository.discover(at: git.root)
    let model = RepositoryReviewModel(
      repository: repo,
      store: ReviewMetadataStore(directory: git.root.appendingPathComponent(".git/review")))
    defer { model.close() }
    model.autoRefreshDelay = .milliseconds(50)
    model.startAutoRefresh()
    model.refresh()
    try await waitUntil { model.fingerprintReads > 0 && model.location?.file.path == "local" }
    model.showView(.uncommitted)
    try await waitUntil { !model.isLoading && model.location?.file.path == "local" }
    // The target of the info/exclude symlink is outside every watched directory.
    try "local\n".write(to: excludes, atomically: true, encoding: .utf8)
    model.refresh()
    try await waitUntil { model.isEmptyComparison }
  }

  func testActiveBaseRefAloneRefreshesItsMergeBase() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("base.txt", "base\n")
    try git.commit("base")
    try git.git(["checkout", "-b", "topic"])
    try git.write("topic.txt", "topic\n")
    try git.commit("topic")
    let repository = try GitReviewRepository.discover(at: git.root)
    let review = ReviewWorkspaceWindow(
      root: git.root, repository: repository,
      store: ReviewMetadataStore(directory: git.root.appendingPathComponent(".git/review")),
      suppressWindowPresentation: true, autoRefresh: true)
    defer { review.finishClosing() }
    let model = try XCTUnwrap(review.model)
    model.autoRefreshDelay = .milliseconds(100)
    try await waitUntil { !model.isLoading && model.canShowCommits }
    model.showView(.base)
    try await waitUntil { !model.isLoading && model.comparisonView == .base }
    let before = try repository.changeFingerprint(for: model.selection)
    try git.git(["branch", "unrelated", "HEAD"])
    XCTAssertEqual(try repository.changeFingerprint(for: model.selection), before)
    try git.git(["branch", "-f", "main", "HEAD"])
    XCTAssertNotEqual(try repository.changeFingerprint(for: model.selection), before)
    // Real ref events, without a working-file, index or HEAD change.
    let head = try XCTUnwrap(repository.headRevision())
    try await waitUntil { model.comparison?.oldEndpoint.revision == head }
    XCTAssertEqual(model.baseTitle, "vs main")
    XCTAssertTrue(model.isEmptyComparison)
  }

  func testExcludedUntrackedAndIgnoredChurnInAPinnedWorkingViewAreRateLimited() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write(".gitignore", "build/\n")
    try git.write("a.txt", "one\n")
    try git.commit("base")
    try git.write("a.txt", "two\n")
    let review = ReviewWorkspaceWindow(
      root: git.root, repository: try GitReviewRepository.discover(at: git.root),
      store: ReviewMetadataStore(directory: git.root.appendingPathComponent(".git/review")),
      suppressWindowPresentation: true, autoRefresh: true)
    defer { review.finishClosing() }
    let model = try XCTUnwrap(review.model)
    model.autoRefreshDelay = .milliseconds(150)
    try await waitUntil { !model.isLoading && model.location != nil }
    try await Task.sleep(for: .milliseconds(600))
    let excluded = GitReviewSelection(includeUntracked: false)
    let pins = try model.repository.resolveEndpoints(excluded)
    model.applyComparison(excluded, endpoints: pins)
    try await waitUntil { !model.isLoading && model.endpoints == pins }
    let shown = model.comparisonReadAt
    let reads = model.fingerprintReads
    try git.write("excluded.txt", "not part of this comparison\n")
    let clock = ContinuousClock()
    let end = clock.now + .seconds(2)
    var index = 0
    while clock.now < end {
      try git.write("build/out-\(index).o", "binary")
      index += 1
      try await Task.sleep(for: .milliseconds(40))
    }
    try await Task.sleep(for: .milliseconds(800))
    // At most one read per 300 ms (twice the debounce), never one per event.
    XCTAssertLessThanOrEqual(model.fingerprintReads - reads, 9)
    XCTAssertGreaterThan(model.fingerprintReads - reads, 0)
    XCTAssertEqual(model.comparisonReadAt, shown)
  }

  func testUnstagedRefreshRereadsSelectedContextWhenBothSidesChangeTogether() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("context", "original\n")
    try git.commit("base")
    let review = ReviewWorkspaceWindow(
      root: git.root, repository: try GitReviewRepository.discover(at: git.root),
      store: ReviewMetadataStore(directory: git.root.appendingPathComponent(".git/review")),
      suppressWindowPresentation: true, autoRefresh: true)
    defer { review.finishClosing() }
    let model = try XCTUnwrap(review.model)
    model.autoRefreshDelay = .milliseconds(100)
    model.showAllFiles = true
    model.showOther(.unstaged)
    try await waitUntil { !model.isLoading && model.location?.file.path == "context" }
    let original = try XCTUnwrap(model.location)
    try git.write("context", "replacement\n")
    try git.git(["add", "context"])
    model.noticeLocalChange()
    try await waitUntil {
      !model.isLoading && model.location?.newDigest == ReviewLocation.digest("replacement\n")
    }
    XCTAssertEqual(model.selectedPath, "context")
    XCTAssertNotEqual(model.location, original)
    XCTAssertEqual(model.comparison?.files, [])
  }

  func testCommitPicksAndRangesOnlyReturnToNewestWhenHEADMoves() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("a.txt", "one\n")
    try git.commit("first")
    try git.write("a.txt", "two\n")
    try git.commit("second")
    let review = ReviewWorkspaceWindow(
      root: git.root, repository: try GitReviewRepository.discover(at: git.root),
      store: ReviewMetadataStore(directory: git.root.appendingPathComponent(".git/review")),
      suppressWindowPresentation: true, autoRefresh: true)
    defer { review.finishClosing() }
    let model = try XCTUnwrap(review.model)
    model.autoRefreshDelay = .milliseconds(150)
    try await waitUntil { !model.isLoading && model.comparison != nil && !model.history.isEmpty }
    let first = try XCTUnwrap(model.history.last?.revision)
    model.selectCommits([first])
    try await waitUntil {
      !model.isLoading && model.preference.commits?.newest == first && model.location != nil
    }
    XCTAssertFalse(model.followsLocalChanges)
    try await Task.sleep(for: .milliseconds(600))
    let shown = model.comparisonReadAt
    try git.write("a.txt", "three\n")
    try await Task.sleep(for: .milliseconds(1500))
    XCTAssertEqual(model.comparisonReadAt, shown)
    XCTAssertEqual(model.preference.commits?.newest, first)

    try git.commit("third")
    let third = try XCTUnwrap(model.repository.headRevision())
    try await waitUntil { model.comparison?.newEndpoint.revision == third }
    XCTAssertNil(model.preference.commits)
    XCTAssertEqual(model.comparisonView, .commits)

    model.selectCommits([first, third])
    try await waitUntil { !model.isLoading && model.preference.commits?.isRange == true }
    try git.write("a.txt", "four\n")
    try git.commit("fourth")
    let fourth = try XCTUnwrap(model.repository.headRevision())
    try await waitUntil { model.comparison?.newEndpoint.revision == fourth }
    XCTAssertNil(model.preference.commits)
    XCTAssertEqual(model.comparison?.oldEndpoint.revision, third)
    XCTAssertEqual(model.comparisonView, .commits)
  }

}
