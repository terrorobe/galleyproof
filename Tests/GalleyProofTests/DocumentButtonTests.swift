import Combine
import Foundation
import SwiftUI
import XCTest

@testable import GalleyProof

@MainActor
final class DocumentButtonTests: XCTestCase {
  func testCleanEditorDisablesSaveAndDiscardWithoutAnExtraStatusExplanation() async throws {
    let fixture = try DocumentButtonFixture()
    defer { fixture.close() }
    let tab = fixture.tab
    for mode in DocumentDisplayMode.readOnlyModes {
      tab.setDisplayMode(mode)
      XCTAssertEqual(tab.selectedReadOnlyMode, mode)
      XCTAssertTrue(tab.showsEditAction)
      XCTAssertEqual(tab.editActionTitle, "Edit source")
      XCTAssertFalse(tab.showsEditorActions)
    }

    try await enterEditor(tab)
    XCTAssertNil(tab.selectedReadOnlyMode)
    XCTAssertFalse(tab.showsEditAction)
    XCTAssertTrue(tab.showsEditorActions)
    XCTAssertEqual(tab.documentPresentationTitle, "Editing source")
    XCTAssertEqual(tab.discardEditsDisabledReason, "No unsaved edits to discard.")
    XCTAssertEqual(tab.saveFileDisabledReason, "No unsaved edits to save.")
    XCTAssertNil(tab.saveFileBlockedReason)

    tab.beginSessionActivity()
    XCTAssertNotNil(tab.editActionDisabledReason)
    XCTAssertEqual(tab.editActionHelp, tab.sourceEditingUnavailableReason)
    XCTAssertNil(tab.documentActionDisabledReason)
    tab.setDisplayMode(.raw)
    try await waitUntil { tab.displayMode == .raw && !tab.isTransitioning }
    XCTAssertTrue(tab.showsEditAction)
    XCTAssertNotNil(tab.editActionDisabledReason)
    XCTAssertEqual(tab.discardEditsDisabledReason, "No unsaved edits to discard.")
    tab.settleSessionActivity()
    XCTAssertNil(tab.editActionDisabledReason)
  }

  func testSavedSourceCapturesTheBufferAndKeepsAnExplicitResumeAction() async throws {
    let fixture = try DocumentButtonFixture()
    defer { fixture.close() }
    let tab = fixture.tab
    let versions = tab.versions.map(\.id)
    let savedRevision = tab.currentSavedRevision
    tab.setPostingStatus(.checking)
    try await enterEditor(tab)
    try await setUnreportedSource("Private title\n\nPrivate body", in: tab)
    XCTAssertFalse(tab.hasUnsavedEdits)

    tab.setDisplayMode(.raw)
    XCTAssertTrue(tab.isTransitioning)
    XCTAssertNotNil(tab.documentActionDisabledReason)
    XCTAssertEqual(tab.discardEditsDisabledReason, tab.documentActionDisabledReason)
    XCTAssertEqual(tab.saveFileBlockedReason, tab.documentActionDisabledReason)
    XCTAssertEqual(tab.saveFileDisabledReason, tab.documentActionDisabledReason)
    tab.setDisplayMode(.changes)  // A second action cannot overtake live capture.
    try await waitUntil { tab.displayMode == .raw && !tab.isTransitioning }
    XCTAssertEqual(tab.selectedReadOnlyMode, .raw)
    XCTAssertTrue(tab.showsEditAction)
    XCTAssertEqual(tab.editActionTitle, "Resume editing")
    XCTAssertTrue(tab.hasUnsavedEdits)
    XCTAssertNil(tab.discardEditsDisabledReason)
    XCTAssertNil(tab.saveFileDisabledReason)
    XCTAssertNil(tab.visiblePostingStatus)
    try await waitFor(
      tab, "document.getElementById('raw-source').value === 'Saved title\\n\\nSaved body'")

    tab.setDisplayMode(.preview)
    XCTAssertEqual(tab.documentPresentationTitle, "Unsaved preview")
    XCTAssertTrue(tab.documentPresentationDetail.contains("not the saved file"))
    XCTAssertNotNil(tab.bodyTitleExplanation)
    tab.beginSessionActivity()
    XCTAssertNil(tab.editActionDisabledReason)
    XCTAssertNil(tab.discardEditsDisabledReason)
    XCTAssertNil(tab.saveFileDisabledReason)
    tab.setDisplayMode(.edit)
    try await waitFor(
      tab,
      "document.getElementById('raw-source').value === 'Private title\\n\\nPrivate body' && !document.getElementById('raw-source').readOnly"
    )
    XCTAssertFalse(tab.showsEditAction)
    XCTAssertNil(tab.selectedReadOnlyMode)
    XCTAssertEqual(tab.versions.map(\.id), versions)
    XCTAssertEqual(tab.currentSavedRevision, savedRevision)
  }

