import AppKit
import Foundation
import WebKit
import XCTest

@testable import GalleyProof

@MainActor
final class RepositoryReviewNavigationRefinementTests: XCTestCase {
  func testComparisonDraftCancelFailureAndApplyPreserveDisplayedPins() async throws {
    let git = try fixture()
    defer { git.remove() }
    let view = try TreeViewFixture(root: git.root)
    defer { view.close() }
    let model = view.model
    let selection = GitReviewSelection(scope: .custom, base: "HEAD~1", target: "HEAD")
    let comparison = try model.repository.compare(selection)
    let pins = GitReviewEndpoints(old: comparison.oldEndpoint, new: comparison.newEndpoint)
    model.applyComparison(selection, endpoints: pins)
    try await waitUntil { !model.isLoading && model.location != nil }
    let location = try XCTUnwrap(model.location)
    model.addNote()
    model.notes[0].body = "Keep the immutable anchor"
    let notes = model.notes
    try await waitForJavaScript(model.webView, "window.reviewDiagnostics?.().diffPreparations > 0")
    let preparations =
      try await model.webView.evaluateJavaScript(
        "window.reviewDiagnostics().diffPreparations") as? Int

    model.showingComparisonEditor = true
    model.comparisonDraft.base = "not-a-revision"
    XCTAssertEqual(model.selection, selection)
    XCTAssertEqual(model.endpoints, pins)
    XCTAssertFalse(model.isLoading)
    model.cancelComparisonEditor()
    XCTAssertEqual(model.location, location)
    XCTAssertEqual(model.selection, selection)

    model.showingComparisonEditor = true
    XCTAssertEqual(model.comparisonDraft, selection)
    model.comparisonDraft.base = "not-a-revision"
    model.applyComparisonDraft()
    try await waitUntil { !model.isLoading }
    XCTAssertTrue(model.showingComparisonEditor)
    XCTAssertNotNil(model.comparisonEditorError)
    XCTAssertEqual(model.comparisonDraft.base, "not-a-revision")
    XCTAssertEqual(model.selection, selection)
    XCTAssertEqual(model.endpoints, pins)
    XCTAssertEqual(model.location, location)
    XCTAssertEqual(model.notes, notes)
    XCTAssertNil(model.error)
    let afterFailure =
      try await model.webView.evaluateJavaScript(
        "window.reviewDiagnostics().diffPreparations") as? Int
    XCTAssertEqual(afterFailure, preparations)
    let store = ReviewMetadataStore(
      directory: git.root.appendingPathComponent(".git/review-test-state"))
    XCTAssertEqual(try store.load(root: git.root.path).selection, selection)
    XCTAssertEqual(try store.load(root: git.root.path).endpoints, pins)

    model.comparisonDraft = selection
    model.applyComparisonDraft()
    model.cancelComparisonEditor()  // Cancellation must invalidate a preparation already in flight.
    try await Task.sleep(for: .milliseconds(200))
    XCTAssertEqual(model.location, location)
    XCTAssertEqual(model.endpoints, pins)
    XCTAssertFalse(model.isLoading)

    model.showingComparisonEditor = true
    model.applyComparisonDraft()  // Unchanged Apply keeps immutable endpoint pins.
    try await waitUntil { !model.isLoading }
    XCTAssertFalse(model.showingComparisonEditor)
    XCTAssertEqual(model.endpoints, pins)

    let local = GitReviewSelection(
      scope: .branchAndLocal, base: "HEAD~1", sinceDivergence: true, includeUntracked: false)
    model.showingComparisonEditor = true
    model.comparisonDraft = local
    model.comparisonDraftKeepsPins = false
    XCTAssertEqual(model.location, location)
    model.applyComparisonDraft()
    try await waitUntil { !model.isLoading }
    XCTAssertFalse(model.showingComparisonEditor)
    XCTAssertEqual(model.selection, local)
    // Revisions matching a fixed view select its segment.
    XCTAssertEqual(model.comparisonView, .base)
    XCTAssertEqual(model.baseTitle, "vs HEAD~1")
    XCTAssertNil(model.endpoints)
    XCTAssertTrue(model.location?.isProvisional == true)
    XCTAssertFalse(model.comparison?.files.contains(where: { $0.isUntracked }) == true)
    XCTAssertEqual(model.notes, notes)

    try git.commit("later")
    let latest = try git.git(["rev-parse", "HEAD"]).trimmingCharacters(in: .newlines)
    model.applyComparison(selection, endpoints: pins)
    try await waitUntil { !model.isLoading }
    model.showingComparisonEditor = true
    model.comparisonDraftKeepsPins = false
    model.applyComparisonDraft()  // Explicitly re-resolve unchanged revision expressions.
    try await waitUntil { !model.isLoading }
    XCTAssertNil(model.endpoints)
    XCTAssertEqual(model.comparison?.newEndpoint.revision, latest)
    XCTAssertEqual(model.notes, notes)
  }

  func testFailedProgrammaticChoiceAlsoRetainsDisplayedSelection() async throws {
    let git = try fixture()
    defer { git.remove() }
    let view = try TreeViewFixture(root: git.root)
    defer { view.close() }
    let model = view.model
    model.refresh()
    try await waitUntil { !model.isLoading && model.location != nil }
    let selection = model.selection
    let location = model.location
    model.applyComparison(GitReviewSelection(scope: .custom, base: "missing-ref"))
    try await waitUntil { !model.isLoading }
    XCTAssertEqual(model.selection, selection)
    XCTAssertEqual(model.location, location)
    XCTAssertNotNil(model.error)
  }

