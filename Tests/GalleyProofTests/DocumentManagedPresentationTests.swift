import CryptoKit
import Foundation
import WebKit
import XCTest

@testable import GalleyProof

@MainActor
final class DocumentManagedPresentationTests: XCTestCase {
  func testInitialShellUsesHeldPresentationInEveryReadOnlyMode() async throws {
    for mode in [DocumentDisplayMode.preview, .raw, .changes] {
      let fixture = try ManagedDocumentFixture(source: "First title\n\nFirst body")
      defer { fixture.close() }
      let tab = fixture.tab
      try fixture.write("Held title\n\nHeld body")
      tab.forceRefresh()
      tab.setDisplayMode(mode)
      tab.managedPresentation = true
      // No suspension before these writes: WKNavigationDelegate has not rendered the shell yet.
      try fixture.write("Intermediate title\n\nIntermediate body")
      tab.forceRefresh()
      try fixture.write("Latest title\n\nLatest body")
      tab.forceRefresh()

      try await waitFor(tab, "\(visibleText(mode)).includes('Held body')")
      XCTAssertEqual(tab.label, "Held title")
      XCTAssertEqual(tab.selectedDiffDescription, "Version 1 → 2")
      XCTAssertTrue(tab.hasPendingPresentation)
      XCTAssertEqual(tab.versions.last?.data, Data("Latest title\n\nLatest body".utf8))

      tab.revealPendingPresentation()
      try await waitFor(tab, "\(visibleText(mode)).includes('Latest body')")
      XCTAssertEqual(tab.label, "Latest title")
      XCTAssertEqual(tab.selectedDiffDescription, "Version 3 → 4")
      XCTAssertFalse(tab.hasPendingPresentation)
    }
  }

  func testExternalCaptureAndSettlementDoNotRenderOrChangeSelection() async throws {
    for mode in [DocumentDisplayMode.preview, .raw, .changes] {
      let fixture = try ManagedDocumentFixture(source: "First title\n\nFirst body")
      defer { fixture.close() }
      let tab = fixture.tab
      try fixture.write("Held title\n\nHeld body")
      tab.forceRefresh()
      tab.setDisplayMode(mode)
      try await waitFor(tab, "\(visibleText(mode)).includes('Held body')")
      try await observeRendersAndSelectText(in: tab, mode: mode)
      let initialSelection = try await tab.webView.evaluateJavaScript(selection(mode))
      XCTAssertEqual(initialSelection as? String, mode == .changes ? "Held title" : "Held")
      tab.managedPresentation = true
      var external: [String] = []
      tab.onExternalContentChange = { external.append($0) }
      let selectedDate = tab.selectedDiffDate

      tab.beginSessionActivity()
      for source in ["Intermediate title\n\nIntermediate body", "Latest title\n\nLatest body"] {
        try fixture.write(source)
        tab.forceRefresh()
      }
      tab.settleSessionActivity()
      tab.forceRefresh()
      try await Task.sleep(for: .milliseconds(550))  // Include presenter and polling refreshes.
      let renders = try await tab.webView.evaluateJavaScript("window.__presentationCalls")
      let selected = try await tab.webView.evaluateJavaScript(selection(mode))
      XCTAssertEqual(renders as? Int, 0)
      XCTAssertEqual(selected as? String, mode == .changes ? "Held title" : "Held")
      XCTAssertEqual(tab.selectedDiffVersionIndex, 1)
      XCTAssertEqual(tab.selectedDiffDescription, "Version 1 → 2")
      XCTAssertEqual(tab.selectedDiffDate, selectedDate)
      XCTAssertFalse(tab.isSessionActivityActive)
      XCTAssertTrue(tab.hasPendingPresentation)
      XCTAssertEqual(
        external,
        [
          digest("Intermediate title\n\nIntermediate body"), digest("Latest title\n\nLatest body"),
        ])
      XCTAssertEqual(fixture.history.load(for: fixture.url)?.map(\.data), tab.versions.map(\.data))
      XCTAssertEqual(tab.versions.map(\.number), [1, 2, 3])

      // The reveal must read a write that has not yet reached a file notification.
      try fixture.write("Newest title\n\nNewest body")
      tab.revealPendingPresentation()
      try await waitFor(tab, "\(visibleText(mode)).includes('Newest body')")
      XCTAssertEqual(tab.selectedDiffDescription, "Version 3 → 4")
      XCTAssertEqual(external.last, digest("Newest title\n\nNewest body"))
      XCTAssertFalse(tab.hasPendingPresentation)
      let versions = tab.versions.map(\.id)
      tab.revealPendingPresentation()
      XCTAssertEqual(tab.versions.map(\.id), versions)
    }
  }

