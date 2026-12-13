import WebKit
import XCTest

@testable import GalleyProof

@MainActor
final class ReviewDiffNavigationTests: XCTestCase {
  func testRangeEditorUsesDisplayedSideAndCanRevealTheOtherWithoutSavingThatMode() async throws {
    let git = try fixture()
    defer { git.remove() }
    let view = try TreeViewFixture(root: git.root)
    defer { view.close() }
    let model = view.model
    model.refresh()
    try await waitUntil { model.location != nil && model.canAnnotate }
    model.chooseDisplayMode("old")
    model.showingRangeEditor = true
    XCTAssertEqual(model.rangeSide, "deletions")
    model.rangeSide = "additions"
    model.rangeStart = "2"
    model.rangeEnd = "3"
    model.addRangeNote()
    let id = try XCTUnwrap(model.composingNoteID)
    try await waitForVisibleEditor(id, model: model)
    try await waitForJavaScript(
      model.webView,
      "document.querySelector('diffs-container').shadowRoot.querySelector('pre[data-file]')?.textContent.includes('needle new first') === true"
    )
    XCTAssertEqual(model.effectiveDisplayMode, "new")
    XCTAssertEqual(model.notes.first?.side, "additions")
    XCTAssertEqual(model.notes.first?.start, 2)
    XCTAssertEqual(model.notes.first?.end, 3)
    model.showingRangeEditor = true
    XCTAssertEqual(
      model.rangeSide, "additions", "Use the revealed side, not the saved Old file mode")
    model.showingRangeEditor = false
    model.save()
    let store = ReviewMetadataStore(
      directory: git.root.appendingPathComponent(".git/review-test-state"))
    XCTAssertEqual(try store.load(root: git.root.path).mode, "old")
    _ = try await model.webView.evaluateJavaScript(
      "document.activeElement.value = 'on the new side'; true")
    try await model.finishLiveComposer()
    XCTAssertEqual(model.notes.first?.body, "on the new side")
    model.selectFile("b.txt")
    try await waitUntil { model.location?.file.path == "b.txt" }
    XCTAssertEqual(model.effectiveDisplayMode, "old")
  }

  func testFindVisitsVisualRowsAndCountsShiftedContextOnce() async throws {
    let git = try fixture()
    defer { git.remove() }
    let view = try TreeViewFixture(root: git.root)
    defer { view.close() }
    let model = view.model
    model.refresh()
    try await waitUntil { model.location != nil && model.canAnnotate }
    model.findQuery = "NEEDLE"
    for mode in ["unified", "split"] {
      try await enterFoldedDiff(mode, model: model)
      let changed =
        mode == "unified"
        ? ["old first", "old last", "new first", "new last"]
        : ["old first", "new first", "old last", "new last"]
      let expected = ["header"] + changed + ["in gap", "old tail", "new tail"]
      for label in expected {
        model.find()
        try await waitForVisibleHighlight("needle " + label, model: model)
      }
      try await waitUntil { model.searchResult == "\(expected.count) matching lines" }
      model.find()
      try await waitForVisibleHighlight("needle header", model: model)
      model.find(backwards: true)
      try await waitForVisibleHighlight("needle new tail", model: model)
      XCTAssertNil(model.selectedRange)
      XCTAssertNil(model.error)
    }
  }

