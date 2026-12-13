import CryptoKit
import Foundation
import WebKit
import XCTest

@testable import GalleyProof

@MainActor
final class DocumentHumanEditHookTests: XCTestCase {
  func testRevisionsUseSerializedBytesWithoutTreatingRenderingAsEditing() async throws {
    for ending in ["\n", "\r\n", "\r"] {
      for prefix in [Data(), Data([0xef, 0xbb, 0xbf])] {
        let baseline = prefix + Data("Title\(ending)Original\(ending)".utf8)
        let expected = prefix + Data("Title\(ending)Revised\(ending)".utf8)
        let fixture = try DocumentHookFixture(data: baseline)
        defer { fixture.close() }
        let tab = fixture.tab
        var human: [DocumentHumanEdit] = []
        var external: [String] = []
        tab.onHumanEdit = { human.append($0) }
        tab.onExternalContentChange = { external.append($0) }
        XCTAssertEqual(tab.currentSavedRevision, digest(baseline))
        try await enterEditor(tab)
        let initiallyDirty = try await tab.liveDirtyState()
        XCTAssertFalse(initiallyDirty)
        XCTAssertTrue(human.isEmpty)
        tab.forceRefresh()
        XCTAssertTrue(external.isEmpty)

        try await setSource("Title\nRevised\n", in: tab)
        try await waitUntil { !human.isEmpty }
        XCTAssertEqual(human, [.edited(revision: digest(expected))])
        XCTAssertEqual(tab.currentSavedRevision, digest(baseline))
        // A duplicate input message and authoritative capture do not create another edit.
        try await setSource("Title\nRevised\n", in: tab)
        _ = try await tab.liveDirtyState()
        tab.setDisplayMode(.preview)
        try await waitUntil { tab.displayMode == .preview && !tab.isTransitioning }
        tab.setDisplayMode(.edit)
        try await waitForJavaScript(tab.webView, "!document.getElementById('raw-source').readOnly")
        _ = try await tab.liveDirtyState()
        XCTAssertEqual(human, [.edited(revision: digest(expected))])

        let saved = await tab.saveEdits()
        XCTAssertTrue(saved)
        XCTAssertEqual(try Data(contentsOf: fixture.url), expected)
        XCTAssertEqual(tab.currentSavedRevision, digest(expected))
        XCTAssertEqual(
          human, [.edited(revision: digest(expected)), .saved(revision: digest(expected))])
        tab.forceRefresh()
        tab.discardEdits()  // Closing a clean editor must not discard the saved human revision.
        XCTAssertTrue(external.isEmpty)
        XCTAssertEqual(human.last, .saved(revision: digest(expected)))
      }
    }
  }

  func testExternalChangesRemainDistinctFromDirtyBuffersAndFailedSaves() async throws {
    let baseline = Data("Saved\n".utf8)
    let fixture = try DocumentHookFixture(data: baseline)
    defer { fixture.close() }
    let tab = fixture.tab
    var human: [DocumentHumanEdit] = []
    var external: [String] = []
    tab.onHumanEdit = { human.append($0) }
    tab.onExternalContentChange = { external.append($0) }
    try await enterEditor(tab)
    try await setSource("Private buffer\n", in: tab, postInput: false)
    XCTAssertTrue(human.isEmpty)
    _ = try await tab.liveDirtyState()
    XCTAssertEqual(human, [.edited(revision: digest(Data("Private buffer\n".utf8)))])

    let changed = Data([0xef, 0xbb, 0xbf]) + Data("External\r\n".utf8)
    try changed.write(to: fixture.url, options: .atomic)
    XCTAssertEqual(tab.currentSavedRevision, digest(changed))
    tab.forceRefresh()
    tab.forceRefresh()
    XCTAssertEqual(external, [digest(changed)])
    XCTAssertTrue(tab.editConflict)
    let saved = await tab.saveEdits()
    XCTAssertFalse(saved)
    XCTAssertEqual(human, [.edited(revision: digest(Data("Private buffer\n".utf8)))])
    let source = try await tab.webView.evaluateJavaScript(
      "document.getElementById('raw-source').value")
    XCTAssertEqual(source as? String, "Private buffer\n")
    tab.discardEdits()
    XCTAssertEqual(human.last, .discarded)
    let afterDiscard = human
    tab.discardEdits()
    XCTAssertEqual(human, afterDiscard)
    XCTAssertEqual(try Data(contentsOf: fixture.url), changed)
    try FileManager.default.removeItem(at: fixture.url)
    XCTAssertNil(tab.currentSavedRevision)
  }