  func testHeldComparisonSurvivesHistoryPruningAndExplicitNavigation() async throws {
    let fixture = try ManagedDocumentFixture(source: "Title\n\nOne", maximumVersionCount: 3)
    defer { fixture.close() }
    let tab = fixture.tab
    for body in ["Two", "Three"] {
      try fixture.write("Title\n\n\(body)")
      tab.forceRefresh()
    }
    tab.setDisplayMode(.changes)
    tab.selectPreviousDiff()
    tab.managedPresentation = true
    let date = tab.selectedDiffDate
    for body in ["Four", "Five"] {
      try fixture.write("Title\n\n\(body)")
      tab.forceRefresh()
    }
    XCTAssertEqual(tab.versions.map(\.number), [3, 4, 5])
    XCTAssertNil(tab.selectedDiffVersionIndex)
    XCTAssertEqual(tab.selectedDiffDescription, "Version 1 → 2")
    XCTAssertEqual(tab.selectedDiffDate, date)
    try await waitFor(tab, "document.getElementById('diff-body').textContent.includes('Two')")

    tab.setDisplayMode(.raw)
    try await waitFor(tab, "document.getElementById('raw-source').value.includes('Three')")
    tab.setDisplayMode(.changes)
    try await waitFor(tab, "document.getElementById('diff-body').textContent.includes('Two')")
    XCTAssertFalse(tab.canSelectPreviousDiff)
    XCTAssertTrue(tab.canSelectNextDiff)
    tab.selectNextDiff()
    XCTAssertEqual(tab.selectedDiffDescription, "Version 3 → 4")
    tab.forceRefresh()
    XCTAssertEqual(tab.selectedDiffDescription, "Version 3 → 4")
    XCTAssertTrue(tab.hasPendingPresentation)
    tab.revealPendingPresentation()
    XCTAssertEqual(tab.selectedDiffDescription, "Version 4 → 5")
    XCTAssertEqual(fixture.history.load(for: fixture.url)?.map(\.number), [3, 4, 5])
  }

  func testWorkingComparisonRemainsRenderableAfterSettlement() async throws {
    let fixture = try ManagedDocumentFixture(source: "Title\n\nBaseline")
    defer { fixture.close() }
    let tab = fixture.tab
    tab.managedPresentation = true
    tab.beginSessionActivity()
    try fixture.write("Title\n\nWorking text")
    tab.forceRefresh()
    tab.revealPendingPresentation()  // A human can explicitly inspect a working revision.
    tab.setDisplayMode(.changes)
    try await waitFor(
      tab, "document.getElementById('diff-body').textContent.includes('Working text')")
    XCTAssertEqual(tab.selectedDiffDescription, "Version 1 → Working")

    try fixture.write("Title\n\nSettled text")
    tab.settleSessionActivity()
    XCTAssertTrue(tab.hasPendingPresentation)
    XCTAssertTrue(tab.isShowingWorkingDiff)
    XCTAssertEqual(tab.selectedDiffDescription, "Version 1 → Working")
    XCTAssertNil(tab.selectedDiffDate)
    tab.setDisplayMode(.raw)
    try await waitFor(tab, "document.getElementById('raw-source').value.includes('Working text')")
    tab.setDisplayMode(.changes)
    try await waitFor(
      tab, "document.getElementById('diff-body').textContent.includes('Working text')")
    tab.selectNextDiff()
    XCTAssertEqual(tab.selectedDiffDescription, "Version 1 → 2")
    try await waitFor(
      tab, "document.getElementById('diff-body').textContent.includes('Settled text')")
    tab.revealPendingPresentation()
    XCTAssertFalse(tab.isShowingWorkingDiff)
    XCTAssertFalse(tab.hasPendingPresentation)
  }

