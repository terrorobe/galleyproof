import Foundation
import WebKit
import XCTest

@testable import GalleyProof

@MainActor
final class WebViewIntegrationTests: XCTestCase {
  func testDocumentTabUsesBodyTitleOnlyForNativeLabelAndRendersGFMImage() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("galley-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let imageURL = directory.appendingPathComponent("pixel.svg")
    try
      "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"4\" height=\"4\"><rect width=\"4\" height=\"4\" fill=\"red\"/></svg>"
      .write(to: imageURL, atomically: true, encoding: .utf8)

    let fileURL = directory.appendingPathComponent("github--owner--repo--issue-new-demo--body.md")
    try """
    Rendered issue title

    | Feature | State |
    | --- | --- |
    | tabs | ready |

    ![pixel](pixel.svg)

    <script>window.compromised = true</script>
    """.write(to: fileURL, atomically: true, encoding: .utf8)

    let tab = DocumentTab(fileURL: fileURL)
    defer { tab.prepareForClose() }
    try await waitUntil(tab.webView) {
      "document.querySelectorAll('#content table').length === 1"
    }

    let titleElementIsAbsent =
      try await tab.webView.evaluateJavaScript(
        "document.getElementById('document-title') === null") as? Bool
    let renderedText =
      try await tab.webView.evaluateJavaScript(
        "document.getElementById('content').textContent") as? String
    let scripts =
      try await tab.webView.evaluateJavaScript(
        "document.querySelectorAll('#content script').length") as? Int
    try await waitUntil(tab.webView) {
      "document.querySelector('#content img').complete && document.querySelector('#content img').naturalWidth === 4"
    }
    try await waitUntil(tab.webView) {
      "document.title === '\(fileURL.path)'"
    }

    XCTAssertEqual(tab.label, "Rendered issue title")
    XCTAssertEqual(titleElementIsAbsent, true)
    XCTAssertEqual(renderedText?.contains("Rendered issue title"), false)
    XCTAssertEqual(tab.webView.title, fileURL.path)
    XCTAssertEqual(scripts, 0)
  }

  func testRawModeShowsCompleteSelectableMarkdownSource() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("galley-raw-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let fileURL = directory.appendingPathComponent("owner--repo--issue-new-demo--body.md")
    let source = "Draft title\n\n* item\n\n```text\n\tindented\n```\n"
    try source.write(to: fileURL, atomically: true, encoding: .utf8)
    let tab = DocumentTab(fileURL: fileURL)
    defer { tab.prepareForClose() }
    try await waitUntil(tab.webView) {
      "document.getElementById('content') !== null"
    }

    tab.setDisplayMode(.raw)
    try await waitUntil(tab.webView) {
      "document.getElementById('raw-shell').hidden === false"
    }
    let rawSource =
      try await tab.webView.evaluateJavaScript(
        "document.getElementById('raw-source').value") as? String
    let isReadOnly =
      try await tab.webView.evaluateJavaScript(
        "document.getElementById('raw-source').readOnly") as? Bool
    let wrap =
      try await tab.webView.evaluateJavaScript(
        "document.getElementById('raw-source').getAttribute('wrap')") as? String

    XCTAssertEqual(rawSource, source)
    XCTAssertEqual(isReadOnly, true)
    XCTAssertEqual(wrap, "off")

    _ = try await tab.webView.evaluateJavaScript(
      "(() => { const raw = document.getElementById('raw-source'); const start = raw.value.indexOf('indented'); raw.setSelectionRange(start, start + 'indented'.length); })()"
    )
    tab.performTextFinderAction(.setSearchString)
    try await waitUntil {
      tab.findContainer.findBarView.query == "indented"
        && tab.findContainer.findBarView.matchFound != nil
    }
    XCTAssertTrue(tab.findContainer.isFindBarVisible)
    XCTAssertEqual(tab.findContainer.findBarView.matchFound, true)
  }

  func testSelectionBubbleUsesRenderedOrRawTextOnlyAfterSelectionAndExplicitClick() async throws {
    let source = "First **passage**\n\nSecond line"
    let fixture = try EditorFixture(source: source)
    defer { fixture.remove() }
    let tab = fixture.tab
    let web = tab.webView
    web.frame = CGRect(x: 0, y: 0, width: 900, height: 600)
    var comments: [String?] = []
    tab.onReviewComment = { comments.append($0) }
    try await waitUntil(web) {
      "document.querySelector('#content strong') !== null && innerWidth === 900"
    }
    let start =
      "document.querySelector('#content').dispatchEvent(new PointerEvent('pointerdown', {bubbles:true}));"
    let finish = "document.dispatchEvent(new PointerEvent('pointerup')); true"
    _ = try await web.evaluateJavaScript(
      """
      \(start)
      const range = document.createRange(); range.selectNodeContents(document.querySelector('#content p'));
      getSelection().removeAllRanges(); getSelection().addRange(range); true
      """)
    XCTAssertNil(tab.selectionQuote)
    _ = try await web.evaluateJavaScript(finish)
    try await waitUntil { tab.selectionQuote?.margin != nil }
    let preview = try XCTUnwrap(tab.selectionQuote)
    XCTAssertEqual(preview.text, "First passage")
    XCTAssertTrue(comments.isEmpty)
    _ = try await web.evaluateJavaScript("getSelection().removeAllRanges()")
    try await waitUntil { tab.selectionQuote == nil }
    tab.commentOnSelection(preview)
    XCTAssertTrue(comments.isEmpty)

    web.frame.size.width = 480
    tab.setDisplayMode(.raw)
    try await waitUntil(web) {
      "!document.querySelector('#raw-shell').hidden && innerWidth === 480"
    }
    _ = try await web.evaluateJavaScript(
      """
      const raw = document.querySelector('#raw-source');
      raw.dispatchEvent(new PointerEvent('pointerdown', {bubbles:true}));
      raw.setSelectionRange(6,17); \(finish)
      """)
    try await waitUntil { tab.selectionQuote != nil }
    let compact = try XCTUnwrap(tab.selectionQuote)
    XCTAssertNil(compact.margin)
    XCTAssertEqual(compact.text, "**passage**")
    tab.commentOnSelection(compact)
    XCTAssertEqual(comments, ["**passage**"])
    XCTAssertNil(tab.selectionQuote)
    XCTAssertEqual(try String(contentsOf: fixture.fileURL, encoding: .utf8), source)
  }