  func testFindInAddedAndDeletedFilesSearchesOnlyTheDisplayedContent() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("gone.txt", "marker deleted\n")
    try git.commit("base")
    try git.git(["rm", "gone.txt"])
    try git.write("added.txt", "marker added\n")
    let view = try TreeViewFixture(root: git.root)
    defer { view.close() }
    let model = view.model
    model.refresh()
    try await waitUntil { model.location != nil && model.canAnnotate }
    model.findQuery = "marker"
    for (path, label, present, missing) in [
      ("gone.txt", "marker deleted", "old", "new"), ("added.txt", "marker added", "new", "old"),
    ] {
      model.selectFile(path)
      try await waitUntil { model.location?.file.path == path }
      for mode in ["unified", "split", present] {
        model.chooseDisplayMode(mode)
        try await waitUntil { model.canFind }
        model.find()
        try await waitForVisibleHighlight(label, model: model)
        try await waitUntil { model.searchResult == "1 matching lines" }
      }
      model.chooseDisplayMode(missing)
      model.find()
      try await waitUntil { model.searchResult == "0 matching lines" }
      XCTAssertNil(model.selectedRange)
      XCTAssertNil(model.error)
    }
  }

  func testShowAndStartingARangeNoteRevealHiddenOldLinesAndTheirCards() async throws {
    let git = try fixture()
    defer { git.remove() }
    let view = try TreeViewFixture(root: git.root)
    defer { view.close() }
    let model = view.model
    model.refresh()
    try await waitUntil { model.location != nil && model.canAnnotate }
    let saved = ReviewNote(
      location: try XCTUnwrap(model.location), side: "deletions", start: 299, end: 300,
      body: "Question about the original lines")
    model.notes = [saved]
    for mode in ["unified", "split"] {
      try await enterFoldedDiff(mode, model: model)
      model.showNote(saved.id)
      try await waitForVisible(
        "document.querySelector('[data-note-id=\"\(saved.id)\"]')", model: model)
      try await waitForVisibleHighlight("needle in gap", model: model)
      XCTAssertNil(model.selectedRange)

      // The next note is beyond another hunk, in a different folded region.
      model.showingRangeEditor = true
      model.rangeSide = "deletions"
      model.rangeStart = "610"
      model.rangeEnd = "612"
      model.addRangeNote()
      let id = try XCTUnwrap(model.composingNoteID)
      try await waitForVisibleEditor(id, model: model)
      XCTAssertEqual(model.effectiveDisplayMode, mode)
      _ = try await model.webView.evaluateJavaScript(
        """
        document.activeElement.value = 'undebounced edit';
        document.getElementById('review-code').focus({preventScroll:true});
        true
        """)
      // A routine redraw must not jump to the active editor after the reader scrolls away.
      model.findQuery = "inserted 240"
      model.find()
      try await waitForVisibleHighlight("inserted 240", model: model)
      XCTAssertNil(model.selectedRange)
      let scrollPosition = "document.getElementById('review-code').scrollTop"
      let beforeRedraw = try await model.webView.evaluateJavaScript(scrollPosition) as? Double
      let phase: ReviewFeedbackPhase = mode == "unified" ? .submitted : .received
      model.notePhases = [saved.id: phase]
      try await waitForJavaScript(
        model.webView,
        "document.querySelector('[data-note-id=\"\(saved.id)\"] .review-annotation-state')?.textContent.includes('\(phase.title)') === true"
      )
      let afterRedraw = try await model.webView.evaluateJavaScript(scrollPosition) as? Double
      XCTAssertEqual(try XCTUnwrap(afterRedraw), try XCTUnwrap(beforeRedraw), accuracy: 1)
      // Targeted expansion leaves earlier context folded, including after a redraw.
      try await waitForJavaScript(
        model.webView,
        "!!document.querySelector('diffs-container')?.shadowRoot?.querySelector('[data-unmodified-lines]')"
      )
      try await model.finishLiveComposer()
      XCTAssertEqual(model.notes.last?.body, "undebounced edit")
      XCTAssertEqual(model.notes.last?.end, 612)
      XCTAssertNil(model.error)
    }
  }

  // CRLF, no final newline, paired changes, and an insertion before two distant gaps.
  private func fixture() throws -> GitReviewFixture {
    let git = try GitReviewFixture()
    var old = (1...800).map { "source line \($0)" }
    old[0] = "needle header"
    old[1] = "needle old first"
    old[2] = "needle old last"
    old[299] = "needle in gap"
    old[799] = "needle old tail"
    try git.write("a.txt", old.joined(separator: "\r\n"))
    try git.write("b.txt", "base\n")
    try git.commit("base")
    var new = old
    new[1] = "needle new first"
    new[2] = "needle new last"
    new[499] = "middle change"
    new[799] = "needle new tail"
    // A one-line shift could be masked by Pierre revealing neighboring context as well.
    new.insert(contentsOf: (1...240).map { "inserted \($0)" }, at: 3)
    try git.write("a.txt", new.joined(separator: "\r\n"))
    try git.write("b.txt", "working\n")
    return git
  }

  private func enterFoldedDiff(_ mode: String, model: RepositoryReviewModel) async throws {
    // Leave the diff entirely so the preceding pass's hunk expansions cannot hide a failure.
    let shadow = "document.querySelector('diffs-container')?.shadowRoot"
    model.chooseDisplayMode("old")
    try await waitForJavaScript(model.webView, "!!\(shadow)?.querySelector('pre[data-file]')")
    model.chooseDisplayMode(mode)
    try await waitForJavaScript(
      model.webView,
      """
      !!\(shadow)?.querySelector('pre[data-diff-type=\(mode == "split" ? "split" : "single")]') &&
      !\(shadow).textContent.includes('needle in gap')
      """)
  }

  private func waitForVisibleEditor(_ id: String, model: RepositoryReviewModel) async throws {
    let field = "document.querySelector('.review-composer[data-note-id=\"\(id)\"] textarea')"
    try await waitForVisible(field, model: model)
    try await waitForJavaScript(model.webView, "document.activeElement === \(field)")
    try await waitUntil { model.composerFocused }
  }

  private func waitForVisibleHighlight(_ text: String, model: RepositoryReviewModel) async throws {
    let literal = String(decoding: try JSONEncoder().encode(text), as: UTF8.self)
    try await waitForVisible(
      """
      Array.from(document.querySelector('diffs-container')?.shadowRoot?.querySelectorAll('[data-content] [data-line][data-selected-line]') ?? [])
        .find(node => node.textContent.includes(\(literal)))
      """, model: model)
  }

  private func waitForVisible(_ expression: String, model: RepositoryReviewModel) async throws {
    try await waitForJavaScript(
      model.webView,
      """
      (() => {
        const box = (\(expression))?.getBoundingClientRect();
        const viewport = document.getElementById('review-code').getBoundingClientRect();
        return !!box && box.width > 0 && box.height > 0 && box.top < viewport.bottom && box.bottom > viewport.top;
      })()
      """)
  }
}
