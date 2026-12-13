import Foundation
import XCTest

@testable import GalleyProof

@MainActor
final class DocumentPresentationTests: XCTestCase {
  func testPostingToneDistinguishesUnpostedFromUnverifiedOrStale() {
    XCTAssertEqual(DraftPostingState.unposted.postingTone, .pendingPublication)
    XCTAssertEqual(DraftPostingState.checking.postingTone, .progress)
    XCTAssertEqual(DraftPostingState.upToDate.postingTone, .positive)
    XCTAssertEqual(DraftPostingState.unableToVerify.postingTone, .attention)
    XCTAssertEqual(DraftPostingState.stale.postingTone, .attention)
  }

  func testVisibleModesDoNotChangePersistedValues() throws {
    XCTAssertEqual(DocumentDisplayMode.raw.rawValue, "Raw")
    XCTAssertEqual(DocumentDisplayMode.edit.rawValue, "Edit")
    XCTAssertEqual(DocumentDisplayMode(rawValue: "Raw"), .raw)
    XCTAssertEqual(
      DocumentDisplayMode.readOnlyModes.map(\.title), ["Preview", "Saved source", "Changes"])
    XCTAssertEqual(DocumentDisplayMode.edit.title, "Editing source")

    let fixture = try PresentationFixture()
    defer { fixture.close() }
    for mode in DocumentDisplayMode.readOnlyModes {
      fixture.tab.setDisplayMode(mode)
      XCTAssertEqual(fixture.tab.selectedReadOnlyMode, mode)
      XCTAssertEqual(fixture.tab.editActionTitle, "Edit source")
      XCTAssertNil(fixture.tab.editActionDisabledReason)
    }
    fixture.tab.setDisplayMode(.edit)
    XCTAssertNil(fixture.tab.selectedReadOnlyMode)
    XCTAssertFalse(fixture.tab.showsEditAction)
    XCTAssertEqual(fixture.tab.documentPresentationTitle, "Editing source")
    XCTAssertEqual(fixture.tab.documentPresentationTone, .neutral)
    XCTAssertTrue(fixture.tab.showsEditorActions)
    XCTAssertEqual(fixture.tab.saveFileDisabledReason, "No unsaved edits to save.")
    XCTAssertTrue(
      fixture.tab.documentPresentationDetail.contains("does not send feedback or post to GitHub"))
  }

  func testPiActivityAndCloseReasonsRemainVisibleInEveryReadOnlyMode() throws {
    let fixture = try PresentationFixture()
    defer { fixture.close() }
    let tab = fixture.tab
    tab.beginSessionActivity()
    for mode in DocumentDisplayMode.readOnlyModes {
      tab.setDisplayMode(mode)
      XCTAssertFalse(tab.canBeginEditing)
      XCTAssertTrue(try XCTUnwrap(tab.sourceEditingUnavailableReason).contains("Pi is working"))
      XCTAssertEqual(tab.editActionDisabledReason, tab.sourceEditingUnavailableReason)
      XCTAssertEqual(tab.editActionHelp, tab.editActionDisabledReason)
    }
    tab.settleSessionActivity()
    XCTAssertNil(tab.sourceEditingUnavailableReason)
    tab.setTerminationPending(true)
    XCTAssertNotNil(tab.documentActionDisabledReason)
    XCTAssertEqual(tab.editActionDisabledReason, tab.documentActionDisabledReason)
    XCTAssertEqual(tab.saveFileDisabledReason, tab.documentActionDisabledReason)
    tab.setTerminationPending(false)
    XCTAssertNil(tab.editActionDisabledReason)
  }