  func testPrivateEditorAndUnsavedPreviewDoNotOfferSelectionComments() async throws {
    let fixture = try EditorFixture(source: "Saved paragraph")
    defer { fixture.remove() }
    let tab = fixture.tab
    tab.onReviewComment = { _ in XCTFail("Unsaved text cannot become quoted feedback") }
    try await waitUntil(tab.webView) { "document.querySelector('#content p') !== null" }
    tab.setDisplayMode(.edit)
    try await waitUntil(tab.webView) { "!document.querySelector('#raw-source').readOnly" }
    try await setEditorSource("Private paragraph", in: tab)
    try await waitUntil { tab.hasUnsavedEdits }
    _ = try await tab.webView.evaluateJavaScript(
      """
      const raw = document.querySelector('#raw-source');
      raw.dispatchEvent(new PointerEvent('pointerdown', {bubbles:true})); raw.select();
      document.dispatchEvent(new PointerEvent('pointerup')); true
      """)
    XCTAssertNil(tab.selectionQuote)
    tab.setDisplayMode(.preview)
    try await waitUntil(tab.webView) {
      "document.querySelector('#content p')?.textContent === 'Private paragraph'"
    }
    _ = try await tab.webView.evaluateJavaScript(
      """
      const p = document.querySelector('#content p');
      p.dispatchEvent(new PointerEvent('pointerdown', {bubbles:true})); getSelection().selectAllChildren(p);
      document.dispatchEvent(new PointerEvent('pointerup')); true
      """)
    XCTAssertNil(tab.selectionQuote)
  }