  func testDirtyEditorAndHumanHooksSurviveHeldChangesRevealAndDiscard() async throws {
    let fixture = try ManagedDocumentFixture(source: "Title\n\nSaved body")
    defer { fixture.close() }
    let tab = fixture.tab
    var human: [DocumentHumanEdit] = []
    var external: [String] = []
    tab.onHumanEdit = { human.append($0) }
    tab.onExternalContentChange = { external.append($0) }
    tab.managedPresentation = true
    try await enterEditor(tab)
    try await setEditorSource("Title\n\nHuman buffer", in: tab)
    _ = try await tab.liveDirtyState()
    tab.beginSessionActivity()
    try fixture.write("Title\n\nAgent body")
    tab.forceRefresh()
    tab.settleSessionActivity()
    XCTAssertTrue(tab.canBeginEditing)
    XCTAssertTrue(tab.editConflict)
    try await waitFor(tab, "!document.getElementById('raw-source').readOnly")

    tab.setDisplayMode(.preview)
    try await waitFor(
      tab, "document.getElementById('content').textContent.includes('Human buffer')")
    tab.setDisplayMode(.raw)
    try await waitFor(tab, "document.getElementById('raw-source').value.includes('Saved body')")
    tab.setDisplayMode(.edit)
    try await waitFor(tab, "document.getElementById('raw-source').value.includes('Human buffer')")
    _ = try await tab.webView.evaluateJavaScript(
      "document.getElementById('raw-source').setSelectionRange(7, 12)")
    tab.revealPendingPresentation()
    let source = try await tab.webView.evaluateJavaScript(
      "document.getElementById('raw-source').value")
    let selected = try await tab.webView.evaluateJavaScript(selection(.raw))
    XCTAssertEqual(source as? String, "Title\n\nHuman buffer")
    XCTAssertEqual(selected as? String, "Human")
    XCTAssertFalse(tab.hasPendingPresentation)
    XCTAssertTrue(tab.hasUnsavedEdits)
    XCTAssertTrue(tab.editConflict)
    let saved = await tab.saveEdits()
    XCTAssertFalse(saved)
    XCTAssertEqual(human, [.edited(revision: digest("Title\n\nHuman buffer"))])
    XCTAssertEqual(external, [digest("Title\n\nAgent body")])
    tab.discardEdits()
    try await waitFor(tab, "document.getElementById('content').textContent.includes('Agent body')")
    XCTAssertEqual(human.last, .discarded)
    XCTAssertFalse(tab.hasUnsavedEdits)
    XCTAssertFalse(tab.editConflict)
    XCTAssertEqual(try String(contentsOf: fixture.url, encoding: .utf8), "Title\n\nAgent body")
  }

  func testUnreportedEditorInputRemainsEditableAfterSettlementAndReveal() async throws {
    let fixture = try ManagedDocumentFixture(source: "Title\n\nBaseline")
    defer { fixture.close() }
    let tab = fixture.tab
    tab.managedPresentation = true
    try await enterEditor(tab)
    _ = try await tab.webView.evaluateJavaScript(
      "document.getElementById('raw-source').value = 'Unreported buffer'")
    XCTAssertFalse(tab.hasUnsavedEdits)
    tab.beginSessionActivity()
    try fixture.write("Title\n\nExternal")
    tab.settleSessionActivity()
    XCTAssertTrue(tab.hasPendingPresentation)
    XCTAssertFalse(tab.canBeginEditing)
    try await waitFor(tab, "!document.getElementById('raw-source').readOnly")
    tab.revealPendingPresentation()
    try await waitFor(tab, "document.getElementById('raw-source').value === 'Unreported buffer'")
    let dirty = try await tab.liveDirtyState()
    XCTAssertTrue(dirty)
    XCTAssertTrue(tab.hasUnsavedEdits)
    XCTAssertTrue(tab.editConflict)
    let saved = await tab.saveEdits()
    XCTAssertFalse(saved)
  }

  func testRevealedReadErrorCanRecoverWithoutReplacingTheLiveEditor() async throws {
    let fixture = try ManagedDocumentFixture(source: "Title\n\nBaseline")
    defer { fixture.close() }
    let tab = fixture.tab
    tab.managedPresentation = true
    try await enterEditor(tab)
    try await setEditorSource("Human buffer", in: tab)
    _ = try await tab.liveDirtyState()
    try FileManager.default.removeItem(at: fixture.url)
    tab.forceRefresh()
    tab.revealPendingPresentation()
    try await waitFor(tab, "!document.getElementById('render-error').hidden")
    try fixture.write("Title\n\nBaseline")
    tab.forceRefresh()
    XCTAssertTrue(tab.hasPendingPresentation)
    tab.revealPendingPresentation()
    try await waitFor(tab, "document.getElementById('render-error').hidden")
    let source = try await tab.webView.evaluateJavaScript(
      "document.getElementById('raw-source').value")
    XCTAssertEqual(source as? String, "Human buffer")
    XCTAssertTrue(tab.hasUnsavedEdits)
    XCTAssertFalse(tab.editConflict)
    try await waitFor(tab, "!document.getElementById('raw-source').readOnly")
    let saved = await tab.saveEdits()
    XCTAssertTrue(saved)
  }