  func testUndoBackToBaselineAndUnicodeByteChangesHaveExactRevisions() async throws {
    let baseline = Data("Caf\u{e9}\n".utf8)
    let fixture = try DocumentHookFixture(data: baseline)
    defer { fixture.close() }
    var human: [DocumentHumanEdit] = []
    fixture.tab.onHumanEdit = { human.append($0) }
    try await enterEditor(fixture.tab)
    let decomposed = "Cafe\u{301}\n"
    try await setSource(decomposed, in: fixture.tab)
    _ = try await fixture.tab.liveDirtyState()
    XCTAssertEqual(human, [.edited(revision: digest(Data(decomposed.utf8)))])
    try await setSource("Caf\u{e9}\n", in: fixture.tab)
    _ = try await fixture.tab.liveDirtyState()
    XCTAssertFalse(fixture.tab.hasUnsavedEdits)
    XCTAssertEqual(human.last, .edited(revision: digest(baseline)))
    let saved = await fixture.tab.saveEdits()
    XCTAssertTrue(saved)
    XCTAssertEqual(human.last, .saved(revision: digest(baseline)))
  }

  func testActivityAndContentPreservingRenameDoNotHideExternalRevisions() async throws {
    let fixture = try DocumentHookFixture(data: Data("Baseline\n".utf8))
    defer { fixture.close() }
    let tab = fixture.tab
    var external: [String] = []
    tab.onExternalContentChange = { external.append($0) }
    tab.beginSessionActivity()
    let changed = Data("Agent or external writer\n".utf8)
    // Keep the inode for this rename test; atomic replacement observer rearming is separate.
    try changed.write(to: fixture.url)
    tab.forceRefresh()
    XCTAssertEqual(external, [digest(changed)])
    let renamed = fixture.directory.appendingPathComponent("renamed.md")
    try FileManager.default.moveItem(at: fixture.url, to: renamed)
    try await waitUntil { tab.fileURL == renamed.canonicalFileURL }
    XCTAssertEqual(tab.currentSavedRevision, digest(changed))
    XCTAssertEqual(external, [digest(changed)])
    let settled = Data("Settled\r\n".utf8)
    try settled.write(to: renamed, options: .atomic)
    tab.settleSessionActivity()
    XCTAssertEqual(external, [digest(changed), digest(settled)])
    XCTAssertEqual(tab.currentSavedRevision, digest(settled))
    XCTAssertEqual(tab.versions.last?.data, settled)
  }