  func testUnsavedEditorPreviewAndSavePreserveTheDraftTitleAndCaptureOneVersion() async throws {
    let original = "Original title\n\nOld body\n"
    let revised = "Revised title\n\n**New body**\n"
    let fixture = try EditorFixture(source: original, name: "owner--repo--issue-1--body.md")
    defer { fixture.remove() }
    let fileURL = fixture.fileURL
    let tab = fixture.tab
    try await waitUntil(tab.webView) { "window.renderSource !== undefined" }

    tab.setDisplayMode(.edit)
    try await waitUntil(tab.webView) {
      "document.getElementById('raw-source').readOnly === false"
    }
    try await setEditorSource(revised, in: tab)
    try await waitUntil { tab.hasUnsavedEdits }
    XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), original)
    XCTAssertEqual(tab.label, "Original title")

    tab.setDisplayMode(.preview)
    try await waitUntil(tab.webView) {
      "document.getElementById('content').textContent.includes('New body')"
    }
    let titleInPreview =
      try await tab.webView.evaluateJavaScript(
        "document.getElementById('content').textContent.includes('Revised title')") as? Bool
    XCTAssertEqual(titleInPreview, false)
    XCTAssertEqual(tab.versions.count, 1)

    let saved = await tab.saveEdits()
    XCTAssertTrue(saved)
    XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), revised)
    XCTAssertEqual(tab.versions.count, 2)
    XCTAssertEqual(tab.label, "Revised title")
    XCTAssertFalse(tab.hasUnsavedEdits)
  }

  func testResumingEditRestoresUnsavedTextFromEveryView() async throws {
    let fixture = try EditorFixture(source: "Saved source")
    defer { fixture.remove() }
    let tab = fixture.tab
    try await waitUntil(tab.webView) { "window.renderSource !== undefined" }
    tab.setDisplayMode(.edit)
    try await waitUntil(tab.webView) {
      "document.getElementById('raw-source').readOnly === false"
    }
    try await setEditorSource("Human revision", in: tab)
    try await waitUntil { tab.hasUnsavedEdits }

    for mode in [DocumentDisplayMode.raw, .preview, .changes] {
      tab.setDisplayMode(mode)
      if mode == .raw {
        try await waitUntil(tab.webView) {
          "document.getElementById('raw-source').value === 'Saved source' && document.getElementById('raw-source').readOnly"
        }
      } else {
        try await waitUntil(tab.webView) {
          "document.getElementById('raw-shell').hidden === true"
        }
      }
      tab.setDisplayMode(.edit)
      try await waitUntil(tab.webView) {
        "document.getElementById('raw-shell').hidden === false && document.getElementById('raw-source').value === 'Human revision' && !document.getElementById('raw-source').readOnly"
      }
      XCTAssertTrue(tab.hasUnsavedEdits)
    }

    let saved = await tab.saveEdits()
    XCTAssertTrue(saved)
    XCTAssertEqual(try String(contentsOf: fixture.fileURL, encoding: .utf8), "Human revision")
    XCTAssertFalse(tab.hasUnsavedEdits)
  }

  func testWebViewReloadRestoresUnsavedEditorBeforeSaving() async throws {
    let fixture = try EditorFixture(source: "Saved source")
    defer { fixture.remove() }
    let tab = fixture.tab
    try await waitUntil(tab.webView) { "window.renderSource !== undefined" }
    tab.setDisplayMode(.edit)
    try await waitUntil(tab.webView) {
      "document.getElementById('raw-source').readOnly === false"
    }
    try await setEditorSource("Human revision", in: tab)
    _ = try await tab.webView.evaluateJavaScript("window.__oldShell = true")
    try await waitUntil { tab.hasUnsavedEdits }
    tab.webView.reload()
    try await waitUntil(tab.webView) {
      "window.__oldShell === undefined && document.getElementById('raw-shell').hidden === false && document.getElementById('raw-source').value === 'Human revision' && !document.getElementById('raw-source').readOnly"
    }

    let saved = await tab.saveEdits()
    XCTAssertTrue(saved)
    XCTAssertEqual(try String(contentsOf: fixture.fileURL, encoding: .utf8), "Human revision")
  }

  func testCleanEditorFollowsContentPreservingRename() async throws {
    let fixture = try EditorFixture(source: "Original", name: "old.md")
    defer { fixture.remove() }
    let oldURL = fixture.fileURL
    let newURL = fixture.directory.appendingPathComponent("new.md")
    let tab = fixture.tab
    try await waitUntil(tab.webView) { "window.renderSource !== undefined" }
    tab.setDisplayMode(.edit)
    try await waitUntil(tab.webView) {
      "document.getElementById('raw-source').readOnly === false"
    }
    try FileManager.default.moveItem(at: oldURL, to: newURL)
    try await waitUntil { tab.fileURL == newURL.canonicalFileURL && !tab.isTransitioning }
    XCTAssertFalse(tab.editConflict)
    try await waitUntil(tab.webView) { "!document.getElementById('raw-source').readOnly" }
    try await setEditorSource("After rename", in: tab)
    try await waitUntil { tab.hasUnsavedEdits }

    let saved = await tab.saveEdits()
    XCTAssertTrue(saved)
    XCTAssertEqual(try String(contentsOf: newURL, encoding: .utf8), "After rename")
    XCTAssertFalse(FileManager.default.fileExists(atPath: oldURL.path))
  }

  func testPreviewCapturesTextBeforeItsInputMessageArrives() async throws {
    let fixture = try EditorFixture(source: "Saved version")
    defer { fixture.remove() }
    let tab = fixture.tab
    try await waitUntil(tab.webView) { "window.renderSource !== undefined" }
    tab.setDisplayMode(.edit)
    try await waitUntil(tab.webView) { "!document.getElementById('raw-source').readOnly" }
    try await setEditorSource("Unsaved preview text", in: tab, postInput: false)
    XCTAssertFalse(tab.hasUnsavedEdits)
    let previousGeneration =
      try await tab.webView.evaluateJavaScript(
        "window.currentEditorSource().generation") as? Int

    tab.setDisplayMode(.preview)
    try await waitUntil { tab.displayMode == .preview && tab.hasUnsavedEdits }
    try await waitUntil(tab.webView) {
      "document.getElementById('content').textContent.includes('Unsaved preview text')"
    }
    XCTAssertEqual(try String(contentsOf: fixture.fileURL, encoding: .utf8), "Saved version")

    let generation = try XCTUnwrap(previousGeneration)
    tab.setDisplayMode(.edit)
    try await waitUntil(tab.webView) {
      "document.getElementById('raw-source').value === 'Unsaved preview text' && window.currentEditorSource().generation !== \(generation)"
    }
    _ = try await tab.webView.evaluateJavaScript(
      "(() => { window.webkit.messageHandlers.editorChanged.postMessage({ source: 'Stale input', generation: \(generation), revision: 50 }); return true; })()"
    )
    let saved = await tab.saveEdits()
    XCTAssertTrue(saved)
    XCTAssertEqual(try String(contentsOf: fixture.fileURL, encoding: .utf8), "Unsaved preview text")
  }

  func testDirtyCheckCapturesUnreportedEditorText() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("galley-delayed-check-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let fileURL = directory.appendingPathComponent("draft.md")
    try "Saved version".write(to: fileURL, atomically: true, encoding: .utf8)
    let workspace = WorkspaceController(suppressWindowPresentation: true)
    defer {
      for controller in workspace.controllers { controller.tab.discardEdits() }
      workspace.closeAll()
    }
    let tab = workspace.open(fileURL, focus: false).tab
    try await waitUntil(tab.webView) { "window.renderSource !== undefined" }
    tab.setDisplayMode(.edit)
    try await waitUntil(tab.webView) { "!document.getElementById('raw-source').readOnly" }
    _ = try await tab.webView.evaluateJavaScript(
      "document.getElementById('raw-source').value = 'Unsaved without input message'"
    )
    XCTAssertFalse(tab.hasUnsavedEdits)

    let check = await workspace.handleDirtyCheck(
      ControlRequest(
        command: .checkDirty,
        path: fileURL.path,
        protocolVersion: ControlEndpoint.protocolVersion
      ))
    XCTAssertTrue(check.ok)
    XCTAssertEqual(check.dirty, true)
    XCTAssertTrue(tab.hasUnsavedEdits)
    XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "Saved version")
  }

  func testCloseCheckCapturesUnreportedEditorTextAndCancelReenablesIt() async throws {
    let fixture = try EditorFixture(source: "Saved version")
    defer { fixture.remove() }
    let tab = fixture.tab
    try await waitUntil(tab.webView) { "window.renderSource !== undefined" }
    tab.setDisplayMode(.edit)
    try await waitUntil(tab.webView) { "!document.getElementById('raw-source').readOnly" }
    try await setEditorSource("Unreported human edit", in: tab, postInput: false)
    XCTAssertFalse(tab.hasUnsavedEdits)

    let inspected = await tab.prepareEditorForClose()
    XCTAssertTrue(inspected)
    XCTAssertTrue(tab.hasUnsavedEdits)
    try await waitUntil(tab.webView) { "document.getElementById('raw-source').readOnly" }
    tab.resumeEditorAfterCloseAttempt()
    try await waitUntil(tab.webView) { "!document.getElementById('raw-source').readOnly" }
    XCTAssertEqual(try String(contentsOf: fixture.fileURL, encoding: .utf8), "Saved version")
  }

  func testTerminationKeepsSavedEditorsFrozenAndBlocksNewEditors() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("galley-termination-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let firstURL = directory.appendingPathComponent("first.md")
    let secondURL = directory.appendingPathComponent("second.md")
    let thirdURL = directory.appendingPathComponent("third.md")
    for url in [firstURL, secondURL, thirdURL] {
      try "Saved text".write(to: url, atomically: true, encoding: .utf8)
    }
    let workspace = WorkspaceController(suppressWindowPresentation: true)
    defer {
      if let transaction = workspace.closeCoordinator.active {
        workspace.closeCoordinator.end(transaction)
      }
      for controller in workspace.controllers { controller.tab.discardEdits() }
      workspace.closeAll()
    }
    let first = workspace.open(firstURL, focus: false).tab
    let second = workspace.open(secondURL, focus: false).tab
    try await waitUntil(first.webView) { "window.renderSource !== undefined" }
    first.setDisplayMode(.edit)
    try await waitUntil(first.webView) { "!document.getElementById('raw-source').readOnly" }
    try await setEditorSource("Human save", in: first)
    try await waitUntil { first.hasUnsavedEdits }

    let transaction = try XCTUnwrap(
      workspace.closeCoordinator.begin(documents: workspace.controllers))
    let inspected = await first.prepareEditorForClose()
    XCTAssertTrue(inspected)
    try await waitUntil(first.webView) { "document.getElementById('raw-source').readOnly" }
    let saved = await first.saveEdits()
    XCTAssertTrue(saved)
    XCTAssertEqual(try String(contentsOf: firstURL, encoding: .utf8), "Human save")
    try await waitUntil(first.webView) { "document.getElementById('raw-source').readOnly" }
    second.setDisplayMode(.edit)
    XCTAssertEqual(second.displayMode, .preview)
    let third = workspace.open(thirdURL, focus: false).tab
    third.setDisplayMode(.edit)
    XCTAssertEqual(third.displayMode, .preview)

    workspace.closeCoordinator.end(transaction)
    try await waitUntil(first.webView) { "!document.getElementById('raw-source').readOnly" }
    second.setDisplayMode(.edit)
    XCTAssertEqual(second.displayMode, .edit)
  }

  func testExternalRefreshRetainsUnreportedEditorText() async throws {
    let fixture = try EditorFixture(source: "Saved version")
    defer { fixture.remove() }
    let fileURL = fixture.fileURL
    let tab = fixture.tab
    try await waitUntil(tab.webView) { "window.renderSource !== undefined" }
    tab.setDisplayMode(.edit)
    try await waitUntil(tab.webView) { "!document.getElementById('raw-source').readOnly" }
    try await setEditorSource("Unreported human edit", in: tab, postInput: false)
    XCTAssertFalse(tab.hasUnsavedEdits)
    try "External version".write(to: fileURL, atomically: true, encoding: .utf8)
    tab.forceRefresh()
    XCTAssertTrue(tab.editConflict)
    let retained =
      try await tab.webView.evaluateJavaScript(
        "document.getElementById('raw-source').value") as? String
    XCTAssertEqual(retained, "Unreported human edit")
    let liveDirty = try await tab.liveDirtyState()
    XCTAssertTrue(liveDirty)
    XCTAssertTrue(tab.hasUnsavedEdits)
    let saved = await tab.saveEdits()
    XCTAssertFalse(saved)
    XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "External version")
  }

  func testEditingPreservesExistingUTF8BOM() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("galley-editor-bom-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let fileURL = directory.appendingPathComponent("draft.md")
    let bom = Data([0xEF, 0xBB, 0xBF])
    try (bom + Data("Title\r\nBody\r\n".utf8)).write(to: fileURL)
    let tab = DocumentTab(fileURL: fileURL)
    defer { tab.prepareForClose() }
    try await waitUntil(tab.webView) { "window.renderSource !== undefined" }
    tab.setDisplayMode(.edit)
    try await waitUntil(tab.webView) { "!document.getElementById('raw-source').readOnly" }
    let source =
      try await tab.webView.evaluateJavaScript(
        "document.getElementById('raw-source').value") as? String
    XCTAssertEqual(source, "Title\nBody\n")
    try await setEditorSource("Title\nBody\n", in: tab)
    let unchanged = try await tab.liveDirtyState()
    XCTAssertFalse(unchanged)
    try await setEditorSource("Title\nRevised\n", in: tab)
    try await waitUntil { tab.hasUnsavedEdits }
    let saved = await tab.saveEdits()
    XCTAssertTrue(saved)
    XCTAssertEqual(try Data(contentsOf: fileURL), bom + Data("Title\r\nRevised\r\n".utf8))
  }

  func testEditorRetainsCRLFAndAllowsSavingPendingEditsDuringPiActivity() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("galley-edit-crlf-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let fileURL = directory.appendingPathComponent("draft.md")
    try Data("First\r\nSecond\r\n".utf8).write(to: fileURL)
    let tab = DocumentTab(fileURL: fileURL)
    defer { tab.prepareForClose() }
    try await waitUntil(tab.webView) { "window.renderSource !== undefined" }
    tab.setDisplayMode(.edit)
    try await waitUntil(tab.webView) {
      "document.getElementById('raw-source').readOnly === false"
    }
    let editorSource =
      try await tab.webView.evaluateJavaScript(
        "document.getElementById('raw-source').value") as? String
    XCTAssertEqual(editorSource, "First\nSecond\n")
    try await setEditorSource("First\nRevised\n", in: tab)
    try await waitUntil { tab.hasUnsavedEdits }
    tab.beginSessionActivity()
    let saved = await tab.saveEdits()
    XCTAssertTrue(saved)
    XCTAssertEqual(try Data(contentsOf: fileURL), Data("First\r\nRevised\r\n".utf8))
    tab.settleSessionActivity()

    tab.beginSessionActivity()
    tab.setDisplayMode(.preview)
    try await waitUntil { tab.displayMode == .preview }
    tab.setDisplayMode(.edit)
    XCTAssertEqual(tab.displayMode, .preview)
    tab.settleSessionActivity()
  }

  func testExternalChangeCannotOverwriteOrReplaceUnsavedEditorText() async throws {
    let fixture = try EditorFixture(source: "Original")
    defer { fixture.remove() }
    let fileURL = fixture.fileURL
    let tab = fixture.tab
    try await waitUntil(tab.webView) { "window.renderSource !== undefined" }
    tab.setDisplayMode(.edit)
    try await waitUntil(tab.webView) {
      "document.getElementById('raw-source').readOnly === false"
    }
    try await setEditorSource("Human change", in: tab)
    try await waitUntil { tab.hasUnsavedEdits }
    try "External change".write(to: fileURL, atomically: true, encoding: .utf8)
    tab.forceRefresh()

    XCTAssertTrue(tab.editConflict)
    let retained =
      try await tab.webView.evaluateJavaScript(
        "document.getElementById('raw-source').value") as? String
    XCTAssertEqual(retained, "Human change")
    let saved = await tab.saveEdits()
    XCTAssertFalse(saved)
    XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "External change")
    XCTAssertTrue(tab.hasUnsavedEdits)
    try await waitUntil(tab.webView) {
      "document.getElementById('raw-source').readOnly === false"
    }
    tab.discardEdits()
    XCTAssertFalse(tab.hasUnsavedEdits)
    XCTAssertEqual(tab.displayMode, .preview)
  }

  func testDiscardRetiresEditorWhenFileCannotBeReloaded() async throws {
    let fixture = try EditorFixture(source: "Saved version")
    defer { fixture.remove() }
    let tab = fixture.tab
    try await waitUntil(tab.webView) { "window.renderSource !== undefined" }
    tab.setDisplayMode(.edit)
    try await waitUntil(tab.webView) { "!document.getElementById('raw-source').readOnly" }
    try await setEditorSource("Unsaved version", in: tab)
    try await waitUntil { tab.hasUnsavedEdits }
    try FileManager.default.removeItem(at: fixture.fileURL)

    tab.discardEdits()
    XCTAssertEqual(tab.displayMode, .preview)
    XCTAssertFalse(tab.hasUnsavedEdits)
    XCTAssertNotNil(tab.readError)
    try await waitUntil(tab.webView) {
      "document.getElementById('raw-shell').hidden && document.getElementById('raw-source').readOnly && !document.getElementById('render-error').hidden"
    }
    _ = try await tab.webView.evaluateJavaScript(
      "(() => { const raw = document.getElementById('raw-source'); raw.value = 'New untracked text'; raw.dispatchEvent(new Event('input')); return true; })()"
    )
    XCTAssertFalse(tab.hasUnsavedEdits)
  }

  func testControlCloseRefusesUnsavedEditsWithoutOpeningACloseSheet() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("galley-dirty-close-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let fileURL = directory.appendingPathComponent("draft.md")
    try "Original".write(to: fileURL, atomically: true, encoding: .utf8)
    let workspace = WorkspaceController(suppressWindowPresentation: true)
    defer {
      for controller in workspace.controllers { controller.tab.discardEdits() }
      workspace.closeAll()
    }
    let controller = workspace.open(fileURL, focus: false)
    try await waitUntil(controller.tab.webView) { "window.renderSource !== undefined" }
    controller.tab.setDisplayMode(.edit)
    try await waitUntil(controller.tab.webView) {
      "document.getElementById('raw-source').readOnly === false"
    }
    try await setEditorSource("Unsaved", in: controller.tab)
    try await waitUntil { controller.tab.hasUnsavedEdits }
    XCTAssertEqual(
      workspace.handleControlRequest(ControlRequest(command: .list)).tabs.first?.dirty, true)

    let close = workspace.handleControlRequest(ControlRequest(command: .close, path: fileURL.path))
    XCTAssertFalse(close.ok)
    XCTAssertTrue(close.closedPaths.isEmpty)
    XCTAssertEqual(workspace.controllers.count, 1)
    let closeAll = workspace.handleControlRequest(ControlRequest(command: .closeAll))
    XCTAssertFalse(closeAll.ok)
    XCTAssertEqual(workspace.controllers.count, 1)
    controller.tab.discardEdits()
    XCTAssertEqual(
      workspace.handleControlRequest(ControlRequest(command: .list)).tabs.first?.dirty, false)
    XCTAssertTrue(workspace.handleControlRequest(ControlRequest(command: .closeAll)).ok)
    XCTAssertTrue(workspace.isEmpty)
  }

  func testInvalidUTF8CannotEnterEditor() throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("galley-invalid-utf8-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let fileURL = directory.appendingPathComponent("draft.md")
    try Data([0xff, 0xfe]).write(to: fileURL)
    let tab = DocumentTab(fileURL: fileURL)
    defer { tab.prepareForClose() }

    XCTAssertFalse(tab.canBeginEditing)
    tab.setDisplayMode(.edit)
    XCTAssertEqual(tab.displayMode, .preview)
  }

  func testRenderedRelativeMarkdownLinkOpensTheLocalDocument() async throws {
    let fixture = try EditorFixture(source: "[Notes](notes.md)")
    defer { fixture.remove() }
    let tab = fixture.tab
    var opened: URL?
    tab.onOpenDocument = { opened = $0 }
    try await waitUntil(tab.webView) { "document.querySelector('#content a') !== null" }
    _ = try await tab.webView.evaluateJavaScript("document.querySelector('#content a').click()")
    try await waitUntil { opened != nil }
    let expected = fixture.directory.appendingPathComponent("notes.md").canonicalFileURL
    XCTAssertEqual(opened?.canonicalFileURL, expected)
  }

  func testDocumentTabReloadsAnEditedLocalImageWithoutAMarkdownChange() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("galley-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let imageURL = directory.appendingPathComponent("pixel.svg")
    try svg(width: 4).write(to: imageURL, atomically: true, encoding: .utf8)
    let fileURL = directory.appendingPathComponent("image.md")
    try "![pixel](pixel.svg)".write(to: fileURL, atomically: true, encoding: .utf8)

    let tab = DocumentTab(fileURL: fileURL)
    defer { tab.prepareForClose() }
    try await waitUntil(tab.webView) {
      "document.querySelector('#content img')?.naturalWidth === 4"
    }
    let initialSource =
      try await tab.webView.evaluateJavaScript(
        "document.querySelector('#content img')?.src") as? String

    try svg(width: 7).write(to: imageURL, atomically: true, encoding: .utf8)

    try await waitUntil(tab.webView) {
      "document.querySelector('#content img')?.naturalWidth === 7"
    }
    let updatedSource =
      try await tab.webView.evaluateJavaScript(
        "document.querySelector('#content img')?.src") as? String
    XCTAssertNotEqual(updatedSource, initialSource)
  }

  func testDocumentTabResolvesFilenameRelativeAndBareGitHubReferences() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("galley-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let fileURL = directory.appendingPathComponent(
      "code.example.test--example--transit--pr-125--body.md")
    try """
    Draft title

    * #112
    * https://code.example.test/example/transit/pull/112
    * https://github.com/example/transit/pull/112
    * https://other.example.test/example/transit/pull/112

    cc @octocat
    """.write(to: fileURL, atomically: true, encoding: .utf8)
    let resolver = StaticGitHubMetadataResolver()
    let tab = DocumentTab(fileURL: fileURL, metadataResolver: resolver)
    defer { tab.prepareForClose() }
    try await waitUntil(tab.webView) {
      "document.getElementById('content').textContent.includes('Fix departure times')"
    }

    let linkTexts =
      try await tab.webView.evaluateJavaScript(
        "[...document.querySelectorAll('[data-github-reference-key]')].map(link => link.textContent)"
      ) as? [String]
    XCTAssertEqual(
      linkTexts,
      [
        "Fix departure times #112",
        "Fix departure times #112",
        "Fix departure times example/transit#112",
      ]
    )
    let iconTitles =
      try await tab.webView.evaluateJavaScript(
        "[...document.querySelectorAll('svg.reference-icon')].map(icon => icon.getAttribute('title'))"
      ) as? [String]
    XCTAssertEqual(iconTitles, Array(repeating: "Closed pull request", count: 3))
    let mention =
      try await tab.webView.evaluateJavaScript(
        "({ href: document.querySelector('.user-mention')?.getAttribute('href'), weight: getComputedStyle(document.querySelector('.user-mention')).fontWeight })"
      ) as? [String: String]
    XCTAssertEqual(mention, ["href": "https://code.example.test/octocat", "weight": "600"])
    let requested = await resolver.requestedReferences()
    XCTAssertEqual(
      requested,
      [
        GitHubReference(
          host: "code.example.test", owner: "example", repository: "transit", number: 112),
        GitHubReference(
          host: "github.com", owner: "example", repository: "transit", number: 112),
      ]
    )
  }

  func testDocumentTabEnrichesBareDiscussionLinkInIssueDraft() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("galley-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let fileURL = directory.appendingPathComponent(
      "example--atlas--issue-1298--body.md")
    try """
    Add offline search to the help center

    * https://github.com/example/atlas/discussions/1194
    """.write(to: fileURL, atomically: true, encoding: .utf8)
    let resolver = StaticGitHubMetadataResolver()
    let tab = DocumentTab(fileURL: fileURL, metadataResolver: resolver)
    defer { tab.prepareForClose() }
    try await waitUntil(tab.webView) {
      "document.querySelector('#content a[href$=\"/discussions/1194\"]')?.textContent.includes('Search proposal')"
    }

    let link =
      try await tab.webView.evaluateJavaScript(
        "({ text: document.querySelector('#content a[href$=\"/discussions/1194\"]').textContent, title: document.querySelector('#content a[href$=\"/discussions/1194\"]').title })"
      ) as? [String: String]
    XCTAssertEqual(link?["text"], "Search proposal #1194")
    XCTAssertEqual(
      link?["title"],
      "Open discussion example/atlas#1194: Search proposal"
    )
    let requested = await resolver.requestedReferences()
    XCTAssertEqual(
      requested,
      [
        GitHubReference(
          host: "github.com", owner: "example", repository: "atlas",
          number: 1194, resource: .discussion)
      ]
    )
  }

  func testFindBarShowsAndHides() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("galley-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let fileURL = directory.appendingPathComponent("search.md")
    try "Needle in rendered text".write(to: fileURL, atomically: true, encoding: .utf8)
    let tab = DocumentTab(fileURL: fileURL)
    defer { tab.prepareForClose() }
    try await waitUntil(tab.webView) {
      "document.getElementById('content').textContent.includes('Needle')"
    }

    XCTAssertTrue(tab.validateTextFinderAction(.showFindInterface))
    XCTAssertFalse(tab.findContainer.isFindBarVisible)
    tab.performTextFinderAction(.showFindInterface)
    XCTAssertTrue(tab.findContainer.isFindBarVisible)
    XCTAssertEqual(tab.findContainer.findBarView.isHidden, false)

    tab.performTextFinderAction(.hideFindInterface)
    XCTAssertFalse(tab.findContainer.isFindBarVisible)
    XCTAssertEqual(tab.findContainer.findBarView.isHidden, true)
  }

  func testFindRevealsAMatchInsideScrollablePreformattedHTML() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("galley-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let fileURL = directory.appendingPathComponent("search-pre.md")
    let leadingParagraphs = Array(
      repeating: "<p>Paragraph before the diagram.</p>\n", count: 40
    ).joined()
    let longPrefix = String(repeating: "prefix-", count: 100)
    try
      "<p id=\"first-search-target\">UniqueSearchNeedle</p>\(leadingParagraphs)<pre>\(longPrefix)<a id=\"search-target\" href=\"target.md\">UniqueSearchNeedle</a></pre>"
      .write(to: fileURL, atomically: true, encoding: .utf8)
    let tab = DocumentTab(fileURL: fileURL)
    defer { tab.prepareForClose() }
    tab.webView.frame = NSRect(x: 0, y: 0, width: 640, height: 480)
    try await waitUntil(tab.webView) {
      "document.getElementById('search-target') !== null"
    }

    tab.performTextFinderAction(.showFindInterface)
    tab.findContainer.findBarView.setQuery("UniqueSearchNeedle", notify: true)
    try await waitUntil { tab.findContainer.findBarView.matchFound != nil }
    XCTAssertEqual(tab.findContainer.findBarView.matchFound, true)

    tab.performTextFinderAction(.nextMatch)
    try await waitUntil(tab.webView) {
      "(() => { const rect = document.getElementById('search-target').getBoundingClientRect(); return rect.top >= 0 && rect.bottom <= innerHeight && rect.left >= 0 && rect.right <= innerWidth; })()"
    }

    tab.performTextFinderAction(.previousMatch)
    try await waitUntil(tab.webView) {
      "(() => { const rect = document.getElementById('first-search-target').getBoundingClientRect(); return rect.top >= 0 && rect.bottom <= innerHeight; })()"
    }
  }

  func testFilePresenterUpdatesAnExistingWebView() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("galley-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let fileURL = directory.appendingPathComponent("comment.md")
    try "Initial body".write(to: fileURL, atomically: true, encoding: .utf8)
    let controller = DocumentController(fileURL: fileURL, suppressWindowPresentation: true)
    defer { controller.window?.close() }
    let tab = controller.tab
    try await waitUntil(tab.webView) {
      "document.getElementById('content').textContent.includes('Initial body')"
    }
    XCTAssertEqual(tab.versions.count, 1)

    try "Updated body".write(to: fileURL, atomically: true, encoding: .utf8)
    try await waitUntil(tab.webView) {
      "document.getElementById('content').textContent.includes('Updated body')"
    }
    XCTAssertEqual(tab.versions.count, 2)
    XCTAssertEqual(tab.selectedDiffDescription, "Version 1 → 2")

    tab.setDisplayMode(.changes)
    try await waitUntil(tab.webView) {
      "document.querySelectorAll('.diff-line-deletion').length === 1 && document.querySelectorAll('.diff-line-addition').length === 1 && document.querySelectorAll('.diff-inline-change').length > 0"
    }
    let diffText =
      try await tab.webView.evaluateJavaScript(
        "document.getElementById('diff-shell').textContent") as? String
    XCTAssertEqual(diffText?.contains("Initial body"), true)
    XCTAssertEqual(diffText?.contains("Updated body"), true)
    let usesPartialHighlight =
      try await tab.webView.evaluateJavaScript(
        "document.querySelector('.diff-line-deletion .diff-inline-change').textContent.length < document.querySelector('.diff-line-deletion .diff-source').textContent.length"
      ) as? Bool
    XCTAssertEqual(usesPartialHighlight, true)

    tab.performTextFinderAction(.showFindInterface)
    tab.findContainer.findBarView.setQuery("Updated", notify: true)
    try await waitUntil { tab.findContainer.findBarView.matchFound != nil }
    XCTAssertEqual(tab.findContainer.findBarView.matchFound, true)
  }

  func testRestoringIdenticalBytesClearsATransientReadError() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("galley-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let fileURL = directory.appendingPathComponent("comment.md")
    let source = "Unchanged body"
    try source.write(to: fileURL, atomically: true, encoding: .utf8)
    let tab = DocumentTab(fileURL: fileURL)
    defer { tab.prepareForClose() }
    try await waitUntil(tab.webView) {
      "document.getElementById('content').textContent.includes('Unchanged body')"
    }

    try FileManager.default.removeItem(at: fileURL)
    tab.refreshIfChanged()
    XCTAssertNotNil(tab.readError)

    try source.write(to: fileURL, atomically: true, encoding: .utf8)
    tab.refreshIfChanged()
    XCTAssertNil(tab.readError)
    try await waitUntil(tab.webView) {
      "document.getElementById('render-error').hidden"
    }
  }

  func testTopLevelNavigationCannotReplaceTheSanitizedShell() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("galley-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let fileURL = directory.appendingPathComponent("comment.md")
    try "Safe body".write(to: fileURL, atomically: true, encoding: .utf8)
    try "<svg xmlns=\"http://www.w3.org/2000/svg\"><script>document.title = 'UNSAFE'</script></svg>"
      .write(
        to: directory.appendingPathComponent("payload.svg"),
        atomically: true,
        encoding: .utf8
      )

    let tab = DocumentTab(fileURL: fileURL)
    defer { tab.prepareForClose() }
    try await waitUntil(tab.webView) {
      "document.getElementById('content').textContent.includes('Safe body')"
    }
    _ = try await tab.webView.evaluateJavaScript(
      "window.location.href = 'galley://document/payload.svg'"
    )
    try await Task.sleep(for: .milliseconds(300))

    let documentTitle = try await tab.webView.evaluateJavaScript("document.title") as? String
    XCTAssertEqual(tab.webView.url?.absoluteString, "galley://document/index.html")
    XCTAssertNotEqual(documentTitle, "UNSAFE")
  }

  private func setEditorSource(
    _ source: String,
    in tab: DocumentTab,
    postInput: Bool = true
  ) async throws {
    let data = try JSONSerialization.data(withJSONObject: source, options: .fragmentsAllowed)
    let literal = String(decoding: data, as: UTF8.self)
    let inputEvent = postInput ? "raw.dispatchEvent(new Event('input'));" : ""
    _ = try await tab.webView.evaluateJavaScript(
      "(() => { const raw = document.getElementById('raw-source'); raw.value = \(literal); \(inputEvent) return true; })()"
    )
  }

  private func svg(width: Int) -> String {
    "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"\(width)\" height=\"4\"><rect width=\"100%\" height=\"100%\" fill=\"red\"/></svg>"
  }

  private func waitUntil(
    attempts: Int = 50,
    condition: @escaping @MainActor () -> Bool
  ) async throws {
    for _ in 0..<attempts {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTFail("Condition did not become true")
  }

  private func waitUntil(
    _ webView: WKWebView,
    attempts: Int = 50,
    expression: () -> String
  ) async throws {
    for _ in 0..<attempts {
      if let ready = try? await webView.evaluateJavaScript(expression()) as? Bool, ready {
        return
      }
      try await Task.sleep(for: .milliseconds(100))
    }
    let diagnostics = try? await webView.evaluateJavaScript(
      """
      ({
        readyState: document.readyState,
        imageSource: document.querySelector('#content img')?.getAttribute('src'),
        imageComplete: document.querySelector('#content img')?.complete,
        imageWidth: document.querySelector('#content img')?.naturalWidth,
        content: document.getElementById('content')?.innerHTML,
        error: document.getElementById('render-error')?.textContent
      })
      """)
    XCTFail(
      "Web view condition did not become true: \(expression()); diagnostics: \(String(describing: diagnostics))"
    )
  }
}