  func testPendingReadAndEncodingReasonsDoNotDependOnSelectedView() throws {
    let fixture = try PresentationFixture(filename: "notes.md")
    defer { fixture.close() }
    let tab = fixture.tab
    tab.managedPresentation = true
    try fixture.write("Latest title\n\nSaved update")
    tab.forceRefresh()
    XCTAssertTrue(tab.hasPendingPresentation)
    tab.beginSessionActivity()
    for mode in DocumentDisplayMode.readOnlyModes {
      tab.setDisplayMode(mode)
      let reason = try XCTUnwrap(tab.sourceEditingUnavailableReason)
      XCTAssertTrue(reason.contains("Show latest"))
      XCTAssertTrue(reason.contains("Pi is working"))
      XCTAssertFalse(tab.canBeginEditing)
    }
    tab.settleSessionActivity()
    tab.revealPendingPresentation()
    XCTAssertNil(tab.sourceEditingUnavailableReason)

    try FileManager.default.removeItem(at: fixture.url)
    tab.forceRefresh()
    for mode in DocumentDisplayMode.readOnlyModes {
      tab.setDisplayMode(mode)
      XCTAssertTrue(
        try XCTUnwrap(tab.sourceEditingUnavailableReason).contains("saved file can be read"))
      XCTAssertNotNil(tab.readError)
    }
    for data in [Data([0xff, 0xfe]), Data("Mixed\r\nline\nendings".utf8)] {
      try data.write(to: fixture.url)
      tab.forceRefresh()
      tab.revealPendingPresentation()
      XCTAssertNil(tab.readError)
      for mode in DocumentDisplayMode.readOnlyModes {
        tab.setDisplayMode(mode)
        XCTAssertFalse(tab.canBeginEditing)
        XCTAssertEqual(
          tab.sourceEditingUnavailableReason,
          "Editing requires UTF-8 text with consistent line endings.")
      }
    }
    try fixture.write("Restored\n\nUTF-8")
    tab.forceRefresh()
    XCTAssertTrue(try XCTUnwrap(tab.sourceEditingUnavailableReason).contains("Show latest"))
    tab.revealPendingPresentation()
    XCTAssertNil(tab.sourceEditingUnavailableReason)
  }

  func testLiveCaptureKeepsUnsavedPreviewSeparateFromSavedSourceAndHistory() async throws {
    let fixture = try PresentationFixture()
    defer { fixture.close() }
    let tab = fixture.tab
    try fixture.write("Saved title\n\nSaved second body")
    tab.forceRefresh()
    let versions = tab.versions.map(\.id)
    let webView = tab.webView
    let container = tab.findContainer
    tab.setPostingStatus(.checking)
    XCTAssertNotNil(tab.visiblePostingStatus)
    try await enterEditor(tab)
    // No input message: leaving the editor must capture the authoritative live value.
    try await setUnreportedSource("Private title\n\nPrivate body", in: tab)
    XCTAssertFalse(tab.hasUnsavedEdits)
    tab.setDisplayMode(.preview)
    try await waitUntil { tab.displayMode == .preview && !tab.isTransitioning }
    XCTAssertTrue(tab.hasUnsavedEdits)
    XCTAssertEqual(tab.documentPresentationTitle, "Unsaved preview")
    XCTAssertEqual(tab.documentPresentationTone, .attention)
    XCTAssertEqual(tab.editActionTitle, "Resume editing")
    XCTAssertNil(tab.visiblePostingStatus)
    XCTAssertNil(tab.saveFileDisabledReason)
    XCTAssertEqual(tab.label, "Saved title")
    try await waitFor(
      tab, "document.getElementById('content').textContent.includes('Private body')")
    let preview =
      try await tab.webView.evaluateJavaScript("document.getElementById('content').textContent")
      as? String
    XCTAssertFalse(try XCTUnwrap(preview).contains("Private title"))

    tab.setDisplayMode(.raw)
    try await waitFor(
      tab, "document.getElementById('raw-source').value === 'Saved title\\n\\nSaved second body'")
    XCTAssertEqual(tab.documentPresentationTitle, "Saved source")
    XCTAssertEqual(tab.documentPresentationTone, .neutral)
    XCTAssertTrue(tab.documentPresentationDetail.contains("unsaved edits remain in the editor"))
    tab.setDisplayMode(.changes)
    XCTAssertEqual(tab.selectedDiffDescription, "Version 1 → 2")
    XCTAssertTrue(tab.documentPresentationDetail.contains("unsaved editor text is not included"))
    try await waitFor(
      tab, "document.getElementById('diff-body').textContent.includes('Saved second body')")
    let diff =
      try await tab.webView.evaluateJavaScript("document.getElementById('diff-body').textContent")
      as? String
    XCTAssertFalse(try XCTUnwrap(diff).contains("Private body"))
    XCTAssertEqual(tab.versions.map(\.id), versions)

    tab.beginSessionActivity()
    XCTAssertTrue(tab.canBeginEditing)
    XCTAssertNil(tab.editActionDisabledReason)
    tab.setDisplayMode(.edit)
    try await waitFor(
      tab,
      "document.getElementById('raw-source').value === 'Private title\\n\\nPrivate body' && !document.getElementById('raw-source').readOnly"
    )
    XCTAssertFalse(tab.showsEditAction)
    XCTAssertNil(tab.selectedReadOnlyMode)
    XCTAssertTrue(tab.webView === webView)
    XCTAssertTrue(tab.findContainer === container)
    XCTAssertEqual(
      try String(contentsOf: fixture.url, encoding: .utf8), "Saved title\n\nSaved second body")
  }

