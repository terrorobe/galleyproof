import Foundation
import XCTest

@testable import GalleyProof

@MainActor
final class DocumentVersionTests: XCTestCase {
  func testSessionActivityCoalescesRepeatedWritesIntoOneVersion() throws {
    let fixture = try VersionFixture(source: "Initial")
    defer { fixture.remove() }
    let tab = DocumentTab(fileURL: fixture.fileURL)
    defer { tab.prepareForClose() }
    tab.associate(
      withSessionID: "session-1",
      activityActive: false
    )

    tab.beginSessionActivity()
    try fixture.write("Intermediate")
    tab.forceRefresh()
    try fixture.write("Settled")
    tab.forceRefresh()

    XCTAssertEqual(tab.versions.map(\.number), [1])
    XCTAssertEqual(tab.selectedDiffDescription, "Version 1 → Working")
    XCTAssertTrue(tab.isSessionActivityActive)

    tab.settleSessionActivity()

    XCTAssertEqual(tab.versions.map(\.number), [1, 2])
    XCTAssertEqual(tab.selectedDiffDescription, "Version 1 → 2")
    XCTAssertEqual(String(decoding: tab.versions.last?.data ?? Data(), as: UTF8.self), "Settled")
    XCTAssertFalse(tab.isSessionActivityActive)
  }

  func testSavedSyntheticBaselinesStillRestoreAndRender() throws {
    let fixture = try VersionFixture(source: "New draft")
    defer { fixture.remove() }
    let history = DocumentHistoryStore(
      directoryURL: fixture.directory.appendingPathComponent("history"))
    XCTAssertTrue(
      history.save(
        [
          DocumentVersion(number: 0, data: Data(), isSyntheticBaseline: true),
          DocumentVersion(number: 1, data: Data("New draft".utf8)),
        ], for: fixture.fileURL))
    let tab = DocumentTab(fileURL: fixture.fileURL, historyStore: history)
    defer { tab.prepareForClose() }
    XCTAssertEqual(tab.versions.map(\.number), [0, 1])
    XCTAssertEqual(tab.selectedDiffDescription, "New file → Version 1")
    XCTAssertTrue(tab.versions[0].isSyntheticBaseline)
    tab.associate(withSessionID: "session-1", activityActive: true)
    tab.associate(withSessionID: "session-1", activityActive: true)
    XCTAssertEqual(tab.versions.map(\.number), [0, 1])
    XCTAssertEqual(tab.selectedDiffDescription, "Version 1 → Working")
    tab.settleSessionActivity()
    XCTAssertEqual(tab.versions.map(\.number), [0, 1])
    XCTAssertEqual(tab.selectedDiffDescription, "New file → Version 1")
  }

  func testNavigatesBetweenSettledAndWorkingComparisons() throws {
    let fixture = try VersionFixture(source: "Version one")
    defer { fixture.remove() }
    let tab = DocumentTab(fileURL: fixture.fileURL)
    defer { tab.prepareForClose() }

    tab.beginSessionActivity()
    try fixture.write("Version two")
    tab.settleSessionActivity()
    tab.beginSessionActivity()
    try fixture.write("Working three")
    tab.forceRefresh()
    XCTAssertEqual(tab.selectedDiffDescription, "Version 2 → Working")

    tab.selectPreviousDiff()
    XCTAssertEqual(tab.selectedDiffDescription, "Version 1 → 2")
    XCTAssertTrue(tab.canSelectNextDiff)

    tab.selectNextDiff()
    XCTAssertEqual(tab.selectedDiffDescription, "Version 2 → Working")
  }

  func testReadFailureAtSettlementEndsActivityWithoutAddingAVersion() throws {
    let fixture = try VersionFixture(source: "Unavailable")
    defer { fixture.remove() }
    let tab = DocumentTab(fileURL: fixture.fileURL)
    defer { tab.prepareForClose() }

    tab.beginSessionActivity()
    try FileManager.default.removeItem(at: fixture.fileURL)
    tab.settleSessionActivity()

    XCTAssertEqual(tab.versions.map(\.number), [1])
    XCTAssertFalse(tab.isSessionActivityActive)
    XCTAssertNotNil(tab.readError)
  }

  func testSettlingUnchangedActivityDoesNotAddAVersion() throws {
    let fixture = try VersionFixture(source: "Unchanged")
    defer { fixture.remove() }
    let tab = DocumentTab(fileURL: fixture.fileURL)
    defer { tab.prepareForClose() }

    tab.beginSessionActivity()
    tab.settleSessionActivity()

    XCTAssertEqual(tab.versions.map(\.number), [1])
    XCTAssertNil(tab.selectedDiffDescription)
  }

