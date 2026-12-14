import AppKit
import SwiftUI
import WebKit
import XCTest

@testable import GalleyProof

@MainActor
final class WorkspaceWindowUITests: XCTestCase {
  func testOuterLayoutMatchesAcrossCodeAndDocumentOnlyReviewsAndStatusChanges() async throws {
    try await checkOuterLayout(tabbed: false)
  }

  func testLocalDesktopTabSwitchPreservesOuterLayout() async throws {
    try await checkOuterLayout(tabbed: true)
  }

  private func checkOuterLayout(tabbed: Bool) async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("file.txt", "before\n")
    try git.commit("base")
    try git.write("file.txt", "after\n")
    try git.commit("target")
    let repository = try GitReviewRepository.discover(at: git.root)
    let store = ReviewMetadataStore(directory: git.root.appendingPathComponent(".git/review"))
    let code = ReviewWorkspaceWindow(
      root: git.root, repository: repository, store: store,
      suppressWindowPresentation: true)
    let documents = ReviewWorkspaceWindow(
      root: nil, id: "documents", title: "Document review",
      store: store, suppressWindowPresentation: true)
    defer {
      code.finishClosing()
      documents.finishClosing()
    }
    let codeWindow = try XCTUnwrap(code.window)
    let documentWindow = try XCTUnwrap(documents.window)
    if tabbed { try XCTUnwrap(codeWindow.tabGroup).addWindow(documentWindow) }
    let retainedModel = try XCTUnwrap(code.model)
    let retainedWebView = retainedModel.webView
    code.presentationModel.recovery = [
      WorkspaceRecovery(
        id: "pending", actor: .pi,
        message: "Waiting for Pi to process and acknowledge your saved revisions.",
        tone: .progress, action: .feedback)
    ]
    documents.presentationModel.draft.text = "Keep private document feedback"
    let active = NSApplication.shared.isActive
    for width: CGFloat in [1420, 900, 1420] {
      for feedback in [false, true] {
        code.presentationModel.showing = feedback
        documents.presentationModel.showing = feedback
        code.focus(activate: false)
        let size = NSSize(width: width, height: 780)
        codeWindow.setContentSize(size)
        codeWindow.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(40))
        let withCode = try outerFrames(code)
        documents.focus(activate: false)
        // Only the tabbed case relies on AppKit transferring the size to the new tab.
        if !tabbed { documentWindow.setContentSize(size) }
        documentWindow.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(try outerFrames(documents), withCode)
        XCTAssertEqual(documents.presentationModel.draft.text, "Keep private document feedback")
        XCTAssertTrue(code.model === retainedModel)
        XCTAssertTrue(code.model?.webView === retainedWebView)
        XCTAssertEqual(code.presentationModel.showing, feedback)
        XCTAssertEqual(documents.presentationModel.showing, feedback)
      }
    }
    let beforeStatus = try outerFrames(documents)
    for recovery in [code.presentationModel.recovery, []] {
      documents.presentationModel.recovery = recovery
      documents.presentationModel.receipt = recovery.isEmpty ? "Feedback sent to Pi" : nil
      documentWindow.contentView?.layoutSubtreeIfNeeded()
      try await Task.sleep(for: .milliseconds(40))
      XCTAssertEqual(try outerFrames(documents), beforeStatus)
    }
    documents.presentationModel.receipt = nil
    documentWindow.contentView?.layoutSubtreeIfNeeded()
    try await Task.sleep(for: .milliseconds(40))
    XCTAssertEqual(try outerFrames(documents), beforeStatus)
    XCTAssertEqual(NSApplication.shared.isActive, active)
    for window in [codeWindow, documentWindow] {
      XCTAssertEqual(window.animationBehavior, .none)
      XCTAssertEqual(window.alphaValue, 0)
      XCTAssertFalse(window.isKeyWindow)
    }
  }

  private func outerFrames(_ review: ReviewWorkspaceWindow) throws -> [NSRect] {
    let host = try XCTUnwrap(review.window?.contentViewController)
    host.view.layoutSubtreeIfNeeded()
    let toolbar = try XCTUnwrap(review.window?.toolbar)
    XCTAssertEqual(toolbar.items.map(\.itemIdentifier), [.workspaceTarget, .reviewStatus])
    XCTAssertTrue(review.window?.tab.accessoryView is NSHostingView<WorkspaceTargetBadge>)
    let tabs = try XCTUnwrap(
      host.children.compactMap { $0 as? NSHostingController<WorkspaceDocumentTabs> }.first)
    XCTAssertEqual(tabs.view.frame.height, ReviewWorkspaceWindow.documentTabsHeight)
    let body = try XCTUnwrap(review.tabView.superview as? WorkspaceContentView)
    body.layoutSubtreeIfNeeded()
    XCTAssertEqual(
      tabs.rootView.showsReviewActions,
      !review.isCodeSelected || review.model == nil || body.readingView.isHidden)
    return [tabs.view, body, body.readingView, body.feedbackView].map {
      $0.convert($0.bounds, to: host.view)
    }
  }

  func testDocumentOnlyIdentityOverviewAndSuppressedPresentation() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let review = ReviewWorkspaceWindow(
      root: nil, id: "document-review", title: "Proposal review",
      store: ReviewMetadataStore(directory: directory.appendingPathComponent("unused-metadata")),
      suppressWindowPresentation: true)
    defer { review.finishClosing() }
    let primary = try XCTUnwrap(review.tabView.tabViewItems.first)
    let primaryView = primary.view
    XCTAssertEqual(review.id, "document-review")
    XCTAssertNil(review.root)
    XCTAssertEqual(primary.label, "Overview")
    XCTAssertTrue(review.isPrimarySelected)
    XCTAssertFalse(review.isCodeSelected)
    XCTAssertNil(review.state.selectedDraftPath)
    XCTAssertNil(review.model)
    XCTAssertNil(review.unavailableReason)
    review.retryRepository()
    XCTAssertNil(review.model)
    XCTAssertNil(review.unavailableReason)
    XCTAssertFalse(
      FileManager.default.fileExists(
        atPath: directory.appendingPathComponent("unused-metadata").path))
    review.setTitle("Updated proposal")
    XCTAssertEqual(review.id, "document-review")
    XCTAssertEqual(review.workspaceTitle, "Updated proposal")
    XCTAssertEqual(review.window?.title, "Updated proposal")
    XCTAssertTrue(primary.view === primaryView)
    XCTAssertEqual(review.session().id, "document-review")
    XCTAssertEqual(review.session().title, "Updated proposal")
    XCTAssertNil(review.session().root)
    let active = NSApplication.shared.isActive
    review.focus()
    review.focus(activate: false)
    XCTAssertEqual(NSApplication.shared.isActive, active)
    XCTAssertEqual(review.window?.isVisible, false)
    XCTAssertEqual(review.window?.isKeyWindow, false)
    XCTAssertEqual(review.window?.alphaValue, 0)

    let generated = ReviewWorkspaceWindow(root: nil, suppressWindowPresentation: true)
    defer { generated.finishClosing() }
    XCTAssertFalse(generated.id.isEmpty)
    XCTAssertEqual(generated.id, generated.session().id)
    XCTAssertNotEqual(generated.id, review.id)
  }

  func testAttachmentTransactionsRetainLiveEditorsSelectionAndTabIdentity() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let review = ReviewWorkspaceWindow(root: nil, suppressWindowPresentation: true)
    defer { review.finishClosing() }
    let first = try document("first.md", in: directory)
    let second = try document("second.md", in: directory)
    defer {
      first.finishClosing()
      second.finishClosing()
    }
    review.addDocument(first, role: .body, focus: true)
    review.addDocument(second, role: .draft, focus: false)
    let primary = try XCTUnwrap(review.tabView.tabViewItems.first)
    let selected = try XCTUnwrap(review.tabView.selectedTabViewItem)
    let editor = first.tab.webView
    let host = first.contentController
    try await waitForJavaScript(editor, "typeof window.renderSource === 'function'")
    first.tab.setDisplayMode(.edit)
    try await waitForJavaScript(editor, "!document.getElementById('raw-source').readOnly")
    _ = try await editor.evaluateJavaScript(
      """
      window.workspaceIdentity = 'retained';
      const source = document.getElementById('raw-source');
      source.value = 'Keep this unsaved feedback';
      source.dispatchEvent(new Event('input', {bubbles:true}));
      source.setSelectionRange(3, 9);
      true
      """)
    try await waitUntil { first.tab.hasUnsavedEdits }
    try await waitUntil {
      review.presentationModel.documents.first { $0.path == first.fileURL.path }?.unsaved == true
    }
    XCTAssertTrue(
      review.presentationModel.documents.first?.accessibleTitle.contains("Unsaved edits") == true)
    let layout = try XCTUnwrap(review.tabView.superview as? WorkspaceContentView)
    review.window?.setContentSize(NSSize(width: 900, height: 620))
    review.presentationModel.showing = true
    review.window?.contentView?.layoutSubtreeIfNeeded()
    layout.layoutSubtreeIfNeeded()
    XCTAssertTrue(layout.readingView.isHidden)
    XCTAssertTrue(first.containsOwnWebView)
    review.presentationModel.showing = false
    layout.layoutSubtreeIfNeeded()
    XCTAssertFalse(layout.readingView.isHidden)
    var selections = 0
    review.onSelectionChange = { _, _ in selections += 1 }
    review.setAttachmentRole(path: first.fileURL.path, role: .draft)
    review.setAttachmentRole(path: second.fileURL.path, role: .body)
    review.setAttachmentOrder([second.fileURL.path, first.fileURL.path])
    review.setAttachmentOrder([first.fileURL.path, second.fileURL.path])
    XCTAssertEqual(review.state.drafts.map(\.role), [.draft, .body])
    review.setAttachmentOrder([second.fileURL.path, first.fileURL.path])
    review.addDocument(first, role: .draft, focus: false)
    review.setAttachmentOrder(["unknown", second.fileURL.path, second.fileURL.path])
    XCTAssertEqual(review.drafts.map(\.document.fileURL), [second.fileURL, first.fileURL])
    XCTAssertEqual(review.state.drafts.map(\.path), [second.fileURL.path, first.fileURL.path])
    XCTAssertTrue(review.bodyDocument === second)
    XCTAssertTrue(review.selectedDocument === first)
    XCTAssertTrue(review.tabView.selectedTabViewItem === selected)
    XCTAssertTrue(review.tabView.tabViewItems.first === primary)
    XCTAssertTrue(first.tab.webView === editor)
    XCTAssertTrue(first.contentController === host)
    XCTAssertTrue(first.containsOwnWebView)
    XCTAssertEqual(selections, 0)
    XCTAssertEqual(review.tabView.tabViewItems.count, review.drafts.count + 1)
    let sentinel = try await editor.evaluateJavaScript("window.workspaceIdentity") as? String
    let source =
      try await editor.evaluateJavaScript("document.getElementById('raw-source').value") as? String
    let selection =
      try await editor.evaluateJavaScript(
        "[document.getElementById('raw-source').selectionStart, document.getElementById('raw-source').selectionEnd]"
      ) as? [Int]
    XCTAssertEqual(sentinel, "retained")
    XCTAssertEqual(source, "Keep this unsaved feedback")
    XCTAssertEqual(selection, [3, 9])
    // A failed attachment retry cannot replace an already-live editor with an error view.
    review.showUnavailableAttachment(
      ReviewDraftSession(path: first.fileURL.path, role: .draft), error: "Unavailable")
    XCTAssertTrue(selected.view === host.view)
    review.removeDocument(second)
    XCTAssertTrue(review.selectedDocument === first)
    XCTAssertTrue(first.tab.hasUnsavedEdits)
    first.finishClosing()
    XCTAssertTrue(review.isPrimarySelected)
    XCTAssertFalse(review.isCodeSelected)
    XCTAssertTrue(review.tabView.selectedTabViewItem === primary)
    XCTAssertNil(review.state.selectedDraftPath)
    XCTAssertEqual(review.window?.isVisible, false)
  }

  func testUnavailableAttachmentsKeepTheirViewsAndRetryDataWhenReordered() throws {
    let review = ReviewWorkspaceWindow(root: nil, suppressWindowPresentation: true)
    defer { review.finishClosing() }
    let one = ReviewDraftSession(path: "/unavailable/one.md", role: .body)
    let two = ReviewDraftSession(path: "/unavailable/two.md", role: .draft)
    review.showUnavailableAttachment(one, error: "Owned elsewhere")
    review.showUnavailableAttachment(two, error: "Missing file")
    review.selectDraft(path: one.path)
    let items = Array(review.tabView.tabViewItems)
    let views = items.map(\.view)
    review.setAttachmentRole(path: one.path, role: .draft)
    review.setAttachmentRole(path: two.path, role: .body)
    review.setAttachmentOrder([two.path])
    XCTAssertTrue(review.tabView.tabViewItems[0] === items[0])
    XCTAssertTrue(review.tabView.tabViewItems[1] === items[2])
    XCTAssertTrue(review.tabView.tabViewItems[2] === items[1])
    XCTAssertTrue(review.tabView.tabViewItems[1].view === views[2])
    XCTAssertTrue(review.tabView.tabViewItems[2].view === views[1])
    XCTAssertEqual(review.tabView.tabViewItems[1].label, "Unavailable — Primary body")
    XCTAssertEqual(review.state.selectedDraftPath, one.path)
    XCTAssertEqual(
      review.session().drafts.map(\.unavailableReason), ["Missing file", "Owned elsewhere"])
    review.closeSelectedDraft()
    XCTAssertTrue(review.isPrimarySelected)
    XCTAssertEqual(review.state.drafts.map(\.path), [two.path])
  }

  func testHardGatesApplyEvenWhenUnfocusedAndPersistenceFailurePreventsClosure() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let closeCoordinator = CloseCoordinator()
    let review = ReviewWorkspaceWindow(
      root: nil, id: "documents", suppressWindowPresentation: true,
      closeCoordinator: closeCoordinator)
    defer {
      review.presentationModel.error = nil
      review.finishClosing()
    }
    let now = Date().addingTimeInterval(600)
    XCTAssertNil(review.automaticUpdateBlocker(now: now))
    XCTAssertTrue(review.canSelectAutomatically(now: now))
    review.presentationModel.showSubmitted()
    XCTAssertNil(review.automaticUpdateBlocker(now: now))
    XCTAssertTrue(review.canSelectAutomatically(now: now))
    review.presentationModel.focusedEditor = "general"
    XCTAssertNotNil(review.automaticUpdateBlocker(now: now))
    XCTAssertFalse(review.canSelectAutomatically(now: now))
    XCTAssertEqual(review.window?.attachedSheet, nil)
    review.presentationModel.showing = false
    review.presentationModel.error = "Feedback could not be saved"
    XCTAssertFalse(review.confirmClosing())
    review.finishClosing()
    XCTAssertFalse(review.isClosed)
    XCTAssertEqual(review.automaticUpdateBlocker(now: now)?.message, "Feedback could not be saved")
    review.close()
    XCTAssertFalse(review.isClosed)
    XCTAssertFalse(closeCoordinator.isPending)
    review.presentationModel.error = nil
    let transaction = try XCTUnwrap(
      closeCoordinator.begin(documents: [], workspaceIDs: [review.id]))
    XCTAssertTrue(review.isClosing)
    XCTAssertNotNil(review.automaticUpdateBlocker(now: now))
    closeCoordinator.end(transaction)
    let draft = try document("inactive-editor.md", in: directory)
    defer { draft.finishClosing() }
    review.addDocument(draft, role: .draft, focus: false)
    draft.tab.setDisplayMode(.edit)
    XCTAssertTrue(review.isPrimarySelected)
    XCTAssertNotNil(review.automaticUpdateBlocker(now: now))
    XCTAssertFalse(review.canSelectAutomatically(now: now))
    // Suppressed human-close paths never create an alert for a live editor.
    review.close()
    review.select(draft)
    review.closeSelectedDraft()
    XCTAssertFalse(review.isClosed)
    XCTAssertFalse(draft.isClosed)
    draft.tab.discardEdits()
    XCTAssertNil(review.automaticUpdateBlocker(now: now))
  }

  func testCheckoutIdentityRetryHooksAndSelectionCancellation() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    let checkout = git.root.appendingPathComponent("later")
    var now = Date(timeIntervalSince1970: 1_000)
    let review = ReviewWorkspaceWindow(
      root: checkout.appendingPathComponent("."),
      store: ReviewMetadataStore(directory: git.root.appendingPathComponent("review-state")),
      suppressWindowPresentation: true, clock: { now })
    defer { review.finishClosing() }
    XCTAssertEqual(review.id, checkout.standardizedFileURL.resolvingSymlinksInPath().path)
    XCTAssertEqual(review.tabView.tabViewItems.first?.label, "Code changes")
    XCTAssertTrue(review.isCodeSelected)
    try await waitUntil { review.unavailableReason?.contains("unavailable") == true }
    try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
    try git.git(["-C", checkout.path, "init", "-b", "main"])
    try git.write("later/file.swift", "let value = 1\n")
    var installed: [RepositoryReviewModel] = []
    review.onModelInstalled = { installed.append($0) }
    review.retryRepository()
    try await waitUntil { review.model != nil }
    let model = try XCTUnwrap(review.model)
    XCTAssertEqual(installed.count, 1)
    XCTAssertTrue(installed.first === model)
    now = now.addingTimeInterval(10)
    model.recordInteraction()
    XCTAssertEqual(review.lastInteraction, now)
    review.presentationModel.beginGeneral()
    XCTAssertTrue(review.presentationModel.showing)
    XCTAssertEqual(review.window?.attachedSheet, nil)
    review.presentationModel.showing = false
    try await waitUntil { model.canAnnotate }
    model.addNote()
    let idle = now.addingTimeInterval(600)
    XCTAssertEqual(
      review.automaticUpdateBlocker(now: idle)?.message, "A code annotation is being edited.")
    XCTAssertTrue(review.hasOpenFeedbackEditor)
    try await model.finishLiveComposer()
    XCTAssertFalse(review.hasOpenFeedbackEditor)
    XCTAssertNil(review.automaticUpdateBlocker(now: idle))
    try await waitForJavaScript(model.webView, "typeof window.renderReview === 'function'")
    for end in ["web", "native", "resign"] {
      // Call state handlers, not NSEvent dispatch or synthetic OS input.
      review.observeActivity(.leftMouseDragged)
      _ = try await model.webView.evaluateJavaScript(
        "window.webkit.messageHandlers.reviewEvent.postMessage({type:'gesture', selecting:true}); true"
      )
      try await waitUntil { model.isSelecting }
      XCTAssertNotNil(review.automaticUpdateBlocker(now: now.addingTimeInterval(600)))
      switch end {
      case "web":
        _ = try await model.webView.evaluateJavaScript(
          "window.webkit.messageHandlers.reviewEvent.postMessage({type:'gesture', selecting:false}); true"
        )
        try await waitUntil { !model.isSelecting }
      case "native": review.observeActivity(.leftMouseUp)
      default: review.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification))
      }
      XCTAssertFalse(model.isSelecting)
      XCTAssertNil(review.automaticUpdateBlocker(now: now.addingTimeInterval(600)))
    }
    var parentInteractions = 0
    model.onInteraction = { [weak review] in
      parentInteractions += 1
      review?.recordInteraction()
    }
    review.updateControls()
    review.setTitle("Parent-owned title")
    review.retryRepository()
    model.recordInteraction()
    XCTAssertEqual(parentInteractions, 1)
    XCTAssertEqual(installed.count, 1)
    XCTAssertEqual(review.session().root, review.root?.path)
    XCTAssertEqual(review.window?.isVisible, false)
  }

  private func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      "workspace-ui-\(UUID())")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  private func document(_ name: String, in directory: URL) throws -> DocumentController {
    let url = directory.appendingPathComponent(name)
    try "Saved Markdown".write(to: url, atomically: true, encoding: .utf8)
    return DocumentController(
      fileURL: url,
      historyStore: DocumentHistoryStore(directoryURL: directory.appendingPathComponent("history")),
      suppressWindowPresentation: true, standalone: false)
  }

}