  func testLiveDraftUpdateKeepsTheEditorAndPostingSeparate() async throws {
    let fixture = try PresentationFixture()
    defer { fixture.close() }
    let tab = fixture.tab
    tab.managedPresentation = true
    tab.setPostingStatus(.checking)
    try await enterEditor(tab)
    try await setUnreportedSource("Private title\n\nKeep these edits", in: tab)
    _ = try await tab.liveDirtyState()
    try fixture.write("External title\n\nExternal body")
    tab.forceRefresh()
    XCTAssertFalse(tab.hasPendingPresentation)
    XCTAssertTrue(tab.editConflict)
    XCTAssertNil(tab.visiblePostingStatus)
    XCTAssertTrue(try XCTUnwrap(tab.saveFileDisabledReason).contains("changed or moved"))
    XCTAssertNil(tab.documentActionDisabledReason)  // Saved source remains available.
    tab.setDisplayMode(.raw)
    try await waitUntil { tab.displayMode == .raw && !tab.isTransitioning }
    try await waitFor(tab, "document.getElementById('raw-source').value.includes('External body')")
    XCTAssertTrue(tab.hasUnsavedEdits)
    XCTAssertTrue(tab.editConflict)
    XCTAssertEqual(tab.editActionTitle, "Resume editing")
    XCTAssertNil(tab.visiblePostingStatus)
    tab.setDisplayMode(.edit)
    try await waitFor(
      tab, "document.getElementById('raw-source').value.includes('Keep these edits')")
    let saved = await tab.saveEdits()
    XCTAssertFalse(saved)
    XCTAssertNotNil(tab.editError)
    XCTAssertNotNil(tab.saveFileDisabledReason)
    tab.discardEdits()
    XCTAssertFalse(tab.hasUnsavedEdits)
    XCTAssertFalse(tab.editConflict)
    XCTAssertNotNil(tab.visiblePostingStatus)
    XCTAssertEqual(
      try String(contentsOf: fixture.url, encoding: .utf8), "External title\n\nExternal body")
  }

  func testCleanOpenEditorCanViewSavedWhileNewEditingIsPaused() async throws {
    let fixture = try PresentationFixture()
    defer { fixture.close() }
    let tab = fixture.tab
    try await enterEditor(tab)
    tab.beginSessionActivity()
    XCTAssertNotNil(tab.sourceEditingUnavailableReason)
    XCTAssertNil(tab.documentActionDisabledReason)
    XCTAssertFalse(tab.showsEditAction)
    try await waitFor(tab, "document.getElementById('raw-source').readOnly")
    tab.setDisplayMode(.raw)
    try await waitUntil { tab.displayMode == .raw && !tab.isTransitioning }
    XCTAssertNotNil(tab.editActionDisabledReason)
    tab.settleSessionActivity()
    XCTAssertNil(tab.editActionDisabledReason)
  }

  func testBodyTitleExplanationAndWorkingDiffDescribeTheExistingContentSemantics() throws {
    let fixture = try PresentationFixture()
    defer { fixture.close() }
    XCTAssertNotNil(fixture.tab.bodyTitleExplanation)
    let ordinaryURL = fixture.directory.appendingPathComponent("notes.md")
    try "# Notes".write(to: ordinaryURL, atomically: true, encoding: .utf8)
    let ordinary = DocumentTab(fileURL: ordinaryURL)
    defer { ordinary.prepareForClose() }
    XCTAssertNil(ordinary.bodyTitleExplanation)
    fixture.tab.beginSessionActivity()
    fixture.tab.setDisplayMode(.changes)
    XCTAssertTrue(fixture.tab.isShowingWorkingDiff)
    XCTAssertTrue(
      fixture.tab.documentPresentationDetail.contains("saved-file snapshot from Pi activity"))
    XCTAssertTrue(fixture.tab.documentPresentationDetail.contains("not your editor buffer"))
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
    XCTFail("Document state timed out")
    throw DocumentEditError.unavailable
  }

  private func waitFor(_ tab: DocumentTab, _ script: String) async throws {
    for _ in 0..<200 {
      if (try? await tab.webView.evaluateJavaScript(script)) as? Bool == true { return }
      try await Task.sleep(for: .milliseconds(25))
    }
    XCTFail("WebKit condition timed out: \(script)")
    throw DocumentEditError.unavailable
  }
}

@MainActor
private struct PresentationFixture {
  let directory: URL
  let url: URL
  let tab: DocumentTab

  init(filename: String = "owner--repo--issue-1--body.md") throws {
    directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "document-presentation-\(UUID())")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    url = directory.appendingPathComponent(filename)
    try "Saved title\n\nSaved body".write(to: url, atomically: true, encoding: .utf8)
    tab = DocumentTab(fileURL: url)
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
