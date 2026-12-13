import AppKit
import Darwin
import WebKit
import XCTest

@testable import GalleyProof

@MainActor
final class DocumentLifecycleTests: XCTestCase {
  func testDiscardThenCancelDoesNotRetireEitherEditor() async throws {
    let fixture = try Fixture()
    defer { fixture.dispose() }
    try await edit(fixture.first, source: "Unsaved first")
    try await edit(fixture.second, source: "Unsaved second")
    let transaction = try XCTUnwrap(
      fixture.workspace.closeCoordinator.begin(documents: fixture.workspace.controllers))
    let prepared = await transaction.prepare { $0 === fixture.first ? .discard : .cancel }
    XCTAssertFalse(prepared)
    fixture.first.requestClose()
    XCTAssertFalse(fixture.first.isClosed)
    fixture.workspace.closeCoordinator.end(transaction)
    XCTAssertTrue(fixture.first.tab.hasUnsavedEdits)
    XCTAssertTrue(fixture.second.tab.hasUnsavedEdits)
    XCTAssertEqual(fixture.first.tab.displayMode, .edit)
    try await assertSource(fixture.first, "Unsaved first")
    try await waitForJavaScript(
      fixture.first.tab.webView, "!document.getElementById('raw-source').readOnly")
  }

  func testSaveFailureDoesNotApplyAnEarlierDiscardDecision() async throws {
    let fixture = try Fixture()
    defer { fixture.dispose() }
    try await edit(fixture.first, source: "Unsaved first")
    try await edit(fixture.second, source: "Unsaved second")
    try "External write".write(to: fixture.second.fileURL, atomically: true, encoding: .utf8)
    let transaction = try XCTUnwrap(
      fixture.workspace.closeCoordinator.begin(documents: fixture.workspace.controllers))
    let prepared = await transaction.prepare { $0 === fixture.first ? .discard : .save }
    XCTAssertFalse(prepared)
    fixture.workspace.closeCoordinator.end(transaction)
    XCTAssertTrue(fixture.first.tab.hasUnsavedEdits)
    XCTAssertTrue(fixture.second.tab.hasUnsavedEdits)
    try await assertSource(fixture.first, "Unsaved first")
    XCTAssertEqual(
      try String(contentsOf: fixture.second.fileURL, encoding: .utf8), "External write")
  }

  func testDiscardsWaitForTheHostsFinalApproval() async throws {
    let fixture = try Fixture()
    defer { fixture.dispose() }
    try await edit(fixture.first, source: "Unsaved first")
    let coordinator = fixture.workspace.closeCoordinator
    let transaction = try XCTUnwrap(coordinator.begin(documents: fixture.workspace.controllers))
    let prepared = await transaction.prepare { _ in .discard }
    XCTAssertTrue(prepared)
    XCTAssertTrue(fixture.first.tab.hasUnsavedEdits)
    coordinator.end(transaction)  // The host canceled its final check.
    try await assertSource(fixture.first, "Unsaved first")
    let accepted = try XCTUnwrap(coordinator.begin(documents: fixture.workspace.controllers))
    let nextPrepared = await accepted.prepare { _ in .discard }
    XCTAssertTrue(nextPrepared)
    accepted.commitDiscards()
    coordinator.end(accepted)
    XCTAssertFalse(fixture.first.tab.hasUnsavedEdits)
    XCTAssertEqual(fixture.first.tab.displayMode, .preview)
  }

  func testCaptureFailureAbortsBeforePromptingAndResumesTheEditor() async throws {
    let fixture = try Fixture()
    defer { fixture.dispose() }
    try await edit(fixture.first, source: "Unsaved first")
    _ = try await fixture.first.tab.webView.evaluateJavaScript(
      "window.captureEditorSource = () => null; true")
    let transaction = try XCTUnwrap(
      fixture.workspace.closeCoordinator.begin(documents: fixture.workspace.controllers))
    var prompted = false
    let prepared = await transaction.prepare { _ in
      prompted = true
      return .discard
    }
    XCTAssertFalse(prepared)
    XCTAssertFalse(prompted)
    fixture.workspace.closeCoordinator.end(transaction)
    XCTAssertTrue(fixture.first.tab.hasUnsavedEdits)
    try await waitForJavaScript(
      fixture.first.tab.webView, "!document.getElementById('raw-source').readOnly")
  }