  func testRestoredHistoryAndShellReloadUseTheHeldComparison() async throws {
    let fixture = try ManagedDocumentFixture(source: "Title\n\nOriginal")
    defer { fixture.close() }
    try fixture.write("Title\n\nRestored")
    fixture.tab.forceRefresh()
    let restored = DocumentTab(fileURL: fixture.url, historyStore: fixture.history)
    defer { restored.prepareForClose() }
    restored.managedPresentation = true
    restored.setDisplayMode(.changes)
    try fixture.write("Title\n\nNewest")
    restored.forceRefresh()
    try await waitFor(
      restored, "document.getElementById('diff-body').textContent.includes('Restored')")
    XCTAssertEqual(restored.selectedDiffDescription, "Version 1 → 2")
    _ = try await restored.webView.evaluateJavaScript("window.__oldShell = true")
    restored.webView.reload()
    try await waitFor(
      restored,
      "window.__oldShell === undefined && document.getElementById('diff-body').textContent.includes('Restored')"
    )
    XCTAssertTrue(restored.hasPendingPresentation)
    restored.revealPendingPresentation()
    try await waitFor(
      restored, "document.getElementById('diff-body').textContent.includes('Newest')")
    XCTAssertEqual(restored.selectedDiffDescription, "Version 2 → 3")
  }

  func testCleanExitReconcilesOnlyTheVisibleReadableSavedState() async throws {
    let fixture = try ManagedDocumentFixture(source: "Original")
    defer { fixture.close() }
    let tab = fixture.tab
    for managed in [false, true] {
      tab.managedPresentation = managed
      try await enterEditor(tab)
      let latest = "Latest \(managed)"
      try fixture.write(latest)
      tab.forceRefresh()
      XCTAssertTrue(tab.editConflict)
      tab.setDisplayMode(.raw)
      try await waitUntil { tab.displayMode == .raw && !tab.isTransitioning }
      if managed {
        let dirty = try await tab.liveDirtyState()
        XCTAssertTrue(dirty, "The latest bytes have not been presented yet")
        tab.revealPendingPresentation()
      }
      let dirty = try await tab.liveDirtyState()
      XCTAssertFalse(dirty)
      try await waitFor(tab, "document.getElementById('raw-source').value === '\(latest)'")
    }

    try await enterEditor(tab)
    try FileManager.default.removeItem(at: fixture.url)
    tab.revealPendingPresentation()
    XCTAssertNotNil(tab.readError)
    tab.setDisplayMode(.raw)
    try await waitUntil { tab.displayMode == .raw && !tab.isTransitioning }
    let dirty = try await tab.liveDirtyState()
    XCTAssertTrue(dirty, "Clean text is not proof of a readable saved file")
  }

  func testShowLatestAndCleanExitAllowFeedbackWithoutDiscard() async throws {
    let fixture = try WorkspaceReviewBridgeTests.Fixture()
    defer { fixture.dispose() }
    let owner = try await fixture.present()
    let review = try XCTUnwrap(fixture.workspace.reviews[owner.id])
    let tab = try XCTUnwrap(review.bodyDocument?.tab)
    try await enterEditor(tab)
    try Data("External saved version".utf8).write(to: fixture.draft)
    tab.forceRefresh()
    XCTAssertTrue(tab.hasPendingPresentation)
    tab.revealPendingPresentation()
    tab.setDisplayMode(.raw)
    try await waitUntil { tab.displayMode == .raw && !tab.isTransitioning }

    let check = await fixture.workspace.handleDirtyCheck(
      ControlRequest(
        command: .checkDirty, path: fixture.draft.path,
        protocolVersion: ControlEndpoint.protocolVersion))
    XCTAssertTrue(check.ok)
    XCTAssertEqual(check.dirty, false)
    let feedback = review.presentationModel
    feedback.draft.text = "Question about the saved version"
    try await waitUntil { feedback.submissionEnabled }
    feedback.submit()
    try await waitUntil { !feedback.isSubmitting }
    let batch = try XCTUnwrap(feedback.batches.last)
    XCTAssertTrue(batch.text.contains("Question about the saved version"))
    XCTAssertEqual(batch.recipientSessionID, fixture.session)
  }

