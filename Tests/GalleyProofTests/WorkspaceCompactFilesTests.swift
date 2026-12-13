import AppKit
import WebKit
import XCTest

@testable import GalleyProof

@MainActor
final class WorkspaceCompactFilesTests: XCTestCase {
  func testSupportedCompactWidthsExposeFilesAndBackWithoutReplacingContent() async throws {
    let git = try fixture()
    defer { git.remove() }
    let active = NSApplication.shared.isActive
    // The outer window stays supported: docked Feedback consumes 380 of 1180 points.
    for (width, feedback, readingWidth) in [(900, false, 900), (1180, true, 800)] {
      let review = try workspace(root: git.root)
      defer { review.finishClosing() }
      let model = try XCTUnwrap(review.model)
      let webView = model.webView
      let primary = try XCTUnwrap(review.tabView.selectedTabViewItem?.view)
      try await resize(review, width: width, feedback: feedback, readingWidth: readingWidth)
      try await waitUntil { !model.isLoading && !model.isLoadingFile && model.location != nil }
      model.mode = "split"
      // Narrow reading shows Split as Unified until Split is chosen explicitly.
      try await waitJS(webView, "return diff?.querySelector('pre[data-diff-type=single]') != null")
      XCTAssertEqual(model.effectiveDisplayMode, "unified")
      try await assertCompactReading(review)
      // Exercise Find and the retained scroll position in both a diff and a full-file view.
      let mode = feedback ? "new" : "split"
      if feedback { model.chooseDisplayMode(mode) }
      let location = model.location
      model.addNote()
      let note = try XCTUnwrap(model.composingNoteID)
      try model.endComposing(note, captured: "Review the changes")
      XCTAssertFalse(model.showingFind)
      model.findFocusToken += 1
      try await waitUntil { model.showingFind }
      model.findQuery = "one changed 200"
      model.find()
      try await waitUntil { model.searchResult == "1 matching lines" }
      try await waitForReviewHighlight(webView, line: 200, containing: "one changed 200")
      try await waitJS(webView, "return code.scrollTop > 1000")
      _ = try await evaluate(
        webView,
        """
        window.compactFilesNodes = [layout, panel, source, code, filter, treeHost];
        window.compactFilesScroll = code.scrollTop;
        return true;
        """)

      try await pressFiles(review)
      try await assertChooser(review)
      model.notePhases = [note: .acknowledged]
      try await waitJS(
        webView,
        "return document.querySelector('.review-annotation-state')?.textContent.includes('Acknowledged') === true"
      )
      _ = try await evaluate(webView, "back.focus(); return true")
      try await waitJS(webView, "return document.activeElement === back")
      _ = try await evaluate(webView, "back.click(); return true")
      try await assertCompactReading(review)
      try await waitJS(
        webView,
        "return document.activeElement === code && Math.abs(code.scrollTop - window.compactFilesScroll) < 1"
      )
      XCTAssertEqual(model.location, location)
      try await waitForReviewHighlight(webView, line: 200, containing: "one changed 200")
      XCTAssertEqual(model.mode, mode)

      try await pressFiles(review)
      try await assertChooser(review)
      try await waitJS(webView, "return row('Sources/Two.swift') != null")
      _ = try await evaluate(webView, "row('Sources/Two.swift').click(); return true")
      try await waitUntil {
        model.selectedPath == "Sources/Two.swift" && !model.isLoadingFile
      }
      try await assertCompactReading(review)
      let fileView = feedback ? "pre[data-file]" : "pre[data-diff-type=single]"
      try await waitJS(
        webView,
        "return diff?.querySelector('\(fileView)')?.textContent.includes('two changed') === true")
      model.chooseDisplayMode("split")
      try await waitJS(webView, "return diff?.querySelector('pre[data-diff-type=split]') != null")
      XCTAssertEqual(model.effectiveDisplayMode, "split")
      try await assertRetainedNodes(webView)
      XCTAssertTrue(model.webView === webView)
      XCTAssertTrue(review.tabView.selectedTabViewItem?.view === primary)
      XCTAssertEqual(model.mode, "split")
      XCTAssertNil(model.error)
      assertSuppressed(review)
    }
    XCTAssertEqual(NSApplication.shared.isActive, active)
  }

