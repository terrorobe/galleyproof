import AppKit
import Foundation
import WebKit
import XCTest

@testable import GalleyProof

@MainActor
final class RepositoryReviewButtonTests: XCTestCase {
  func testEffectiveModeAndCapabilitiesFollowLoadedSelection() async throws {
    let git = try fixture()
    defer { git.remove() }
    let view = try TreeViewFixture(root: git.root, includeControls: true)
    defer { view.close() }
    let model = view.model
    XCTAssertFalse(model.canChangeDisplayMode)
    XCTAssertFalse(model.canNavigateChanges)
    XCTAssertFalse(model.canFind)
    model.mode = "unified"
    model.refresh()
    try await waitUntil { !model.isLoading && model.location != nil }
    try await waitForJavaScript(
      model.webView,
      "document.querySelector('diffs-container')?.shadowRoot?.querySelector('pre[data-diff-type=single]') != null"
    )
    XCTAssertEqual(model.effectiveDisplayMode, "unified")
    XCTAssertTrue(model.canChangeDisplayMode)
    XCTAssertTrue(model.canNavigateChanges)

    model.showAllFiles = true
    model.selectFile("context.txt")
    XCTAssertFalse(model.canChangeDisplayMode)
    XCTAssertFalse(model.canNavigateChanges)
    try await waitUntil { !model.isLoadingFile }
    try await waitForJavaScript(
      model.webView,
      "document.querySelector('diffs-container')?.shadowRoot?.querySelector('pre[data-file]')?.textContent.includes('unchanged context') === true"
    )
    XCTAssertEqual(model.effectiveDisplayMode, "new")
    XCTAssertEqual(model.mode, "unified")
    XCTAssertFalse(model.canChangeDisplayMode)
    XCTAssertFalse(model.canNavigateChanges)
    model.nextChange()
    XCTAssertNil(model.selectedRange)

    model.selectFile("a.txt")
    try await waitUntil { !model.isLoadingFile }
    try await waitForJavaScript(
      model.webView,
      "document.querySelector('diffs-container')?.shadowRoot?.querySelector('pre[data-diff-type=single]') != null"
    )
    XCTAssertEqual(model.mode, "unified")
    XCTAssertEqual(model.effectiveDisplayMode, "unified")
    XCTAssertTrue(model.canNavigateChanges)
    model.refresh()
    XCTAssertFalse(model.canChangeDisplayMode)
    XCTAssertFalse(model.canNavigateChanges)
    try await waitUntil { !model.isLoading }
    model.mode = "old"
    XCTAssertFalse(model.canNavigateChanges)
    model.mode = "new"
    XCTAssertFalse(model.canNavigateChanges)
    XCTAssertTrue(model.canChangeDisplayMode)
    XCTAssertNil(model.error)
  }

  func testPrimaryAnnotationUsesSelectionOtherwiseFileAndKeepsRangeGuards() async throws {
    let git = try fixture()
    defer { git.remove() }
    let view = try TreeViewFixture(root: git.root)
    defer { view.close() }
    let model = view.model
    model.refresh()
    try await waitUntil { !model.isLoading && model.location != nil }
    try await waitForJavaScript(model.webView, "window.reviewDiagnostics?.().diffPreparations > 0")
    XCTAssertEqual(model.annotationActionTitle, "Comment on file")
    model.addNote()
    XCTAssertEqual(model.notes.last?.start, 0)
    XCTAssertEqual(model.composingNoteID, model.notes.last?.id)
    try model.endComposing(try XCTUnwrap(model.composingNoteID), captured: "File note")
    // Find highlights its match but never picks the comment target.
    model.findQuery = "new-only"
    model.find()
    try await waitUntil { model.searchResult == "1 matching lines" }
    try await waitForReviewHighlight(model.webView, line: 1, containing: "new-only")
    XCTAssertEqual(model.annotationActionTitle, "Comment on file")

    try await selectReviewLine(model.webView, side: "additions", line: 2)
    try await waitUntil { model.selectedRange?.start == 2 }
    model.find()
    try await waitForReviewHighlight(model.webView, line: 1, containing: "new-only")
    XCTAssertEqual(model.annotationActionTitle, "Comment on selected lines")
    model.addNote()
    XCTAssertEqual(model.notes.last?.side, "additions")
    XCTAssertEqual(model.notes.last?.start, 2)
    XCTAssertEqual(model.notes.last?.end, 2)
    XCTAssertEqual(model.composingNoteID, model.notes.last?.id)
    model.showingRangeEditor = true
    model.rangeSide = "deletions"
    model.rangeStart = "2"
    model.rangeEnd = "3"
    XCTAssertNil(model.rangeValidationError)
    model.addRangeNote()
    try await waitUntil { model.notes.last?.side == "deletions" }
    XCTAssertEqual(model.notes.last?.start, 2)
    XCTAssertEqual(model.notes.last?.end, 3)
    XCTAssertEqual(model.composingNoteID, model.notes.last?.id)
    model.showingRangeEditor = true
    model.selectFile("b.txt")
    try await waitUntil { model.selectedPath == "b.txt" && !model.isLoadingFile }
    XCTAssertNotNil(model.rangeValidationError)
    let notes = model.notes
    model.addRangeNote()
    XCTAssertEqual(model.notes, notes)
    XCTAssertEqual(model.annotationActionTitle, "Comment on file")
    XCTAssertNil(model.composingNoteID)
  }