  func testTracksFileModificationDateEvenWhenContentIsUnchanged() throws {
    let fixture = try VersionFixture(source: "Unchanged")
    defer { fixture.remove() }
    let initialDate = Date(timeIntervalSince1970: 1_700_000_000)
    try FileManager.default.setAttributes(
      [.modificationDate: initialDate],
      ofItemAtPath: fixture.fileURL.path
    )
    let tab = DocumentTab(fileURL: fixture.fileURL)
    defer { tab.prepareForClose() }

    XCTAssertEqual(
      try XCTUnwrap(tab.fileModificationDate).timeIntervalSince1970,
      initialDate.timeIntervalSince1970,
      accuracy: 0.001
    )

    let editedDate = initialDate.addingTimeInterval(60)
    try FileManager.default.setAttributes(
      [.modificationDate: editedDate],
      ofItemAtPath: fixture.fileURL.path
    )
    tab.forceRefresh()

    XCTAssertEqual(
      try XCTUnwrap(tab.fileModificationDate).timeIntervalSince1970,
      editedDate.timeIntervalSince1970,
      accuracy: 0.001
    )
  }
}

private struct VersionFixture {
  let directory: URL
  let fileURL: URL

  init(source: String) throws {
    directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("galley-version-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    fileURL = directory.appendingPathComponent("draft.md")
    try source.write(to: fileURL, atomically: true, encoding: .utf8)
  }

  func write(_ source: String) throws {
    try source.write(to: fileURL, atomically: true, encoding: .utf8)
  }

  func remove() {
    try? FileManager.default.removeItem(at: directory)
  }
}

@MainActor
final class GitTrackedDocumentTests: XCTestCase {
  func testGitTrackedMarkdownComparesWithHEADAndKeepsNoCapturedVersions() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("plan.md", "# Plan\n\nFirst\n")
    try git.commit("plan")
    try git.write("plan.md", "# Plan\n\nSecond\n")
    let url = git.root.appendingPathComponent("plan.md")
    let history = DocumentHistoryStore(
      directoryURL: git.root.appendingPathComponent(".git/history-test"))
    // An older capture of a tracked file stays hidden, and is left to retention pruning.
    XCTAssertTrue(history.save([DocumentVersion(number: 1, data: Data("old".utf8))], for: url))
    let tab = DocumentTab(fileURL: url, historyStore: history)
    defer { tab.prepareForClose() }
    try await waitUntil { tab.gitTracked }
    XCTAssertTrue(tab.versions.isEmpty)
    XCTAssertEqual(tab.selectedDiffDescription, "HEAD → Saved")
    XCTAssertNil(tab.selectedDiffDate)
    try git.write("plan.md", "# Plan\n\nThird\n")
    tab.forceRefresh()
    XCTAssertTrue(tab.versions.isEmpty)
    XCTAssertEqual(history.load(for: url)?.map(\.number), [1])

    // Opened on its own, Changes shows the Git diff; inside a review, Code changes covers it.
    tab.setDisplayMode(.changes)
    try await waitFor(
      tab, "document.querySelector('.diff-line-addition')?.textContent.includes('Third')")
    try git.commit("save")
    tab.forceRefresh()
    try await waitFor(tab, "!document.querySelector('.diff-line-addition, .diff-line-deletion')")
    XCTAssertEqual(tab.displayMode, .changes)
    tab.onReviewComment = { _ in }
    XCTAssertTrue(tab.showsChangesMode, "A document comment action does not imply code coverage")
    tab.codeReviewCheckout = git.root.canonicalFileURL
    XCTAssertEqual(tab.displayMode, .preview)
    XCTAssertFalse(tab.showsChangesMode)
    tab.setDisplayMode(.changes)
    XCTAssertEqual(tab.displayMode, .preview)
  }