  func testCleanConflictAndReadErrorStillAllowDiscardRecovery() async throws {
    let fixture = try DocumentButtonFixture()
    defer { fixture.close() }
    let tab = fixture.tab
    try await enterEditor(tab)
    try fixture.write("External title\n\nExternal body")
    tab.forceRefresh()
    XCTAssertFalse(tab.hasUnsavedEdits)
    XCTAssertTrue(tab.editConflict)
    XCTAssertNil(tab.discardEditsDisabledReason)
    XCTAssertTrue(try XCTUnwrap(tab.saveFileBlockedReason).contains("changed or moved"))
    XCTAssertEqual(tab.saveFileDisabledReason, tab.saveFileBlockedReason)

    tab.discardEdits()
    XCTAssertFalse(tab.editConflict)
    XCTAssertNotNil(tab.discardEditsDisabledReason)
    XCTAssertNil(tab.saveFileBlockedReason)
    XCTAssertEqual(
      try String(contentsOf: fixture.url, encoding: .utf8), "External title\n\nExternal body")

    try await enterEditor(tab)
    try FileManager.default.removeItem(at: fixture.url)
    tab.forceRefresh()
    XCTAssertNotNil(tab.readError)
    XCTAssertFalse(tab.hasUnsavedEdits)
    XCTAssertNil(tab.discardEditsDisabledReason)
    tab.discardEdits()
    XCTAssertFalse(tab.editConflict)
    XCTAssertNotNil(tab.readError)
    XCTAssertNil(tab.discardEditsDisabledReason)
    try fixture.write("Restored title\n\nRestored body")
    tab.forceRefresh()
    XCTAssertNil(tab.readError)
    XCTAssertNotNil(tab.discardEditsDisabledReason)
  }

  func testCleanCaptureFailureStillAllowsDiscardRecovery() async throws {
    let fixture = try DocumentButtonFixture()
    defer { fixture.close() }
    let tab = fixture.tab
    try await enterEditor(tab)
    _ = try await tab.webView.evaluateJavaScript(
      "window.captureEditorSource = () => null; true")
    tab.setDisplayMode(.raw)
    try await waitUntil { !tab.isTransitioning }
    XCTAssertEqual(tab.displayMode, .edit)
    XCTAssertFalse(tab.hasUnsavedEdits)
    XCTAssertFalse(tab.editConflict)
    XCTAssertNotNil(tab.editError)
    XCTAssertTrue(tab.showsEditorActions)
    XCTAssertNil(tab.discardEditsDisabledReason)
    tab.discardEdits()
    XCTAssertNil(tab.editError)
    XCTAssertNotNil(tab.discardEditsDisabledReason)
  }

  func testSavingAndClosingOverrideCleanOrDirtyActionReasons() async throws {
    let fixture = try DocumentButtonFixture()
    defer { fixture.close() }
    let tab = fixture.tab
    try await enterEditor(tab)
    tab.setTerminationPending(true)
    XCTAssertEqual(
      tab.documentActionDisabledReason, "Finish or cancel closing before using document actions.")
    XCTAssertEqual(tab.discardEditsDisabledReason, tab.documentActionDisabledReason)
    XCTAssertEqual(tab.saveFileBlockedReason, tab.documentActionDisabledReason)
    XCTAssertEqual(tab.saveFileDisabledReason, tab.documentActionDisabledReason)
    tab.setTerminationPending(false)
    try await waitFor(tab, "!document.getElementById('raw-source').readOnly")

    try await setUnreportedSource("Private title\n\nSave this body", in: tab)
    var observedSaving = false
    tab.onHumanEdit = { [weak tab] event in
      guard case .edited = event, let tab else { return }
      observedSaving = true
      XCTAssertTrue(tab.isSaving)
      XCTAssertEqual(tab.documentActionDisabledReason, "Saving the local file…")
      XCTAssertEqual(tab.discardEditsDisabledReason, tab.documentActionDisabledReason)
      XCTAssertEqual(tab.saveFileBlockedReason, tab.documentActionDisabledReason)
      XCTAssertEqual(tab.saveFileDisabledReason, tab.documentActionDisabledReason)
      XCTAssertEqual(tab.editActionDisabledReason, tab.documentActionDisabledReason)
    }
    let saved = await tab.saveEdits()
    XCTAssertTrue(saved)
    XCTAssertTrue(observedSaving)
    XCTAssertFalse(tab.hasUnsavedEdits)
    XCTAssertNil(tab.saveFileBlockedReason)
    XCTAssertNotNil(tab.discardEditsDisabledReason)
    XCTAssertEqual(
      try String(contentsOf: fixture.url, encoding: .utf8), "Private title\n\nSave this body")

    tab.onHumanEdit = nil
    try await setUnreportedSource("Private title\n\nAnother edit", in: tab)
    _ = try await tab.liveDirtyState()
    XCTAssertNil(tab.discardEditsDisabledReason)
    tab.setTerminationPending(true)
    XCTAssertEqual(tab.discardEditsDisabledReason, tab.documentActionDisabledReason)
    XCTAssertEqual(tab.saveFileBlockedReason, tab.documentActionDisabledReason)
    tab.setTerminationPending(false)
    XCTAssertNil(tab.discardEditsDisabledReason)
    XCTAssertNil(tab.saveFileDisabledReason)
  }