  func testCleanEditorEntryRequiresExplicitLatestAndSavesTheNewBaseline() async throws {
    let fixture = try ManagedDocumentFixture(source: "Title\n\nOriginal")
    defer { fixture.close() }
    let tab = fixture.tab
    tab.managedPresentation = true
    try await enterEditor(tab)
    tab.setDisplayMode(.preview)
    try await waitUntil { tab.displayMode == .preview && !tab.isTransitioning }
    try fixture.write("Title\n\nNew saved body")
    // Entry itself checks disk, even before the observer notices the new content.
    tab.setDisplayMode(.edit)
    XCTAssertEqual(tab.displayMode, .preview)
    XCTAssertTrue(tab.hasPendingPresentation)
    XCTAssertFalse(tab.canBeginEditing)
    XCTAssertTrue(tab.editActionHelp.contains("Show latest"))
    tab.revealPendingPresentation()
    try await waitFor(
      tab, "document.getElementById('content').textContent.includes('New saved body')")
    try await enterEditor(tab)
    try await waitFor(tab, "document.getElementById('raw-source').value.includes('New saved body')")
    try await setEditorSource("Title\n\nHuman save", in: tab)
    let saved = await tab.saveEdits()
    XCTAssertTrue(saved)
    XCTAssertFalse(tab.editConflict)
    XCTAssertFalse(tab.hasPendingPresentation)
    XCTAssertEqual(try String(contentsOf: fixture.url, encoding: .utf8), "Title\n\nHuman save")
  }

  func testHumanSaveWhileHeldPresentsItsOwnBytesWithoutAnExternalCallback() async throws {
    let original = "Title\n\nOriginal"
    let fixture = try ManagedDocumentFixture(source: original)
    defer { fixture.close() }
    let tab = fixture.tab
    tab.managedPresentation = true
    var external: [String] = []
    var human: [DocumentHumanEdit] = []
    tab.onExternalContentChange = { external.append($0) }
    tab.onHumanEdit = { human.append($0) }
    try await enterEditor(tab)
    try await setEditorSource("Title\n\nHuman save", in: tab)
    _ = try await tab.liveDirtyState()
    tab.beginSessionActivity()
    for source in ["Title\n\nExternal temporary", original] {
      try fixture.write(source)
      tab.forceRefresh()
    }
    XCTAssertTrue(tab.hasPendingPresentation)
    XCTAssertFalse(tab.editConflict)
    tab.setDisplayMode(.preview)
    try await waitUntil { tab.displayMode == .preview && !tab.isTransitioning }
    let saved = await tab.saveEdits()
    XCTAssertTrue(saved)
    XCTAssertFalse(tab.hasPendingPresentation)
    XCTAssertEqual(tab.selectedDiffDescription, "Version 1 → Working")
    tab.setDisplayMode(.raw)
    try await waitFor(tab, "document.getElementById('raw-source').value.includes('Human save')")
    tab.settleSessionActivity()
    XCTAssertEqual(tab.versions.last?.data, Data("Title\n\nHuman save".utf8))
    XCTAssertTrue(tab.hasPendingPresentation)
    tab.revealPendingPresentation()
    XCTAssertEqual(tab.selectedDiffDescription, "Version 1 → 2")
    XCTAssertEqual(external, [digest("Title\n\nExternal temporary"), digest(original)])
    XCTAssertEqual(
      human,
      [
        .edited(revision: digest("Title\n\nHuman save")),
        .saved(revision: digest("Title\n\nHuman save")),
      ])
  }

  func testDiscardExplicitlyRevealsHeldSavedContent() async throws {
    let fixture = try ManagedDocumentFixture(source: "Title\n\nSaved")
    defer { fixture.close() }
    let tab = fixture.tab
    tab.managedPresentation = true
    try await enterEditor(tab)
    try await setEditorSource("Title\n\nDiscard me", in: tab)
    _ = try await tab.liveDirtyState()
    try fixture.write("Title\n\nLatest saved")
    tab.forceRefresh()
    XCTAssertTrue(tab.hasPendingPresentation)
    tab.discardEdits()
    try await waitFor(
      tab, "document.getElementById('content').textContent.includes('Latest saved')")
    XCTAssertFalse(tab.hasPendingPresentation)
    XCTAssertFalse(tab.hasUnsavedEdits)
    XCTAssertEqual(tab.selectedDiffDescription, "Version 1 → 2")
  }