  func testFindEnablesNewQueriesAndResetsAcrossQueryFileAndModeChanges() async throws {
    let git = try fixture()
    defer { git.remove() }
    let view = try TreeViewFixture(root: git.root)
    defer { view.close() }
    let model = view.model
    model.refresh()
    try await waitUntil { !model.isLoading && model.location != nil }
    try await waitForJavaScript(model.webView, "window.reviewDiagnostics?.().diffPreparations > 0")
    XCTAssertFalse(model.canFind)
    model.find()
    XCTAssertNil(model.searchResult)
    model.mode = "new"
    model.findQuery = "missing"
    XCTAssertTrue(model.canFind)
    model.find()  // The model must wait for the pending display-mode render.
    try await waitUntil { model.searchResult == "0 matching lines" }
    XCTAssertFalse(model.canFind)
    model.findQuery = "needle"
    XCTAssertNil(model.searchResult)
    XCTAssertTrue(model.canFind)
    model.find(backwards: true)
    try await waitUntil { model.searchResult == "2 matching lines" }
    try await waitForReviewHighlight(model.webView, line: 3, containing: "needle new last")
    model.find(backwards: true)
    try await waitForReviewHighlight(model.webView, line: 2, containing: "needle new first")
    model.find()
    try await waitForReviewHighlight(model.webView, line: 3, containing: "needle new last")

    model.mode = "old"
    XCTAssertNil(model.searchResult)
    XCTAssertTrue(model.canFind)
    model.find()
    try await waitUntil { model.searchResult == "2 matching lines" }
    try await waitForReviewHighlight(model.webView, line: 2, containing: "needle old first")
    model.mode = "new"
    model.find()
    try await waitUntil { model.searchResult == "2 matching lines" }
    try await waitForReviewHighlight(model.webView, line: 2, containing: "needle new first")

    model.findQuery = ""
    XCTAssertNil(model.searchResult)
    XCTAssertFalse(model.canFind)
    model.findQuery = "needle"
    model.selectFile("b.txt")
    XCTAssertNil(model.searchResult)
    try await waitUntil { !model.isLoadingFile }
    XCTAssertTrue(model.canFind)
    model.find()
    try await waitUntil { model.searchResult == "0 matching lines" }
    XCTAssertFalse(model.canFind)
    model.selectFile("a.txt")
    try await waitUntil { !model.isLoadingFile }
    XCTAssertNil(model.searchResult)
    XCTAssertTrue(model.canFind)
    model.find()
    try await waitUntil { model.searchResult == "2 matching lines" }
    try await waitForReviewHighlight(model.webView, line: 2, containing: "needle new first")
    XCTAssertNil(model.error)
  }