  func testValidatedRangeAndFileAnnotationsOpenTheInlineEditor() async throws {
    let git = try fixture()
    defer { git.remove() }
    let view = try TreeViewFixture(root: git.root)
    defer { view.close() }
    let model = view.model
    model.refresh()
    try await waitUntil { !model.isLoading && model.location != nil }
    model.editNote("not-a-note")
    XCTAssertNil(model.composingNoteID)
    model.showingRangeEditor = true
    XCTAssertEqual(model.lineCount(side: "additions"), 3)
    XCTAssertEqual(model.lineCount(side: "deletions"), 2)
    for (start, end) in [("0", "1"), ("2", "1"), ("1", "4"), ("one", "2")] {
      model.rangeStart = start
      model.rangeEnd = end
      XCTAssertNotNil(model.rangeValidationError)
      model.addRangeNote()
      XCTAssertTrue(model.notes.isEmpty)
    }
    model.rangeSide = "deletions"
    model.rangeStart = "1"
    model.rangeEnd = "2"
    XCTAssertNil(model.rangeValidationError)
    model.addRangeNote()
    XCTAssertFalse(model.showingRangeEditor)
    XCTAssertEqual(model.notes.first?.side, "deletions")
    XCTAssertEqual(model.notes.first?.start, 1)
    XCTAssertEqual(model.notes.first?.end, 2)
    XCTAssertEqual(model.composingNoteID, model.notes.first?.id)
    model.updateComposedText(try XCTUnwrap(model.notes.first?.id), "Range note")
    model.addNote()
    XCTAssertEqual(model.notes.last?.start, 0)
    XCTAssertEqual(model.composingNoteID, model.notes.last?.id)
    model.updateComposedText(try XCTUnwrap(model.notes.last?.id), "File note")
    // Opening another note closes the previous editor and keeps its text.
    model.addNote()
    XCTAssertEqual(model.composingNoteID, model.notes.last?.id)
    XCTAssertEqual(model.notes.map(\.body).prefix(2), ["Range note", "File note"])

    model.showingRangeEditor = true
    model.selectFile("b.txt")
    try await waitUntil { !model.isLoadingFile }
    XCTAssertNotNil(model.rangeValidationError)
    let before = model.notes
    model.addRangeNote()
    XCTAssertEqual(model.notes, before)
  }

  func testInlineCardsShowLifecycleAndOpenTheInlineEditor() async throws {
    let git = try fixture()
    defer { git.remove() }
    let view = try TreeViewFixture(root: git.root)
    defer { view.close() }
    let model = view.model
    model.refresh()
    try await waitUntil { !model.isLoading && model.location != nil }
    model.showingRangeEditor = true
    model.addRangeNote()
    let noteID = try XCTUnwrap(model.notes.first?.id)
    model.updateComposedText(noteID, "Question <script>not HTML</script>")
    try await waitForJavaScript(
      model.webView, "document.querySelector('.review-composer textarea') != null")
    model.endComposing(noteID)
    var inks: [ReviewFeedbackPhase: String] = [:]
    for phase in [ReviewFeedbackPhase.draft, .submitted, .received, .acknowledged] {
      model.notePhases = [noteID: phase]
      let title = String(data: try JSONEncoder().encode(phase.title), encoding: .utf8)!
      try await waitForJavaScript(
        model.webView,
        "document.querySelector('.review-annotation-state')?.textContent.includes(\(title)) === true"
      )
      let ink = try await model.webView.evaluateJavaScript(
        "getComputedStyle(document.querySelector('.review-annotation-state')).color")
      inks[phase] = try XCTUnwrap(ink as? String)
    }
    XCTAssertEqual(inks[.submitted], inks[.received])
    XCTAssertNotEqual(inks[.draft], inks[.submitted])
    XCTAssertNotEqual(inks[.acknowledged], inks[.submitted])
    XCTAssertNotEqual(inks[.acknowledged], inks[.draft])
    _ = try await model.webView.evaluateJavaScript(
      "document.querySelector('.review-annotation').click(); true")
    try await waitUntil { model.composingNoteID == noteID }
    XCTAssertEqual(model.notes.first?.id, noteID)
    XCTAssertEqual(model.notes.first?.body, "Question <script>not HTML</script>")
    XCTAssertEqual(model.notes.count, 1)
    try await waitForJavaScript(
      model.webView,
      "document.querySelector('.review-annotation script') === null && document.querySelector('.review-composer textarea')?.value === 'Question <script>not HTML</script>'"
    )
    model.endComposing(noteID)
    try await waitForJavaScript(
      model.webView,
      "document.querySelector('.review-annotation[role=button]')?.getAttribute('aria-label').includes('Acknowledged') === true"
    )
    model.addNote()
    try await waitForJavaScript(
      model.webView,
      "!document.querySelector('.review-file-notes').hidden && document.querySelector('.review-file-notes .review-composer textarea') != null"
    )
    XCTAssertEqual(model.composingNoteID, model.notes.last?.id)
    XCTAssertFalse(view.window.isKeyWindow)
  }

  private func fixture() throws -> GitReviewFixture {
    let git = try GitReviewFixture()
    try git.write("a.txt", "base\r\nsecond\r\n")
    try git.write("b.txt", "base\n")
    try git.commit("base")
    try git.write("a.txt", "committed\r\nsecond\r\n")
    try git.commit("change")
    try git.write("a.txt", "local\r\nsecond\r\nthird\r\n")
    try git.write("b.txt", "local\n")
    try git.write("untracked.txt", "untracked\n")
    return git
  }

}