  func testReadingWidthBreakpointRetainsDesktopVisibilityWidthFoldsAndFilter() async throws {
    let git = try fixture()
    defer { git.remove() }
    let review = try workspace(root: git.root)
    defer { review.finishClosing() }
    let model = try XCTUnwrap(review.model)
    let webView = model.webView
    try await resize(review, width: 1100, feedback: false, readingWidth: 1100)
    try await waitUntil { !model.isLoading && !model.isLoadingFile && model.location != nil }
    model.mode = "split"
    try await waitJS(webView, "return row('Tests/OneTests.swift') != null")
    _ = try await evaluate(
      webView,
      """
      window.compactFilesNodes = [layout, panel, source, code, filter, treeHost];
      for (let i = 0; i < 4; i++) {
        divider.dispatchEvent(new KeyboardEvent('keydown', {key:'ArrowRight', bubbles:true}));
      }
      row('Tests/').click();
      return true;
      """)
    try await waitJS(
      webView,
      "return panel.getBoundingClientRect().width === 304 && row('Tests/')?.getAttribute('aria-expanded') === 'false'"
    )
    let selected = model.selectedPath
    try await setFilter(webView, "One.swift")

    for desktopOpen in [true, false] {
      if !desktopOpen { try await pressFiles(review) }
      try await assertDesktop(review, open: desktopOpen)
      try await resize(review, width: 900, feedback: false, readingWidth: 900)
      try await assertCompactReading(review)
      try await pressFiles(review)
      try await assertChooser(review)
      // Resizing within compact mode keeps the open chooser, even when Feedback docks.
      try await resize(review, width: 1180, feedback: true, readingWidth: 800)
      try await assertChooser(review)
      try await waitJS(webView, "return filter.value === 'One.swift'")
      try await resize(review, width: 1100, feedback: false, readingWidth: 1100)
      try await assertDesktop(review, open: desktopOpen)

      // Pin the threshold, not only representative small and large widths.
      try await resize(review, width: 999, feedback: false, readingWidth: 999)
      try await assertCompactReading(review)
      try await resize(review, width: 1000, feedback: false, readingWidth: 1000)
      try await assertDesktop(review, open: desktopOpen)
      try await resize(review, width: 1420, feedback: true, readingWidth: 1040)
      try await assertDesktop(review, open: desktopOpen)
      try await resize(review, width: 1100, feedback: false, readingWidth: 1100)
      try await assertDesktop(review, open: desktopOpen)
      try await assertRetainedNodes(webView)
      try await waitJS(webView, "return filter.value === 'One.swift'")
      // Clearing search restores the retained pre-filter fold state.
      try await setFilter(webView, "")
      try await waitJS(
        webView, "return row('Tests/')?.getAttribute('aria-expanded') === 'false'")
      try await setFilter(webView, "One.swift")
      try await waitJS(webView, "return diff?.querySelector('pre[data-diff-type=split]') != null")
      XCTAssertEqual(model.selectedPath, selected)
      XCTAssertEqual(model.mode, "split")
      XCTAssertTrue(model.webView === webView)
      XCTAssertNil(model.error)
    }
    try await pressFiles(review)
    try await assertDesktop(review, open: true)
    assertSuppressed(review)
  }

  private func fixture() throws -> GitReviewFixture {
    let git = try GitReviewFixture()
    try git.write(
      "Sources/One.swift", (1...300).map { "one original \($0)\n" }.joined())
    try git.write("Sources/Two.swift", "two original\n")
    try git.write("Tests/OneTests.swift", "test original\n")
    try git.commit("base")
    try git.write("Sources/One.swift", (1...300).map { "one changed \($0)\n" }.joined())
    try git.write("Sources/Two.swift", "two changed\n")
    try git.write("Tests/OneTests.swift", "test changed\n")
    return git
  }

  private func workspace(root: URL) throws -> ReviewWorkspaceWindow {
    _ = NSApplication.shared
    let review = ReviewWorkspaceWindow(
      root: root, repository: try GitReviewRepository.discover(at: root),
      store: ReviewMetadataStore(directory: root.appendingPathComponent(".git/compact-\(UUID())")),
      suppressWindowPresentation: true)
    // A real layout host without visible presentation, activation, or synthetic OS input.
    review.window?.orderBack(nil)
    return review
  }

  private func resize(
    _ review: ReviewWorkspaceWindow, width: Int, feedback: Bool, readingWidth: Int
  ) async throws {
    let window = try XCTUnwrap(review.window)
    let body = try XCTUnwrap(review.tabView.superview as? WorkspaceContentView)
    review.presentationModel.showing = feedback
    window.setContentSize(NSSize(width: CGFloat(width), height: 780))
    window.contentView?.layoutSubtreeIfNeeded()
    body.layoutSubtreeIfNeeded()
    let webView = try XCTUnwrap(review.model?.webView)
    try await waitJS(webView, "return layout?.clientWidth === \(readingWidth)")
    XCTAssertEqual(window.contentView?.bounds.width, CGFloat(width))
    XCTAssertEqual(body.readingView.frame.width, CGFloat(readingWidth), accuracy: 1)
    XCTAssertFalse(body.readingView.isHidden)
    XCTAssertEqual(body.feedbackView.isHidden, !feedback)
    if feedback {
      XCTAssertFalse(body.compact)
      XCTAssertEqual(body.feedbackView.frame.width, 380, accuracy: 1)
    }
    XCTAssertTrue(webView.window === window)
  }