@MainActor
private struct EditorFixture {
  let directory: URL
  let fileURL: URL
  let tab: DocumentTab

  init(source: String, name: String = "draft.md") throws {
    directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("galley-editor-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    fileURL = directory.appendingPathComponent(name)
    try source.write(to: fileURL, atomically: true, encoding: .utf8)
    tab = DocumentTab(fileURL: fileURL)
  }

  func remove() {
    tab.prepareForClose()
    try? FileManager.default.removeItem(at: directory)
  }
}

private actor StaticGitHubMetadataResolver: GitHubMetadataResolving {
  private var requested: [GitHubReference] = []

  func resolve(_ references: [GitHubReference]) async -> [GitHubReferenceMetadata] {
    requested = references
    return references.map { reference in
      let repositoryURL = "https://\(reference.host)/\(reference.owner)/\(reference.repository)"
      if reference.resource == .discussion {
        return GitHubReferenceMetadata(
          reference: reference,
          title: "Search proposal",
          url: "\(repositoryURL)/discussions/\(reference.number)",
          kind: "Discussion",
          state: "OPEN",
          stateReason: nil,
          isDraft: nil
        )
      }
      return GitHubReferenceMetadata(
        reference: reference,
        title: "Fix departure times",
        url: "\(repositoryURL)/pull/\(reference.number)",
        kind: "Pull request",
        state: "CLOSED",
        stateReason: nil,
        isDraft: false
      )
    }
  }

  func requestedReferences() -> [GitHubReference] {
    requested
  }
}