  func testRenameCollisionPreservesBothEditorsUntilExplicitRetry() async throws {
    let fixture = try Fixture()
    defer { fixture.dispose() }
    let review = try await fixture.workspace.openReview(fixture.git.root, focus: false)
    _ = try fixture.workspace.attachDraft(
      fixture.first.fileURL, to: review, role: .body, focus: false)
    _ = try fixture.workspace.attachDraft(
      fixture.second.fileURL, to: review, role: .draft, focus: false)
    review.select(fixture.first)
    let original = fixture.first.fileURL
    let destination = fixture.second.fileURL
    try await edit(fixture.first, source: "First buffer")
    try await edit(fixture.second, source: "Second buffer")
    XCTAssertEqual(rename(original.path, destination.path), 0)
    try await waitUntil { fixture.first.tab.identityConflict != nil }
    XCTAssertEqual(fixture.first.fileURL, original)
    XCTAssertEqual(Set(fixture.workspace.controllers.map(\.fileURL)).count, 2)
    try await assertSource(fixture.first, "First buffer")
    try await assertSource(fixture.second, "Second buffer")
    XCTAssertEqual(review.session().drafts.first?.path, original.path)
    XCTAssertFalse(fixture.workspace.canAutoClose(tabID: fixture.first.tab.id))
    fixture.first.tab.retryFileMove()
    XCTAssertEqual(fixture.first.fileURL, original)

    fixture.second.tab.discardEdits()
    fixture.second.requestClose()
    XCTAssertTrue(fixture.second.isClosed)
    fixture.first.tab.retryFileMove()
    XCTAssertEqual(fixture.first.fileURL, destination)
    XCTAssertNil(fixture.first.tab.identityConflict)
    XCTAssertTrue(fixture.first.tab.editConflict)
    try await assertSource(fixture.first, "First buffer")
    XCTAssertEqual(review.session().selectedDraftPath, destination.path)
    XCTAssertEqual(review.session().drafts.first?.path, destination.path)
    XCTAssertEqual(fixture.workspace.controllers.count, 1)
  }

  func testRenameRetryRejectsAReplacedDestination() async throws {
    let fixture = try Fixture()
    defer { fixture.dispose() }
    let original = fixture.first.fileURL
    let destination = fixture.second.fileURL
    XCTAssertEqual(rename(original.path, destination.path), 0)
    try await waitUntil { fixture.first.tab.identityConflict != nil }
    fixture.second.requestClose()
    try "Replacement".write(to: destination, atomically: true, encoding: .utf8)
    fixture.first.tab.retryFileMove()
    XCTAssertEqual(fixture.first.fileURL, original)
    XCTAssertEqual(fixture.first.tab.identityConflict?.contains("not reassociated"), true)
  }

  private func assertSource(
    _ document: DocumentController, _ expected: String, file: StaticString = #filePath,
    line: UInt = #line
  ) async throws {
    let actual =
      try await document.tab.webView.evaluateJavaScript(
        "document.getElementById('raw-source').value") as? String
    XCTAssertEqual(actual, expected, file: file, line: line)
  }

  private func edit(_ document: DocumentController, source: String) async throws {
    let webView = document.tab.webView
    try await waitForJavaScript(webView, "typeof window.renderSource === 'function'")
    document.tab.setDisplayMode(.edit)
    try await waitForJavaScript(webView, "!document.getElementById('raw-source').readOnly")
    let encoded = String(decoding: try JSONEncoder().encode(source), as: UTF8.self)
    _ = try await webView.evaluateJavaScript(
      "document.getElementById('raw-source').value = \(encoded); document.getElementById('raw-source').dispatchEvent(new Event('input', {bubbles:true}))"
    )
    try await waitUntil { document.tab.hasUnsavedEdits }
  }

  private func waitUntil(_ condition: () -> Bool) async throws {
    for _ in 0..<200 {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(25))
    }
    throw GitReviewError(message: "Lifecycle state timeout")
  }

  private func waitForJavaScript(_ webView: WKWebView, _ source: String) async throws {
    for _ in 0..<200 {
      if (try? await webView.evaluateJavaScript(source)) as? Bool == true { return }
      try await Task.sleep(for: .milliseconds(25))
    }
    throw GitReviewError(message: "Lifecycle JavaScript timeout")
  }

  @MainActor
  private struct Fixture {
    let git: GitReviewFixture
    let workspace: WorkspaceController
    let first: DocumentController
    let second: DocumentController

    init() throws {
      git = try GitReviewFixture()
      try git.write("first.md", "First saved")
      try git.write("second.md", "Second saved")
      try git.commit("base")
      workspace = WorkspaceController(
        suppressWindowPresentation: true,
        reviewStore: ReviewMetadataStore(
          directory: git.root.appendingPathComponent(".git/review-state")))
      first = workspace.open(git.root.appendingPathComponent("first.md"), focus: false)
      second = workspace.open(git.root.appendingPathComponent("second.md"), focus: false)
    }

    func dispose() {
      if let transaction = workspace.closeCoordinator.active {
        workspace.closeCoordinator.end(transaction)
      }
      for review in workspace.orderedReviews { review.finishClosing() }
      for document in Array(workspace.controllers) { document.finishClosing() }
      git.remove()
    }
  }
}