  func testStaleSearchMessagesCannotReplaceQueryResultsOrSelection() async throws {
    let git = try fixture()
    defer { git.remove() }
    let view = try TreeViewFixture(root: git.root)
    defer { view.close() }
    let model = view.model
    model.mode = "new"
    model.refresh()
    try await waitUntil { !model.isLoading && model.location != nil }
    try await waitForJavaScript(model.webView, "window.reviewDiagnostics?.().diffPreparations > 0")
    _ = try await model.webView.evaluateJavaScript(
      """
      const find = window.reviewFind;
      window.reviewFind = (query, backwards, id, mode, request) => {
        window.buttonSearchRequest = {type:'search', query, id, mode, request};
        find(query, backwards, id, mode, request);
      };
      true
      """)
    model.findQuery = "needle"
    model.find()
    try await waitUntil { model.searchResult == "2 matching lines" }
    let captured = try await model.webView.evaluateJavaScript("window.buttonSearchRequest")
    let request = try XCTUnwrap(captured as? [String: Any])
    for (key, value) in [("id", "stale-content"), ("query", "old query"), ("mode", "old")] {
      var stale = request
      stale[key] = value
      try await postSearch(stale, to: model)
      XCTAssertEqual(model.findQuery, "needle")
      XCTAssertEqual(model.searchResult, "2 matching lines")
      XCTAssertTrue(model.canFind)
    }

    model.findQuery = "new-only"
    try await postSearch(request, to: model)
    XCTAssertNil(model.searchResult)
    XCTAssertEqual(model.findQuery, "new-only")
    model.findQuery = "needle"  // Even returning to the same query must reject its old result.
    try await postSearch(request, to: model)
    XCTAssertNil(model.searchResult)
    XCTAssertTrue(model.canFind)
    for mode in ["old", "new"] {
      model.mode = mode
      try await postSearch(request, to: model)
      XCTAssertNil(model.searchResult)
    }
    for path in ["b.txt", "a.txt"] {
      model.selectFile(path)
      try await waitUntil { !model.isLoadingFile }
      try await postSearch(request, to: model)
      XCTAssertNil(model.searchResult)
    }
    model.find()
    try await waitUntil { model.searchResult == "2 matching lines" }
    try await waitForReviewHighlight(model.webView, line: 2, containing: "needle new first")
    XCTAssertNil(model.selectedRange)
    XCTAssertNil(model.error)
  }

  func testCodeAnnotationExportExcludesEmptyDraftsWithoutTouchingClipboard() async throws {
    let git = try fixture()
    defer { git.remove() }
    let view = try TreeViewFixture(root: git.root)
    defer { view.close() }
    let model = view.model
    XCTAssertFalse(model.canCopyCodeAnnotations)
    XCTAssertEqual(model.codeAnnotationsExportText, "")
    model.refresh()
    try await waitUntil { !model.isLoading && model.location != nil }
    model.addNote()
    model.updateComposedText(try XCTUnwrap(model.composingNoteID), " \t\n")
    // Inspect the exact copy payload; do not write to the user's NSPasteboard.general.
    XCTAssertFalse(model.canCopyCodeAnnotations)
    XCTAssertEqual(model.codeAnnotationsExportText, "")
    // Opening another note closes the blank one, which leaves nothing behind.
    model.addNote()
    XCTAssertEqual(model.notes.count, 1)
    model.updateComposedText(try XCTUnwrap(model.composingNoteID), "Keep the anchor")
    XCTAssertTrue(model.canCopyCodeAnnotations)
    XCTAssertTrue(model.codeAnnotationsExportText.contains("## a.txt (file)"))
    XCTAssertTrue(model.codeAnnotationsExportText.contains("Keep the anchor"))
    XCTAssertFalse(model.codeAnnotationsExportText.contains("Question"))
    model.selectFile("b.txt")
    try await waitUntil { !model.isLoadingFile }
    model.addNote()
    model.updateComposedText(try XCTUnwrap(model.composingNoteID), "Check the other file")
    XCTAssertTrue(model.codeAnnotationsExportText.contains("## a.txt (file)"))
    XCTAssertTrue(model.codeAnnotationsExportText.contains("## b.txt (file)"))
    XCTAssertTrue(model.codeAnnotationsExportText.contains("Check the other file"))
    model.notes[0].body = ""
    model.notes[1].body = "\n"
    XCTAssertFalse(model.canCopyCodeAnnotations)
    XCTAssertEqual(model.codeAnnotationsExportText, "")
  }

  private func fixture() throws -> GitReviewFixture {
    let git = try GitReviewFixture()
    try git.write("a.txt", "old-only\nneedle old first\nneedle old last\n")
    try git.write("b.txt", "other base\n")
    try git.write("context.txt", "unchanged context\n")
    try git.commit("base")
    try git.write("a.txt", "new-only\nneedle new first\nneedle new last\n")
    try git.write("b.txt", "other changed\n")
    return git
  }

  private func postSearch(_ request: [String: Any], to model: RepositoryReviewModel) async throws {
    var payload = request
    payload["matches"] = 0
    var delivered = false
    model.onInteraction = { delivered = true }
    defer { model.onInteraction = nil }
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      model.webView.callAsyncJavaScript(
        """
        window.webkit.messageHandlers.reviewEvent.postMessage(payload);
        window.webkit.messageHandlers.reviewEvent.postMessage({type:'interaction'});
        """, arguments: ["payload": payload], in: nil, in: .page
      ) { result in continuation.resume(with: result.map { _ in () }) }
    }
    try await waitUntil { delivered }
  }

}