  func testRenameCapturesUnreportedTextWithoutChangingItsSaveDestination() async throws {
    let saved = Data("Saved\n".utf8)
    let fixture = try DocumentHookFixture(data: saved)
    defer { fixture.close() }
    let tab = fixture.tab
    try await enterEditor(tab)
    var human: [DocumentHumanEdit] = []
    tab.onHumanEdit = { human.append($0) }
    try await setSource("Private edit", in: tab, postInput: false)
    XCTAssertFalse(tab.hasUnsavedEdits)

    let moved = fixture.directory.appendingPathComponent("moved.md")
    try FileManager.default.moveItem(at: fixture.url, to: moved)
    try await waitUntil { tab.fileURL == moved.canonicalFileURL && !tab.isTransitioning }
    XCTAssertTrue(tab.hasUnsavedEdits)
    XCTAssertTrue(tab.editConflict)
    let didSave = await tab.saveEdits()
    XCTAssertFalse(didSave)
    try await waitForJavaScript(
      tab.webView, "document.getElementById('raw-source').value === 'Private edit'")
    XCTAssertEqual(human, [.edited(revision: digest(Data("Private edit".utf8)))])
    XCTAssertEqual(try Data(contentsOf: moved), saved)
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.url.path))
  }

  func testCleanExitCannotRebindAnEditorAfterAnUnverifiedMove() async throws {
    for staleGeneration in [false, true] {
      let saved = Data("Original".utf8)
      let fixture = try DocumentHookFixture(data: saved)
      defer { fixture.close() }
      let tab = fixture.tab
      try await enterEditor(tab)
      if staleGeneration {
        _ = try await tab.webView.evaluateJavaScript(
          """
          window.realCapture = window.captureEditorSource;
          window.captureEditorSource = () => ({ ...window.realCapture(), generation: -1 }); true
          """)
      }
      let moved = fixture.directory.appendingPathComponent("moved.md")
      try FileManager.default.moveItem(at: fixture.url, to: moved)
      if !staleGeneration { try Data("Different saved bytes".utf8).write(to: moved) }
      try await waitUntil { tab.fileURL == moved.canonicalFileURL && !tab.isTransitioning }
      XCTAssertFalse(tab.hasUnsavedEdits)
      XCTAssertTrue(tab.editConflict)

      // A later matching read, clean exit, or second move must not adopt a new Save path.
      if staleGeneration {
        _ = try await tab.webView.evaluateJavaScript(
          "window.captureEditorSource = window.realCapture; true")
      } else {
        try saved.write(to: moved)
      }
      tab.forceRefresh()
      tab.setDisplayMode(.raw)
      try await waitUntil { tab.displayMode == .raw && !tab.isTransitioning }
      let last = fixture.directory.appendingPathComponent("last.md")
      try FileManager.default.moveItem(at: moved, to: last)
      try await waitUntil { tab.fileURL == last.canonicalFileURL && !tab.isTransitioning }
      let dirty = try await tab.liveDirtyState()
      XCTAssertTrue(dirty)
      try await enterEditor(tab)
      try await setSource("Private edit", in: tab, postInput: false)
      let didSave = await tab.saveEdits()
      XCTAssertFalse(didSave)
      XCTAssertTrue(tab.editConflict)
      XCTAssertEqual(try Data(contentsOf: last), saved)
    }
  }

  func testAnotherMoveOrPendingCloseInvalidatesEditorMoveVerification() async throws {
    for closing in [false, true] {
      let saved = Data("Saved".utf8)
      let fixture = try DocumentHookFixture(data: saved)
      defer { fixture.close() }
      let tab = fixture.tab
      try await enterEditor(tab)
      let first = fixture.directory.appendingPathComponent("first.md").canonicalFileURL
      let final =
        closing ? first : fixture.directory.appendingPathComponent("last.md").canonicalFileURL
      var attemptedSave: Task<Bool, Never>?
      tab.onMoveDocument = { [weak tab] _, destination in
        guard let tab, destination == first else { return }
        XCTAssertTrue(tab.isTransitioning)
        attemptedSave = Task { await tab.saveEdits() }
        if closing {
          tab.setTerminationPending(true)
        } else {
          do { try FileManager.default.moveItem(at: first, to: final) } catch {
            XCTFail("\(error)")
          }
        }
      }
      try FileManager.default.moveItem(at: fixture.url, to: first)
      try await waitUntil { tab.fileURL == final && !tab.isTransitioning }
      let didSave = await attemptedSave?.value
      XCTAssertEqual(didSave, false)
      XCTAssertTrue(tab.editConflict)
      if closing {
        try await waitForJavaScript(tab.webView, "document.getElementById('raw-source').readOnly")
        tab.setTerminationPending(false)
      }
      try await setSource("Private edit", in: tab, postInput: false)
      let retried = await tab.saveEdits()
      XCTAssertFalse(retried)
      XCTAssertEqual(try Data(contentsOf: final), saved)
    }
  }

  func testCloseCoordinatorSaveReportsCapturedHumanRevision() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("draft.md", "Saved\n")
    let workspace = WorkspaceController(suppressWindowPresentation: true)
    let document = workspace.open(git.root.appendingPathComponent("draft.md"), focus: false)
    defer {
      if let transaction = workspace.closeCoordinator.active {
        workspace.closeCoordinator.end(transaction)
      }
      document.finishClosing()
    }
    var human: [DocumentHumanEdit] = []
    var external: [String] = []
    document.tab.onHumanEdit = { human.append($0) }
    document.tab.onExternalContentChange = { external.append($0) }
    try await enterEditor(document.tab)
    try await setSource("Save on close\n", in: document.tab, postInput: false)
    let transaction = try XCTUnwrap(workspace.closeCoordinator.begin(documents: [document]))
    let prepared = await transaction.prepare { _ in .save }
    XCTAssertTrue(prepared)
    let revision = digest(Data("Save on close\n".utf8))
    XCTAssertEqual(human, [.edited(revision: revision), .saved(revision: revision)])
    document.tab.forceRefresh()
    try await Task.sleep(for: .milliseconds(400))  // Include delayed presenter/poll notifications.
    XCTAssertTrue(external.isEmpty)
    workspace.closeCoordinator.end(transaction)
  }

  private func digest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  private func enterEditor(_ tab: DocumentTab) async throws {
    try await waitForJavaScript(tab.webView, "typeof window.renderSource === 'function'")
    tab.setDisplayMode(.edit)
    try await waitForJavaScript(tab.webView, "!document.getElementById('raw-source').readOnly")
  }

  private func setSource(_ source: String, in tab: DocumentTab, postInput: Bool = true) async throws
  {
    let literal = String(decoding: try JSONEncoder().encode(source), as: UTF8.self)
    _ = try await tab.webView.evaluateJavaScript(
      """
      (() => {
        const raw = document.getElementById('raw-source');
        raw.value = \(literal);
        \(postInput ? "raw.dispatchEvent(new Event('input'));" : "")
        return true;
      })()
      """)
  }

  private func waitUntil(_ condition: () -> Bool) async throws {
    for _ in 0..<200 {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(25))
    }
    throw GitReviewError(message: "Document hook state timeout")
  }

  private func waitForJavaScript(_ view: WKWebView, _ source: String) async throws {
    for _ in 0..<200 {
      if (try? await view.evaluateJavaScript(source)) as? Bool == true { return }
      try await Task.sleep(for: .milliseconds(25))
    }
    throw GitReviewError(message: "Document hook WebKit timeout: \(source)")
  }
}

@MainActor
private struct DocumentHookFixture {
  let directory: URL
  let url: URL
  let tab: DocumentTab

  init(data: Data) throws {
    directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "document-hooks-\(UUID())")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    url = directory.appendingPathComponent("draft.md")
    try data.write(to: url)
    tab = DocumentTab(fileURL: url)
  }

  func close() {
    tab.prepareForClose()
    try? FileManager.default.removeItem(at: directory)
  }
}