  func testCommentVisibilityFollowsThePublishedCallbackWithoutReplacingTheEditor() async throws {
    let fixture = try DocumentButtonFixture()
    defer { fixture.close() }
    let tab = fixture.tab
    let webView = tab.webView
    let container = tab.findContainer
    var visibility: [Bool] = []
    let observation = tab.$onReviewComment.sink { visibility.append($0 != nil) }
    defer { observation.cancel() }
    XCTAssertFalse(tab.showsReviewCommentAction)
    try await enterEditor(tab)
    try await setUnreportedSource("Private title\n\nPrivate body", in: tab)
    _ = try await tab.liveDirtyState()
    _ = try await webView.evaluateJavaScript(
      "window.retainedEditor = document.getElementById('raw-source'); window.retainedEditor.setSelectionRange(3, 9); true"
    )

    let host = NSHostingView(rootView: DocumentView(tab: tab))
    var comments = 0
    tab.onReviewComment = { _ in comments += 1 }
    XCTAssertTrue(tab.showsReviewCommentAction)
    for width in [380.0, 620.0, 1000.0] {
      host.frame = CGRect(x: 0, y: 0, width: width, height: 700)
      host.layoutSubtreeIfNeeded()
      try await Task.sleep(for: .milliseconds(40))
      host.layoutSubtreeIfNeeded()
      XCTAssertNil(host.window)  // No window presentation, focus change, or synthetic OS input.
      XCTAssertNotNil(container.superview)
      XCTAssertGreaterThan(container.bounds.height, 80)
      XCTAssertLessThanOrEqual(container.bounds.width, width)
    }
    tab.onReviewComment?(nil)
    XCTAssertEqual(comments, 1)
    tab.onReviewComment = nil
    host.layoutSubtreeIfNeeded()
    XCTAssertFalse(tab.showsReviewCommentAction)
    XCTAssertEqual(visibility, [false, true, false])
    tab.onReviewComment?(nil)
    XCTAssertEqual(comments, 1)
    XCTAssertTrue(tab.webView === webView)
    XCTAssertTrue(tab.findContainer === container)
    XCTAssertTrue(tab.hasUnsavedEdits)
    XCTAssertEqual(tab.displayMode, .edit)
    let retained = try await webView.evaluateJavaScript(
      "window.retainedEditor === document.getElementById('raw-source') && window.retainedEditor.value === 'Private title\\n\\nPrivate body' && window.retainedEditor.selectionStart === 3 && window.retainedEditor.selectionEnd === 9"
    )
    XCTAssertEqual(retained as? Bool, true)
  }

  private func enterEditor(_ tab: DocumentTab) async throws {
    try await waitFor(tab, "typeof window.renderSource === 'function'")
    tab.setDisplayMode(.edit)
    try await waitFor(tab, "!document.getElementById('raw-source').readOnly")
  }

  private func setUnreportedSource(_ source: String, in tab: DocumentTab) async throws {
    let literal = String(decoding: try JSONEncoder().encode(source), as: UTF8.self)
    _ = try await tab.webView.evaluateJavaScript(
      "document.getElementById('raw-source').value = \(literal)")
  }

  private func waitUntil(_ condition: () -> Bool) async throws {
    for _ in 0..<200 {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(25))
    }
    XCTFail("Document button state timed out")
    throw DocumentEditError.unavailable
  }

  private func waitFor(_ tab: DocumentTab, _ script: String) async throws {
    for _ in 0..<200 {
      if (try? await tab.webView.evaluateJavaScript(script)) as? Bool == true { return }
      try await Task.sleep(for: .milliseconds(25))
    }
    XCTFail("Document button WebKit condition timed out: \(script)")
    throw DocumentEditError.unavailable
  }
}

@MainActor
private struct DocumentButtonFixture {
  let directory: URL
  let url: URL
  let tab: DocumentTab

  init() throws {
    directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "document-buttons-\(UUID())")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    url = directory.appendingPathComponent("owner--repo--issue-1--body.md")
    try "Saved title\n\nSaved body".write(to: url, atomically: true, encoding: .utf8)
    tab = DocumentTab(fileURL: url, metadataResolver: GitHubMetadataResolver(executableURL: nil))
    tab.webView.frame = CGRect(x: 0, y: 0, width: 1000, height: 700)
  }

  func write(_ source: String) throws {
    try source.write(to: url, atomically: true, encoding: .utf8)
  }

  func close() {
    tab.prepareForClose()
    try? FileManager.default.removeItem(at: directory)
  }
}