  private func assertCompactReading(_ review: ReviewWorkspaceWindow) async throws {
    let model = try XCTUnwrap(review.model)
    try await waitJS(
      model.webView,
      """
      return layout.classList.contains('review-compact') && !layout.classList.contains('review-files-open') &&
        panel.inert && panel.getAttribute('aria-hidden') === 'true' && !source.inert &&
        source.getAttribute('aria-hidden') === 'false' && getComputedStyle(source).visibility === 'visible' &&
        source.getBoundingClientRect().width === layout.clientWidth && divider.tabIndex === -1 &&
        back.tabIndex === -1;
      """)
    try await waitUntil { !model.filesVisible }
  }

  private func assertChooser(_ review: ReviewWorkspaceWindow) async throws {
    let model = try XCTUnwrap(review.model)
    try await waitJS(
      model.webView,
      """
      return layout.classList.contains('review-compact') && layout.classList.contains('review-files-open') &&
        !panel.inert && panel.getAttribute('aria-hidden') === 'false' && source.inert &&
        source.getAttribute('aria-hidden') === 'true' && getComputedStyle(source).visibility === 'hidden' &&
        panel.getBoundingClientRect().width === layout.clientWidth && divider.tabIndex === -1 &&
        !back.hidden && back.tabIndex === 0 && back.textContent === 'Back to code' &&
        back.getAttribute('aria-controls') === 'review-source' && back.getBoundingClientRect().height >= 24 &&
        getComputedStyle(back).visibility === 'visible';
      """)
    try await waitUntil { model.filesVisible }
  }

  private func assertDesktop(_ review: ReviewWorkspaceWindow, open: Bool) async throws {
    let model = try XCTUnwrap(review.model)
    try await waitJS(
      model.webView,
      """
      return !layout.classList.contains('review-compact') &&
        layout.classList.contains('review-files-open') === \(open) &&
        panel.inert === \(!open) && panel.getAttribute('aria-hidden') === '\(!open)' &&
        !source.inert && source.getAttribute('aria-hidden') === 'false' &&
        layout.style.getPropertyValue('--review-tree-width') === '304px' &&
        panel.getBoundingClientRect().width === \(open ? 304 : 0) &&
        back.hidden && back.tabIndex === -1 && back.getClientRects().length === 0 &&
        !panel.textContent.includes('Hide Files');
      """)
    _ = try await evaluate(model.webView, "back.focus(); return true")
    try await waitJS(model.webView, "return document.activeElement !== back")
    try await waitUntil { model.filesVisible == open }
  }

  private func setFilter(_ webView: WKWebView, _ value: String) async throws {
    let json = String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
    _ = try await evaluate(
      webView,
      "filter.value = \(json); filter.dispatchEvent(new Event('input', {bubbles:true})); return true"
    )
    try await waitJS(webView, "return filter.value === \(json) && row('Sources/One.swift') != null")
  }

  private func assertRetainedNodes(_ webView: WKWebView) async throws {
    try await waitJS(
      webView,
      "return [layout, panel, source, code, filter, treeHost].every((node, i) => node === window.compactFilesNodes[i])"
    )
  }

  private func pressFiles(_ review: ReviewWorkspaceWindow) async throws {
    let model = try XCTUnwrap(review.model)
    let wasVisible = model.filesVisible
    // Invoke the native button's handler. Suppressed windows do not expose a usable AX tree.
    model.toggleFiles()
    try await waitUntil { model.filesVisible != wasVisible }
  }

  private func assertSuppressed(_ review: ReviewWorkspaceWindow) {
    XCTAssertEqual(review.window?.alphaValue, 0)
    XCTAssertEqual(review.window?.ignoresMouseEvents, true)
    XCTAssertEqual(review.window?.isKeyWindow, false)
  }

  private func layoutScript(_ body: String) -> String {
    """
    (() => {
      const layout = document.getElementById('review-layout');
      const panel = document.getElementById('review-tree-panel');
      const divider = document.getElementById('review-tree-divider');
      const source = document.getElementById('review-source');
      const code = document.getElementById('review-code');
      const filter = document.getElementById('review-file-filter');
      const back = document.querySelector('.review-files-close');
      const treeHost = document.querySelector('file-tree-container');
      const tree = treeHost?.shadowRoot;
      const row = path => tree && [...tree.querySelectorAll('[role=treeitem]')].find(
        row => row.dataset.itemPath === path && !row.hasAttribute('data-item-parked'));
      const diff = document.querySelector('diffs-container')?.shadowRoot;
      \(body)
    })()
    """
  }

  private func evaluate(_ webView: WKWebView, _ body: String) async throws -> Any? {
    try await webView.evaluateJavaScript(layoutScript(body))
  }

  private func waitJS(
    _ webView: WKWebView, _ body: String, file: StaticString = #filePath, line: UInt = #line
  ) async throws {
    try await waitForJavaScript(webView, layoutScript(body), file: file, line: line)
  }
}