  func testReadErrorsAndRecoveryAreDeferredAndRevealRechecksDisk() async throws {
    let fixture = try ManagedDocumentFixture(source: "Title\n\nHeld body")
    defer { fixture.close() }
    let tab = fixture.tab
    try await waitFor(tab, "document.getElementById('content').textContent.includes('Held body')")
    try await observeRendersAndSelectText(in: tab, mode: .preview)
    tab.managedPresentation = true
    try FileManager.default.removeItem(at: fixture.url)
    tab.forceRefresh()
    XCTAssertNotNil(tab.readError)
    XCTAssertTrue(tab.hasPendingPresentation)
    try await waitFor(
      tab, "window.__presentationCalls === 0 && document.getElementById('render-error').hidden")
    let selected = try await tab.webView.evaluateJavaScript(selection(.preview))
    XCTAssertEqual(selected as? String, "Held")

    tab.revealPendingPresentation()
    try await waitFor(tab, "!document.getElementById('render-error').hidden")
    XCTAssertFalse(tab.hasPendingPresentation)
    XCTAssertFalse(tab.canBeginEditing)
    try fixture.write("Title\n\nRecovered")
    tab.forceRefresh()
    XCTAssertNil(tab.readError)
    XCTAssertTrue(tab.hasPendingPresentation)
    try await waitFor(
      tab,
      "!document.getElementById('render-error').hidden && document.getElementById('content').textContent.includes('Held body')"
    )
    try fixture.write("Title\n\nNewest recovery")
    tab.revealPendingPresentation()
    try await waitFor(
      tab,
      "document.getElementById('render-error').hidden && document.getElementById('content').textContent.includes('Newest recovery')"
    )
    XCTAssertFalse(tab.hasPendingPresentation)
    XCTAssertTrue(tab.canBeginEditing)
  }

  func testMissingInitialFileAndManagedAssociationHoldUpdatesUntilRevealed() async throws {
    let fixture = try ManagedDocumentFixture(source: nil)
    defer { fixture.close() }
    let tab = fixture.tab
    XCTAssertNotNil(tab.readError)
    tab.managedPresentation = true
    try fixture.write("Title\n\nNew file")
    tab.forceRefresh()
    try await waitFor(tab, "!document.getElementById('render-error').hidden")
    let text = try await tab.webView.evaluateJavaScript(
      "document.getElementById('content').textContent")
    XCTAssertFalse((text as? String ?? "").contains("New file"))
    tab.revealPendingPresentation()
    tab.associate(withSessionID: "managed", activityActive: true)
    try await waitFor(tab, "document.getElementById('content').textContent.includes('New file')")
    try fixture.write("Title\n\nLatest new file")
    tab.settleSessionActivity()
    XCTAssertTrue(tab.hasPendingPresentation)
    try await waitFor(
      tab, "!document.getElementById('content').textContent.includes('Latest new file')")
    tab.revealPendingPresentation()
    try await waitFor(
      tab, "document.getElementById('content').textContent.includes('Latest new file')")
    XCTAssertEqual(tab.versions.map(\.number), [1, 2])
  }

  func testDetachReturnsToLiveUpdatesWithoutReplacingWebViewOrDirtyEditor() async throws {
    let fixture = try ManagedDocumentFixture(source: "Title\n\nBaseline")
    defer { fixture.close() }
    let tab = fixture.tab
    let webView = tab.webView
    let container = tab.findContainer
    tab.managedPresentation = true
    try await enterEditor(tab)
    try await setEditorSource("Title\n\nKeep buffer", in: tab)
    _ = try await tab.liveDirtyState()
    try fixture.write("Title\n\nHeld external")
    tab.forceRefresh()
    tab.managedPresentation = false
    XCTAssertTrue(tab.webView === webView)
    XCTAssertTrue(tab.findContainer === container)
    XCTAssertFalse(tab.hasPendingPresentation)
    XCTAssertTrue(tab.hasUnsavedEdits)
    let source = try await tab.webView.evaluateJavaScript(
      "document.getElementById('raw-source').value")
    XCTAssertEqual(source as? String, "Title\n\nKeep buffer")
    tab.setDisplayMode(.raw)
    try await waitFor(tab, "document.getElementById('raw-source').value.includes('Held external')")
    try fixture.write("Title\n\nStandalone latest")
    tab.forceRefresh()
    try await waitFor(
      tab, "document.getElementById('raw-source').value.includes('Standalone latest')")
    XCTAssertFalse(tab.hasPendingPresentation)
    tab.setDisplayMode(.edit)
    try await waitFor(tab, "document.getElementById('raw-source').value.includes('Keep buffer')")
  }