  func testUntrackedMarkdownInsideARepositoryStillCapturesVersions() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("README.md", "tracked\n")
    try git.commit("base")
    try git.write("draft--body.md", "Title\n\nFirst\n")
    let url = git.root.appendingPathComponent("draft--body.md")
    let history = DocumentHistoryStore(
      directoryURL: git.root.appendingPathComponent(".git/history"))
    let tab = DocumentTab(fileURL: url, historyStore: history)
    defer { tab.prepareForClose() }
    try git.write("draft--body.md", "Title\n\nSecond\n")
    tab.forceRefresh()
    XCTAssertNil(history.load(for: url), "Do not save before the background membership check")
    try await waitUntil { tab.versions.count == 2 }
    XCTAssertEqual(history.load(for: url)?.map(\.data), tab.versions.map(\.data))
    XCTAssertFalse(tab.gitTracked)
    XCTAssertTrue(tab.showsChangesMode)
  }

  func testIndexOnlyAddAndRemovalSwitchHistoryWithoutAnInterveningDocumentWrite() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    let name = "notes/[draft].md"
    let file = git.root.appendingPathComponent(name)
    let history = DocumentHistoryStore(
      directoryURL: git.root.appendingPathComponent(".git/history"))
    try git.write(name, "first")
    let tab = DocumentTab(fileURL: file, historyStore: history)
    defer { tab.prepareForClose() }
    try await waitUntil { history.load(for: file)?.last?.data == Data("first".utf8) }
    try git.write(name, "second")
    tab.forceRefresh()
    try await waitUntil { history.load(for: file)?.last?.data == Data("second".utf8) }

    try git.git(["--literal-pathspecs", "add", "--", name])
    try await waitUntil { tab.gitTracked }
    XCTAssertEqual(tab.selectedDiffDescription, "New file → Saved", "Unborn HEAD")
    XCTAssertTrue(tab.versions.isEmpty)
    try git.write(name, "tracked only")
    tab.forceRefresh()
    try git.commit("first commit")
    try await waitUntil { tab.selectedDiffDescription == "HEAD → Saved" }
    let prior = [Data("first".utf8), Data("second".utf8)]
    XCTAssertEqual(history.load(for: file)?.map(\.data), prior)

    try git.write(name, "current")
    tab.forceRefresh()
    try git.git(["--literal-pathspecs", "rm", "--cached", "--", name])
    try await waitUntil {
      !tab.gitTracked && history.load(for: file)?.last?.data == Data("current".utf8)
    }
    XCTAssertEqual(tab.versions.map(\.data), prior + [Data("current".utf8)])
    XCTAssertEqual(history.load(for: file)?.map(\.data), tab.versions.map(\.data))
  }

  func testInitiallyExternalDraftDetectsAWorktreeCreatedWhileOpen() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    let marker = git.root.appendingPathComponent(".git")
    let parked = git.root.appendingPathComponent("metadata")
    try FileManager.default.moveItem(at: marker, to: parked)
    try git.write("draft.md", "first")
    let file = git.root.appendingPathComponent("draft.md")
    let history = DocumentHistoryStore(directoryURL: git.root.appendingPathComponent("history"))
    let tab = DocumentTab(fileURL: file, historyStore: history, documentSafetyInterval: 0.4)
    defer { tab.prepareForClose() }
    XCTAssertEqual(history.load(for: file)?.last?.data, Data("first".utf8))
    try FileManager.default.moveItem(at: parked, to: marker)
    try git.git(["add", "draft.md"])
    try await waitUntil { tab.gitTracked }
    XCTAssertTrue(tab.versions.isEmpty)
    XCTAssertEqual(history.load(for: file)?.map(\.data), [Data("first".utf8)])
  }

  func testAddAndRefreshBeforeIndexNotificationCannotPersistTrackedBytes() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("draft.md", "untracked")
    let file = git.root.appendingPathComponent("draft.md")
    let history = DocumentHistoryStore(
      directoryURL: git.root.appendingPathComponent(".git/history"))
    let tab = DocumentTab(fileURL: file, historyStore: history)
    defer { tab.prepareForClose() }
    try await waitUntil { history.load(for: file) != nil }
    // No yield to the main actor between git add and the synchronous capture boundary.
    try git.git(["commit", "--allow-empty", "-m", "base"])
    try git.git(["add", "draft.md"])
    try git.write("draft.md", "tracked")
    tab.refreshIfChanged()
    try await waitUntil { tab.gitTracked }
    XCTAssertEqual(history.load(for: file)?.map(\.data), [Data("untracked".utf8)])
    XCTAssertEqual(tab.selectedDiffDescription, "New file → Saved")
  }

  func testRefOnlyUpdateInLinkedWorktreeRefreshesHEADWithoutRevealingHeldBytes() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    let name = "docs/topic.md"
    try git.write(name, "old\n")
    try git.commit("old")
    try git.write(name, "saved\n")
    try git.commit("saved")
    let linked = git.root.appendingPathComponent("linked")
    try git.git(["worktree", "add", "-b", "review", linked.path, "HEAD"])
    let file = linked.appendingPathComponent(name)
    let tab = DocumentTab(fileURL: file)
    defer { tab.prepareForClose() }
    try await waitUntil { tab.gitTracked }
    tab.setDisplayMode(.changes)
    // Moving the checked-out ref changes neither this worktree's HEAD file nor its index.
    try git.git(["update-ref", "refs/heads/review", "HEAD^"])
    try await waitFor(
      tab, "document.querySelector('.diff-line-deletion')?.textContent.includes('old')")
    try await waitFor(
      tab, "document.querySelector('.diff-line-addition')?.textContent.includes('saved')")

    tab.managedPresentation = true
    try git.git(["update-ref", "refs/heads/review", "HEAD"])
    try await waitUntil { tab.hasPendingPresentation }
    try Data("held\n".utf8).write(to: file, options: .atomic)
    tab.forceRefresh()
    try await waitFor(
      tab, "document.querySelector('.diff-line-addition')?.textContent.includes('saved')")
    tab.revealPendingPresentation()
    try await waitFor(
      tab, "document.querySelector('.diff-line-deletion')?.textContent.includes('saved')")
    try await waitFor(
      tab, "document.querySelector('.diff-line-addition')?.textContent.includes('held')")
    XCTAssertTrue(tab.versions.isEmpty)
  }

  func testExplicitRefreshRecoversMissingHEADBlobWithoutReportingANewFile() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("draft.md", "base\n")
    try git.commit("base")
    let file = git.root.appendingPathComponent("draft.md")
    let object = try git.git(["rev-parse", "HEAD:draft.md"]).trimmingCharacters(in: .newlines)
    let blob = git.root.appendingPathComponent(
      ".git/objects/\(object.prefix(2))/\(object.dropFirst(2))")
    let saved = try Data(contentsOf: blob)
    try FileManager.default.removeItem(at: blob)
    try git.write("draft.md", "saved\n")
    let history = DocumentHistoryStore(
      directoryURL: git.root.appendingPathComponent(".git/history"))
    let tab = DocumentTab(fileURL: file, historyStore: history)
    defer { tab.prepareForClose() }
    try await waitUntil { tab.gitTracked && tab.gitComparisonIssue != nil }
    tab.setDisplayMode(.changes)
    XCTAssertNotEqual(tab.selectedDiffDescription, "New file → Saved")
    XCTAssertTrue(tab.versions.isEmpty)
    XCTAssertNil(history.load(for: file))
    // No worktree, index, or ref event: the explicit refresh must read Git again.
    try saved.write(to: blob)
    tab.forceRefresh()
    try await waitUntil {
      tab.gitComparisonIssue == nil && tab.selectedDiffDescription == "HEAD → Saved"
    }
    try await waitFor(
      tab, "document.querySelector('.diff-line-deletion')?.textContent.includes('base')")
  }

  func testMalformedBranchRefIsNotAnUnbornHEAD() throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("draft.md", "base")
    try git.commit("base")
    try git.write(".git/refs/heads/main", "invalid object name\n")
    let status = DocumentGitStatus.read(
      git.root.appendingPathComponent("draft.md"), checkout: git.root,
      gitDirectory: git.root.appendingPathComponent(".git"))
    XCTAssertTrue(status.tracked)
    XCTAssertNotNil(status.issue)
  }

  func testIndexReadFailureNeverAuthorizesHistoryAndRecoveryKeepsTheEditor() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("draft.md", "base")
    try git.commit("base")
    let file = git.root.appendingPathComponent("draft.md")
    let index = git.root.appendingPathComponent(".git/index")
    let savedIndex = try Data(contentsOf: index)
    let history = DocumentHistoryStore(
      directoryURL: git.root.appendingPathComponent(".git/history"))
    let tab = DocumentTab(fileURL: file, historyStore: history)
    defer { tab.prepareForClose() }
    try await waitUntil { tab.gitTracked }
    tab.setDisplayMode(.edit)
    try await waitFor(tab, "document.getElementById('raw-source')?.readOnly === false")
    _ = try await tab.webView.evaluateJavaScript(
      "document.getElementById('raw-source').value = 'private text'")
    _ = try await tab.liveDirtyState()

    try Data("invalid index".utf8).write(to: index, options: .atomic)
    try git.write("draft.md", "must not be captured")
    tab.forceRefresh()
    try await waitUntil { tab.gitComparisonIssue != nil }
    tab.retryHistoryPersistence()
    XCTAssertNil(history.load(for: file))
    XCTAssertTrue(tab.versions.isEmpty)
    try savedIndex.write(to: index, options: .atomic)
    try await waitUntil { tab.gitTracked && tab.gitComparisonIssue == nil }
    XCTAssertNil(history.load(for: file))
    XCTAssertTrue(tab.editConflict)
    XCTAssertTrue(tab.hasUnsavedEdits)
    try await waitFor(tab, "document.getElementById('raw-source').value === 'private text'")
  }

  func testCloseRetriesOnlyConfirmedUntrackedHistoryAfterTrackingChanges() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("draft.md", "first")
    let file = git.root.appendingPathComponent("draft.md")
    var fail = false
    let history = DocumentHistoryStore(
      directoryURL: git.root.appendingPathComponent(".git/history")
    ) { data, url in
      if fail { throw CocoaError(.fileWriteNoPermission) }
      try data.write(to: url, options: .atomic)
    }
    let tab = DocumentTab(fileURL: file, historyStore: history)
    defer { tab.prepareForClose() }
    try await waitUntil { history.load(for: file) != nil }
    fail = true
    try git.write("draft.md", "recover me")
    tab.refreshIfChanged()
    try await waitUntil { tab.historyPersistenceWarning != nil }

    try git.git(["add", "draft.md"])
    try git.write("draft.md", "tracked")
    tab.forceRefresh()
    try await waitUntil { tab.gitTracked }
    XCTAssertTrue(tab.versions.isEmpty)
    XCTAssertNotNil(tab.historyPersistenceWarning)
    fail = false
    tab.forceRefresh()
    tab.prepareForClose()
    XCTAssertEqual(
      history.load(for: file)?.map(\.data), [Data("first".utf8), Data("recover me".utf8)])
  }

  func testRenameIntoTrackedPathDoesNotReuseSourceMembership() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("tracked.md", "HEAD")
    try git.commit("base")
    try git.write("draft.md", "untracked")
    let old = git.root.appendingPathComponent("draft.md")
    let new = git.root.appendingPathComponent("tracked.md")
    let history = DocumentHistoryStore(
      directoryURL: git.root.appendingPathComponent(".git/history"))
    let tab = DocumentTab(fileURL: old, historyStore: history)
    defer { tab.prepareForClose() }
    try await waitUntil { history.load(for: old) != nil }
    try FileManager.default.removeItem(at: new)
    tab.forceRefresh()
    try FileManager.default.moveItem(at: old, to: new)
    try Data("tracked replacement".utf8).write(to: new)
    try await waitUntil { tab.fileURL == new.canonicalFileURL && tab.gitTracked }
    tab.forceRefresh()
    XCTAssertTrue(tab.versions.isEmpty)
    XCTAssertNil(history.load(for: old))
    XCTAssertEqual(history.load(for: new)?.map(\.data), [Data("untracked".utf8)])
  }

  func testChangesCoverageFollowsTheInstalledWorkspaceNotTheAttachmentActionOrPathPrefix()
    async throws
  {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("draft.md", "tracked")
    try git.commit("base")
    let linked = git.root.appendingPathComponent("nested")
    try git.git(["worktree", "add", "--detach", linked.path, "HEAD"])
    let file = linked.appendingPathComponent("draft.md")
    let document = DocumentController(
      fileURL: file, suppressWindowPresentation: true, standalone: false)
    defer { document.finishClosing() }
    let tab = document.tab
    try await waitUntil { tab.gitTracked }
    for root in [nil, git.root, linked] as [URL?] {
      let workspace = ReviewWorkspaceWindow(root: root, suppressWindowPresentation: true)
      defer { workspace.finishClosing() }
      tab.setDisplayMode(.changes)
      workspace.addDocument(document, role: .draft, focus: false)
      XCTAssertNotNil(tab.onReviewComment)
      if root != nil { try await waitUntil { workspace.model != nil } }
      XCTAssertEqual(tab.showsChangesMode, root != linked)
      XCTAssertEqual(tab.displayMode, root == linked ? .preview : .changes)
      workspace.removeDocument(document)
      XCTAssertTrue(tab.showsChangesMode)
    }
  }

  private func waitFor(_ tab: DocumentTab, _ script: String) async throws {
    for _ in 0..<200 {
      if (try? await tab.webView.evaluateJavaScript(script)) as? Bool == true { return }
      try await Task.sleep(for: .milliseconds(25))
    }
    XCTFail("Timed out waiting for \(script)")
    throw GitReviewError(message: "Timed out")
  }

  private func waitUntil(_ predicate: () -> Bool) async throws {
    for _ in 0..<200 {
      if predicate() { return }
      try await Task.sleep(for: .milliseconds(25))
    }
    XCTFail("Timed out")
    throw GitReviewError(message: "Timed out")
  }
}