final class WorkspaceInteractionPolicyTests: XCTestCase {
  func testFocusedPrimaryWaitsOneMinuteButBackgroundCodeCanUpdateWithoutSelecting() {
    let start = Date(timeIntervalSince1970: 1_000)
    var activity = WorkspaceInteractionState(lastInteraction: start)
    for primary in [true, false] {
      XCTAssertNil(
        activity.automaticUpdateBlocker(now: start, focused: false, primarySelected: primary))
      XCTAssertTrue(
        activity.canSelectAutomatically(now: start, focused: false, primarySelected: primary))
      XCTAssertFalse(
        activity.canSelectAutomatically(now: start, focused: true, primarySelected: primary))
      XCTAssertTrue(
        activity.canSelectAutomatically(
          now: start.addingTimeInterval(60), focused: true, primarySelected: primary))
    }
    XCTAssertNotNil(
      activity.automaticUpdateBlocker(
        now: start.addingTimeInterval(59), focused: true, primarySelected: true))
    XCTAssertNil(
      activity.automaticUpdateBlocker(
        now: start.addingTimeInterval(60), focused: true, primarySelected: true))
    XCTAssertNil(activity.automaticUpdateBlocker(now: start, focused: true, primarySelected: false))
    activity.record(at: start.addingTimeInterval(50))
    XCTAssertNotNil(
      activity.automaticUpdateBlocker(
        now: start.addingTimeInterval(60), focused: true, primarySelected: true))
    XCTAssertNil(
      activity.automaticUpdateBlocker(
        now: start.addingTimeInterval(110), focused: true, primarySelected: true))
    XCTAssertEqual(
      activity.automaticUpdateBlocker(
        now: start.addingTimeInterval(600), focused: false, primarySelected: false,
        hardBlocker: ReviewUpdateBlocker(.human, "Saving")), ReviewUpdateBlocker(.human, "Saving"))
  }