  private func visibleText(_ mode: DocumentDisplayMode) -> String {
    switch mode {
    case .preview: "document.getElementById('content').textContent"
    case .raw, .edit: "document.getElementById('raw-source').value"
    case .changes: "document.getElementById('diff-body').textContent"
    }
  }

  private func selection(_ mode: DocumentDisplayMode) -> String {
    mode == .raw || mode == .edit
      ? "(() => { const raw = document.getElementById('raw-source'); return raw.value.slice(raw.selectionStart, raw.selectionEnd); })()"
      : "getSelection().toString()"
  }

  private func observeRendersAndSelectText(in tab: DocumentTab, mode: DocumentDisplayMode)
    async throws
  {
    let target = mode == .changes ? "diff-body" : "content"
    let selectText =
      mode == .raw
      ? "const raw = document.getElementById('raw-source'); const start = raw.value.indexOf('Held'); raw.setSelectionRange(start, start + 4);"
      : mode == .changes
        ? """
        const cell = [...document.querySelectorAll('.diff-source')].find(cell => cell.textContent.includes('Held title'));
        const range = document.createRange();
        range.selectNodeContents(cell);
        getSelection().removeAllRanges(); getSelection().addRange(range);
        """
        : """
        const walker = document.createTreeWalker(document.getElementById('\(target)'), NodeFilter.SHOW_TEXT);
        let node;
        while ((node = walker.nextNode())) {
          const start = node.textContent.indexOf('Held');
          if (start < 0) continue;
          const range = document.createRange();
          range.setStart(node, start); range.setEnd(node, start + 4);
          getSelection().removeAllRanges(); getSelection().addRange(range);
          break;
        }
        """
    _ = try await tab.webView.evaluateJavaScript(
      """
      (() => {
        window.__presentationCalls = 0;
        for (const name of ['renderDocument', 'renderSource', 'renderDiff', 'showReadError']) {
          const original = window[name];
          window[name] = (...args) => { window.__presentationCalls++; return original(...args); };
        }
        \(selectText)
        return true;
      })()
      """)
  }

  private func enterEditor(_ tab: DocumentTab) async throws {
    try await waitFor(tab, "typeof window.renderSource === 'function'")
    tab.setDisplayMode(.edit)
    try await waitFor(tab, "!document.getElementById('raw-source').readOnly")
  }

  private func setEditorSource(_ source: String, in tab: DocumentTab) async throws {
    let literal = String(decoding: try JSONEncoder().encode(source), as: UTF8.self)
    _ = try await tab.webView.evaluateJavaScript(
      """
      (() => {
        const raw = document.getElementById('raw-source');
        raw.value = \(literal);
        raw.dispatchEvent(new Event('input'));
        return true;
      })()
      """)
  }

  private func digest(_ source: String) -> String {
    SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  private func waitFor(_ tab: DocumentTab, _ script: String) async throws {
    for _ in 0..<200 {
      if (try? await tab.webView.evaluateJavaScript(script)) as? Bool == true { return }
      try await Task.sleep(for: .milliseconds(25))
    }
    XCTFail("WebKit condition timed out: \(script)")
    throw DocumentEditError.unavailable
  }

  private func waitUntil(_ condition: () -> Bool) async throws {
    for _ in 0..<200 {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(25))
    }
    XCTFail("Document state timed out")
    throw DocumentEditError.unavailable
  }
}

@MainActor
private struct ManagedDocumentFixture {
  let directory: URL
  let url: URL
  let history: DocumentHistoryStore
  let tab: DocumentTab

  init(source: String?, maximumVersionCount: Int = 20) throws {
    directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "managed-document-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    // A managed document with a title line but no issue/PR posting identity.
    url = directory.appendingPathComponent("review-notes--body.md")
    if let source { try source.write(to: url, atomically: true, encoding: .utf8) }
    history = DocumentHistoryStore(
      directoryURL: directory.appendingPathComponent("history"),
      maximumVersionCount: maximumVersionCount)
    tab = DocumentTab(fileURL: url, historyStore: history)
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