  func testMeaningfulActivityAndGestureEndWithoutCreatingOrSendingEvents() {
    let start = Date(timeIntervalSince1970: 1_000)
    var activity = WorkspaceInteractionState(lastInteraction: start)
    for type: NSEvent.EventType in [
      .keyDown, .keyUp, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel,
      .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .leftMouseUp, .rightMouseUp,
      .otherMouseUp,
    ] {
      let next = activity.lastInteraction.addingTimeInterval(10)
      activity.observe(type, at: next)
      XCTAssertEqual(activity.lastInteraction, next)
    }
    let last = activity.lastInteraction
    for type: NSEvent.EventType in [.mouseMoved, .flagsChanged, .applicationDefined] {
      activity.observe(type, at: last.addingTimeInterval(10))
      XCTAssertEqual(activity.lastInteraction, last)
    }
    activity.observe(.leftMouseDown, at: last)
    XCTAssertNotNil(
      activity.automaticUpdateBlocker(
        now: last.addingTimeInterval(600), focused: false, primarySelected: false))
    activity.observe(.leftMouseUp, at: last)
    XCTAssertFalse(activity.isSelecting)
    activity.observe(.leftMouseDragged, at: last)
    activity.cancelSelectionGesture()
    XCTAssertFalse(activity.isSelecting)
    XCTAssertNil(
      activity.automaticUpdateBlocker(
        now: last.addingTimeInterval(600), focused: false, primarySelected: true))
    XCTAssertFalse(WorkspaceInteractionState.eventMask.contains(.mouseMoved))
    XCTAssertTrue(WorkspaceInteractionState.endsSelection(.leftMouseUp))
    XCTAssertFalse(WorkspaceInteractionState.endsSelection(.keyUp))
  }
}
