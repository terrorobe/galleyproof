import AppKit
import WebKit
import XCTest

@testable import GalleyProof

@MainActor
final class ReviewWorkspaceTests: XCTestCase {
  func testAttachingAndDetachingMovesTheLiveEditorWithoutDuplicatingIt() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let workspace = fixture.workspace()
    defer { fixture.dispose(workspace) }
    let body = workspace.open(fixture.body, focus: false)
    let webView = body.tab.webView
    let content = body.contentController
    let oldWindow = try XCTUnwrap(body.window)
    try await edit(body, source: "Unsaved PR explanation")
    _ = try await webView.evaluateJavaScript(
      "window.workspaceSentinel = 'retained'; document.getElementById('raw-source').setSelectionRange(3, 9)"
    )
    let review = try await workspace.openReview(fixture.git.root, focus: false)
    let model = try XCTUnwrap(review.model)
    try await waitUntil { model.location != nil && !model.isLoading }
    let location = model.location
    _ = try await model.webView.evaluateJavaScript("window.workspaceSentinel = 'code-retained'")

    let attached = try workspace.attachDraft(fixture.body, to: review, role: .body, focus: false)
    XCTAssertTrue(attached === body)
    XCTAssertTrue(body.tab.webView === webView)
    XCTAssertTrue(body.contentController === content)
    XCTAssertTrue(body.window === review.window)
    XCTAssertFalse(oldWindow.isVisible)
    XCTAssertNil(review.selectedDocument)
    XCTAssertEqual(workspace.controllers.count, 1)
    XCTAssertTrue(workspace.open(fixture.body, focus: false) === body)

    review.select(body)
    review.select(nil)
    review.select(body)
    let retained = try await webView.evaluateJavaScript("window.workspaceSentinel") as? String
    XCTAssertEqual(retained, "retained")
    let source =
      try await webView.evaluateJavaScript("document.getElementById('raw-source').value") as? String
    XCTAssertEqual(source, "Unsaved PR explanation")
    let selection =
      try await webView.evaluateJavaScript(
        "[document.getElementById('raw-source').selectionStart, document.getElementById('raw-source').selectionEnd]"
      ) as? [Int]
    XCTAssertEqual(selection, [3, 9])
    XCTAssertTrue(body.tab.hasUnsavedEdits)
    XCTAssertEqual(body.tab.displayMode, .edit)
    XCTAssertEqual(model.location, location)
    let codeRetained =
      try await model.webView.evaluateJavaScript("window.workspaceSentinel") as? String
    XCTAssertEqual(codeRetained, "code-retained")

    workspace.detachDraft(body, focus: false)
    XCTAssertTrue(body.isStandalone)
    XCTAssertFalse(body.window === review.window)
    XCTAssertTrue(body.containsOwnWebView)
    XCTAssertTrue(body.tab.webView === webView)
    XCTAssertTrue(body.tab.hasUnsavedEdits)
    XCTAssertNil(review.bodyDocument)
    XCTAssertTrue(review.drafts.isEmpty)
    XCTAssertFalse(review.isClosed)
    XCTAssertEqual(workspace.session().windows.first?.openFilePaths, [fixture.body.path])
  }

  func testOneBodyAndManyDraftsAreExplicitlyAssociatedWithTheCheckout() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let workspace = fixture.workspace()
    defer { fixture.dispose(workspace) }
    let review = try await workspace.openReview(fixture.git.root, focus: false)
    let comment = try workspace.attachDraft(fixture.comment, to: review, role: .draft, focus: false)
    let body = try workspace.attachDraft(fixture.body, to: review, role: .body, focus: false)
    let reply = try workspace.attachDraft(fixture.reply, to: review, role: .draft, focus: false)
    XCTAssertEqual(
      review.drafts.map(\.document.fileURL), [fixture.body, fixture.comment, fixture.reply])
    XCTAssertTrue(review.bodyDocument === body)
    XCTAssertEqual(review.tabView.numberOfTabViewItems, 4)
    XCTAssertEqual(review.tabView.tabViewItems.first?.label, "Code changes")
    XCTAssertThrowsError(try workspace.attachDraft(fixture.reply, to: review, role: .body))
    XCTAssertTrue(
      try workspace.attachDraft(fixture.comment, to: review, role: .draft, focus: false) === comment
    )
    let reopened = try await workspace.openReview(
      fixture.git.root.appendingPathComponent("."), focus: false)
    XCTAssertTrue(reopened === review)
    let standalone = workspace.open(fixture.unrelated, focus: false)
    XCTAssertTrue(standalone.isStandalone)
    XCTAssertEqual(review.drafts.count, 3)
    XCTAssertFalse(reply.isStandalone)

    let other = try GitReviewFixture()
    defer { other.remove() }
    let second = try await workspace.openReview(other.root, focus: false)
    XCTAssertThrowsError(try workspace.attachDraft(fixture.body, to: second, role: .body))
    XCTAssertTrue(second.drafts.isEmpty)
    XCTAssertTrue(review.bodyDocument === body)
  }

  func testControlAndSessionActivityStillReachInactiveAttachedEditors() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let workspace = fixture.workspace()
    defer { fixture.dispose(workspace) }
    let review = try await workspace.openReview(fixture.git.root, focus: true)
    let body = try workspace.attachDraft(fixture.body, to: review, role: .body)
    try await edit(body, source: "Unsaved body", postInput: false)
    review.select(nil)
    let dirty = await workspace.handleDirtyCheck(
      ControlRequest(
        command: .checkDirty, path: fixture.body.path,
        protocolVersion: ControlEndpoint.protocolVersion))
    XCTAssertTrue(dirty.ok)
    XCTAssertEqual(dirty.dirty, true)
    XCTAssertNil(workspace.keyDocument)
    XCTAssertTrue(workspace.keyReview === review.model)
    XCTAssertFalse(
      workspace.handleControlRequest(ControlRequest(command: .close, path: fixture.body.path)).ok)
    XCTAssertFalse(workspace.handleControlRequest(ControlRequest(command: .closeAll)).ok)
    let listing = workspace.handleControlRequest(ControlRequest(command: .list))
    XCTAssertEqual(listing.tabs.map(\.path), [fixture.body.path])
    XCTAssertEqual(listing.tabs.first?.selected, false)
    XCTAssertEqual(listing.tabs.first?.editing, true)
    XCTAssertEqual(listing.tabs.first?.contentAttached, true)
    XCTAssertEqual(listing.reviews?.first?.root, fixture.git.root.path)

    _ = workspace.handleControlRequest(
      ControlRequest(
        command: .sessionRegister, sessionID: "session",
        protocolVersion: ControlEndpoint.protocolVersion, clientID: "client"))
    for operation in [
      ReviewControlOperation.heartbeat(interactive: true, cwd: fixture.git.root.path),
      .written(path: fixture.body.path, revision: try XCTUnwrap(body.tab.currentSavedRevision)),
    ] {
      let response = await workspace.reviewBridge.handle(
        ControlRequest(
          command: .review,
          sessionID: "session", protocolVersion: ControlEndpoint.protocolVersion,
          clientID: "client",
          requestID: UUID().uuidString, review: operation))
      XCTAssertTrue(response.ok, response.error ?? "")
    }
    _ = workspace.handleControlRequest(
      ControlRequest(
        command: .sessionActivityStart, sessionID: "session",
        protocolVersion: ControlEndpoint.protocolVersion, clientID: "client", activityGeneration: 1)
    )
    XCTAssertTrue(body.tab.isSessionActivityActive)
    XCTAssertEqual(workspace.controllers.count, 1)
    XCTAssertNil(review.selectedDocument)
    _ = workspace.handleControlRequest(
      ControlRequest(
        command: .sessionActivitySettled, sessionID: "session",
        protocolVersion: ControlEndpoint.protocolVersion, clientID: "client", activityGeneration: 1)
    )
    XCTAssertFalse(body.tab.isSessionActivityActive)
    review.select(body)
    XCTAssertTrue(workspace.keyDocument === body.tab)
    XCTAssertNil(workspace.keyReview)
  }

  func testClosingOrAutoClosingOneDraftKeepsCodeAndOtherFeedback() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let workspace = fixture.workspace()
    defer { fixture.dispose(workspace) }
    let review = try await workspace.openReview(fixture.git.root, focus: false)
    let body = try workspace.attachDraft(fixture.body, to: review, role: .body)
    let comment = try workspace.attachDraft(fixture.comment, to: review, role: .draft)
    let model = try XCTUnwrap(review.model)
    try await waitUntil { model.location != nil && !model.isLoading }
    model.addNote()
    model.notes[0].body = "Keep this code feedback"
    review.select(nil)
    XCTAssertFalse(workspace.canAutoClose(tabID: comment.tab.id))
    XCTAssertFalse(workspace.canAutoClose(tabID: body.tab.id))
    comment.requestClose()
    XCTAssertFalse(review.isClosed)
    XCTAssertEqual(review.drafts.map(\.document.fileURL), [fixture.body])
    XCTAssertEqual(model.notes.first?.body, "Keep this code feedback")
    XCTAssertTrue(workspace.reopenClosedTab())
    XCTAssertEqual(review.drafts.map(\.document.fileURL), [fixture.body, fixture.comment])
    XCTAssertEqual(review.selectedDocument?.fileURL, fixture.comment)
    let closed = workspace.handleControlRequest(ControlRequest(command: .closeAll))
    XCTAssertTrue(closed.ok)
    XCTAssertTrue(review.drafts.isEmpty)
    XCTAssertFalse(workspace.isEmpty)
    XCTAssertFalse(review.isClosed)
    XCTAssertEqual(model.notes.first?.body, "Keep this code feedback")
  }

  func testCancelingWorkspaceCloseDoesNotCloseEarlierDraftsOrDiscardText() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let workspace = fixture.workspace()
    defer { fixture.dispose(workspace) }
    let review = try await workspace.openReview(fixture.git.root, focus: false)
    let body = try workspace.attachDraft(fixture.body, to: review, role: .body)
    let comment = try workspace.attachDraft(fixture.comment, to: review, role: .draft)
    try await edit(body, source: "Save this body")
    try await edit(comment, source: "Keep this unsaved comment")
    let delegate = AppDelegate(workspace: workspace)
    let transaction = try XCTUnwrap(
      workspace.closeCoordinator.begin(
        documents: review.drafts.map(\.document), workspaceIDs: [review.id]))
    let approved = await transaction.prepare { document in
      XCTAssertEqual(delegate.applicationShouldTerminate(NSApplication.shared), .terminateCancel)
      XCTAssertFalse(workspace.handleControlRequest(ControlRequest(command: .closeAll)).ok)
      return document === body ? .save : .cancel
    }
    XCTAssertFalse(approved)
    workspace.closeCoordinator.end(transaction)
    XCTAssertFalse(review.isClosing)
    XCTAssertFalse(body.isClosed)
    XCTAssertFalse(comment.isClosed)
    XCTAssertEqual(try String(contentsOf: fixture.body, encoding: .utf8), "Saved draft")
    XCTAssertTrue(body.tab.hasUnsavedEdits)
    XCTAssertTrue(comment.tab.hasUnsavedEdits)
    try await waitForJavaScript(
      comment.tab.webView, "!document.getElementById('raw-source').readOnly")
    let next = try XCTUnwrap(
      workspace.closeCoordinator.begin(
        documents: review.drafts.map(\.document), workspaceIDs: [review.id]))
    let accepted = await next.prepare { _ in .save }
    XCTAssertTrue(accepted)
    next.commitDiscards()
    review.finishClosing()
    workspace.closeCoordinator.end(next)
    XCTAssertTrue(workspace.isEmpty)
    XCTAssertEqual(
      try String(contentsOf: fixture.comment, encoding: .utf8), "Keep this unsaved comment")
  }

  func testRestoresWorkspaceSelectionAttachmentsAndMetadataTogether() async throws {
    let (saved, restored) = try await roundTripWorkspace(moveWindow: false)
    // AppKit can constrain the frame on restore, which also changes the presentation revision.
    XCTAssertEqual(restored.id, saved.id)
    XCTAssertEqual(restored.title, saved.title)
    XCTAssertEqual(restored.root, saved.root)
    XCTAssertEqual(restored.drafts, saved.drafts)
    XCTAssertEqual(restored.selectedDraftPath, saved.selectedDraftPath)
    XCTAssertEqual(restored.isOpen, saved.isOpen)
    XCTAssertNotNil(restored.frame)
    XCTAssertNotNil(restored.presentationRevision)
  }

  func testLocalDesktopRestoresMovedWorkspaceFrameAndRevision() async throws {
    let (saved, restored) = try await roundTripWorkspace(moveWindow: true)
    XCTAssertEqual(restored, saved)
  }

  private func roundTripWorkspace(moveWindow: Bool) async throws
    -> (ReviewWorkspaceSession, ReviewWorkspaceSession)
  {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let first = fixture.workspace()
    defer { fixture.dispose(first) }
    let review = try await first.openReview(fixture.git.root)
    let body = try first.attachDraft(fixture.body, to: review, role: .body)
    let comment = try first.attachDraft(fixture.comment, to: review, role: .draft)
    review.select(comment)
    let model = try XCTUnwrap(review.model)
    try await waitUntil { model.location != nil && !model.isLoading }
    model.addNote()
    model.notes[0].body = "Retain anchored feedback"
    if moveWindow {
      let window = try XCTUnwrap(review.window)
      let origin = NSScreen.main?.visibleFrame.origin ?? .zero
      window.setFrameOrigin(NSPoint(x: origin.x + 80, y: origin.y + 80))
    }
    let saved = first.session()
    XCTAssertEqual(saved.frontmostReviewID, fixture.git.root.path)
    XCTAssertEqual(saved.reviews.first?.selectedDraftPath, comment.fileURL.path)
    let data = try JSONEncoder().encode(saved)
    let restored = try JSONDecoder().decode(ViewerSession.self, from: data)
    XCTAssertEqual(saved, restored)
    first.closeAllForShutdown()

    let second = fixture.workspace()
    defer { fixture.dispose(second) }
    second.restore(restored)
    let reopened = try XCTUnwrap(second.reviews[fixture.git.root.path])
    try await waitUntil { reopened.model?.notes.first?.body == "Retain anchored feedback" }
    XCTAssertEqual(reopened.bodyDocument?.fileURL, body.fileURL)
    XCTAssertEqual(reopened.selectedDocument?.fileURL, fixture.comment)
    let live = second.session()
    XCTAssertEqual(second.controllers.count, 2)
    XCTAssertTrue(live.windows.isEmpty)
    return try (XCTUnwrap(saved.reviews.first), XCTUnwrap(live.reviews.first))
  }

  func testClosingWorkspaceRetainsConfigurationWithoutReopeningItAtLaunch() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let first = fixture.workspace()
    defer { fixture.dispose(first) }
    let review = try await first.openReview(fixture.git.root, focus: false)
    _ = try first.attachDraft(fixture.body, to: review, role: .body)
    let comment = try first.attachDraft(fixture.comment, to: review, role: .draft)
    review.select(comment)
    review.window?.setContentSize(NSSize(width: 1100, height: 720))
    let origin = NSScreen.main?.visibleFrame.origin ?? .zero
    review.window?.setFrameOrigin(NSPoint(x: origin.x + 80, y: origin.y + 80))
    let frame = review.window?.frameDescriptor
    review.close()
    XCTAssertTrue(first.isEmpty)
    let saved = first.session()
    XCTAssertEqual(saved.reviews.first?.isOpen, false)
    XCTAssertEqual(
      saved.reviews.first?.drafts.map(\.path), [fixture.body.path, fixture.comment.path])
    XCTAssertTrue(saved.openFilePaths.isEmpty)
    let next = fixture.workspace()
    defer { fixture.dispose(next) }
    next.restore(saved)
    XCTAssertTrue(next.isEmpty)
    let standalone = next.open(fixture.body, focus: false)
    let reopened = try await next.openReview(fixture.git.root, focus: false)
    XCTAssertTrue(reopened.bodyDocument === standalone)
    XCTAssertEqual(reopened.selectedDocument?.fileURL, fixture.comment)
    XCTAssertEqual(reopened.window?.frameDescriptor, frame)
    XCTAssertEqual(next.session().reviews.first?.isOpen, true)
  }

  func testRefreshDoesNotFallBackToAParentAfterCheckoutMetadataDisappears() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let child = fixture.git.root.appendingPathComponent("nested")
    try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
    try fixture.git.git(["-C", child.path, "init", "-b", "main"])
    let workspace = fixture.workspace()
    defer { fixture.dispose(workspace) }
    let review = try await workspace.openReview(child, focus: false)
    let model = try XCTUnwrap(review.model)
    try await waitUntil { !model.isLoading }
    try FileManager.default.removeItem(at: child.appendingPathComponent(".git"))
    model.refresh()
    try await waitUntil { !model.isLoading }
    XCTAssertEqual(model.error?.contains("not reassociated"), true)
    XCTAssertEqual(model.repository.root.path, child.path)
  }

  func testMissingCheckoutAndDraftRemainVisibleAndAreNotReassociated() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let missingCheckout = fixture.git.root.appendingPathComponent("missing-worktree")
    let missingDraft = fixture.git.root.appendingPathComponent("missing-body.md")
    let saved = ViewerSession(
      windows: [], frontmostFilePath: nil,
      reviews: [
        ReviewWorkspaceSession(
          root: missingCheckout.path,
          drafts: [ReviewDraftSession(path: missingDraft.path, role: .body)],
          selectedDraftPath: missingDraft.path, frame: nil)
      ], frontmostReviewID: missingCheckout.path)
    let workspace = fixture.workspace()
    defer { fixture.dispose(workspace) }
    workspace.restore(saved)
    let review = try XCTUnwrap(workspace.reviews[missingCheckout.path])
    try await waitUntil { review.unavailableReason?.contains("unavailable") == true }
    XCTAssertNil(review.model)
    XCTAssertNotNil(review.bodyDocument?.tab.readError)
    XCTAssertEqual(workspace.session().reviews.first?.drafts.first?.path, missingDraft.path)
    try FileManager.default.createDirectory(at: missingCheckout, withIntermediateDirectories: true)
    review.retryRepository()
    try await waitUntil { review.unavailableReason?.contains("not reassociated") == true }
    XCTAssertNil(review.model)
    XCTAssertEqual(review.root, missingCheckout)
    try "Recovered draft".write(to: missingDraft, atomically: true, encoding: .utf8)
    review.bodyDocument?.tab.forceRefresh()
    XCTAssertNil(review.bodyDocument?.tab.readError)
    XCTAssertEqual(review.selectedDocument?.fileURL, missingDraft)
  }

  func testRenamingAnAttachedDraftUpdatesItsIdentityWithoutRecreatingIt() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let workspace = fixture.workspace()
    defer { fixture.dispose(workspace) }
    let review = try await workspace.openReview(fixture.git.root, focus: false)
    let body = try workspace.attachDraft(fixture.body, to: review, role: .body)
    let destination = fixture.git.root.appendingPathComponent("renamed-body.md")
    try FileManager.default.moveItem(at: fixture.body, to: destination)
    try await waitUntil { body.fileURL == destination }
    XCTAssertTrue(review.bodyDocument === body)
    XCTAssertEqual(review.session().drafts.first?.path, destination.path)
    XCTAssertEqual(
      workspace.handleControlRequest(ControlRequest(command: .list)).tabs.first?.path,
      destination.path)
    workspace.detachDraft(body, focus: false)
    XCTAssertEqual(body.window?.representedURL, destination)
  }

  func testConflictingAttachmentSurvivesRestartAndExplicitRetry() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let other = try GitReviewFixture()
    defer { other.remove() }
    let first = fixture.workspace()
    defer { fixture.dispose(first) }
    let original = try await first.openReview(fixture.git.root, focus: false)
    let body = try first.attachDraft(fixture.body, to: original, role: .body, focus: false)
    original.select(body)
    original.close()
    let destination = try await first.openReview(other.root, focus: false)
    _ = try first.attachDraft(fixture.body, to: destination, role: .draft, focus: false)
    let reopened = try await first.openReview(fixture.git.root, focus: false)
    XCTAssertNil(reopened.bodyDocument)
    XCTAssertFalse(reopened.isCodeSelected)
    XCTAssertEqual(reopened.state.selectedDraftPath, fixture.body.path)
    XCTAssertEqual(reopened.state.drafts.map(\.path), [fixture.body.path])
    XCTAssertNotNil(reopened.state.drafts.first?.unavailableReason)
    XCTAssertEqual(reopened.tabView.numberOfTabViewItems, 2)
    let saved = try JSONDecoder().decode(
      ViewerSession.self, from: JSONEncoder().encode(first.session()))
    fixture.dispose(first)

    let second = fixture.workspace()
    defer { fixture.dispose(second) }
    second.restore(saved)
    let unavailable = try XCTUnwrap(second.reviews[fixture.git.root.path])
    let owner = try XCTUnwrap(second.reviews[other.root.path]?.drafts.first?.document)
    XCTAssertNil(unavailable.bodyDocument)
    XCTAssertEqual(second.controllers.count, 1)
    XCTAssertFalse(unavailable.isCodeSelected)
    XCTAssertEqual(unavailable.session().drafts, reopened.state.drafts)
    second.detachDraft(owner, focus: false)
    unavailable.onRetryAttachment?(unavailable, try XCTUnwrap(unavailable.state.drafts.first))
    XCTAssertTrue(unavailable.bodyDocument === owner)
    XCTAssertTrue(unavailable.selectedDocument === owner)
    XCTAssertNil(unavailable.state.drafts.first?.unavailableReason)
    XCTAssertEqual(second.controllers.count, 1)
  }

  func testRemovingUnavailableAttachmentLeavesOtherDraftsAndWorkspaceOpen() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let workspace = fixture.workspace()
    defer { fixture.dispose(workspace) }
    let review = try await workspace.openReview(fixture.git.root, focus: false)
    let comment = try workspace.attachDraft(fixture.comment, to: review, role: .draft, focus: false)
    review.showUnavailableAttachment(
      ReviewDraftSession(path: fixture.body.path, role: .body), error: "Owned elsewhere")
    XCTAssertThrowsError(
      try workspace.attachDraft(fixture.reply, to: review, role: .body, focus: false))
    review.selectDraft(path: fixture.body.path)
    review.closeSelectedDraft()
    XCTAssertTrue(review.isCodeSelected)
    XCTAssertEqual(review.session().drafts.map(\.path), [fixture.comment.path])
    XCTAssertFalse(comment.isClosed)
    XCTAssertFalse(review.isClosed)
    review.showUnavailableAttachment(
      ReviewDraftSession(path: fixture.body.path, role: .body), error: "Owned elsewhere")
    let closed = workspace.handleControlRequest(
      ControlRequest(command: .close, path: fixture.body.path))
    XCTAssertTrue(closed.ok)
    XCTAssertEqual(closed.closedPaths, [fixture.body.path])
    XCTAssertEqual(review.session().drafts.map(\.path), [fixture.comment.path])
    XCTAssertFalse(comment.isClosed)
  }

  func testWorkspaceCannotCloseOrAttachDuringApplicationClosePreparation() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let workspace = fixture.workspace()
    defer { fixture.dispose(workspace) }
    let review = try await workspace.openReview(fixture.git.root, focus: false)
    let transaction = try XCTUnwrap(
      workspace.closeCoordinator.begin(
        documents: workspace.controllers, workspaceIDs: Set(workspace.reviews.keys)))
    review.close()
    XCTAssertFalse(review.isClosed)
    XCTAssertThrowsError(
      try workspace.attachDraft(fixture.body, to: review, role: .body, focus: false))
    XCTAssertFalse(
      workspace.handleControlRequest(ControlRequest(command: .open, path: fixture.body.path)).ok)
    do {
      try await workspace.openReview(fixture.git.root, focus: false)
      XCTFail("Opening a review should be blocked during a close operation")
    } catch {}
    workspace.closeCoordinator.end(transaction)
    review.close()
    XCTAssertTrue(review.isClosed)
  }

  func testApplicationQuitFlushesOpenWorkspaceBeforeSharedTeardown() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let workspace = fixture.workspace()
    defer {
      if let transaction = workspace.closeCoordinator.active {
        workspace.closeCoordinator.end(transaction)
      }
      fixture.dispose(workspace)
    }
    let suite = "GalleyProofTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = ViewerSessionStore(defaults: defaults)
    let review = try await workspace.openReview(fixture.git.root, focus: false)
    let body = try workspace.attachDraft(fixture.body, to: review, role: .body, focus: false)
    review.select(body)
    let delegate = AppDelegate(sessionStore: store, workspace: workspace)
    delegate.startObservingSession()
    var answer: Bool?
    XCTAssertEqual(delegate.requestTermination { answer = $0 }, .terminateLater)
    try await waitUntil { answer != nil }
    XCTAssertEqual(answer, true)
    XCTAssertTrue(workspace.hasPendingClose)
    XCTAssertFalse(review.isClosed)
    review.close()
    body.requestClose()
    XCTAssertFalse(review.isClosed)
    XCTAssertFalse(body.isClosed)
    let saved = store.load()
    XCTAssertEqual(saved.reviews.first?.isOpen, true)
    XCTAssertEqual(saved.reviews.first?.selectedDraftPath, fixture.body.path)
    XCTAssertEqual(saved.reviews.first?.drafts.map(\.path), [fixture.body.path])
    delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
    XCTAssertTrue(workspace.isEmpty)
    XCTAssertTrue(review.isClosed)
    XCTAssertTrue(body.isClosed)
    try await Task.sleep(for: .milliseconds(200))
    XCTAssertEqual(store.load(), saved)
  }

  func testAttachmentTransferPublishesOnlyCompleteSessionState() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let workspace = fixture.workspace()
    defer { fixture.dispose(workspace) }
    let body = workspace.open(fixture.body, focus: false)
    let review = try await workspace.openReview(fixture.git.root, focus: false)
    var snapshots: [ViewerSession] = []
    workspace.onStateChange = { snapshots.append(workspace.session()) }
    try workspace.attachDraft(fixture.body, to: review, role: .body, focus: false)
    XCTAssertEqual(snapshots.count, 1)
    XCTAssertTrue(snapshots[0].windows.isEmpty)
    XCTAssertEqual(snapshots[0].reviews.first?.drafts.map(\.path), [fixture.body.path])
    snapshots.removeAll()
    workspace.detachDraft(body, focus: false)
    XCTAssertEqual(snapshots.count, 1)
    XCTAssertEqual(snapshots[0].windows.first?.openFilePaths, [fixture.body.path])
    XCTAssertTrue(snapshots[0].reviews.first?.drafts.isEmpty == true)
    workspace.onStateChange = nil
  }

  private func edit(_ document: DocumentController, source: String, postInput: Bool = true)
    async throws
  {
    let webView = document.tab.webView
    try await waitForJavaScript(webView, "typeof window.renderSource === 'function'")
    document.tab.setDisplayMode(.edit)
    try await waitForJavaScript(webView, "!document.getElementById('raw-source').readOnly")
    let encoded = String(decoding: try JSONEncoder().encode(source), as: UTF8.self)
    _ = try await webView.evaluateJavaScript(
      "document.getElementById('raw-source').value = \(encoded)")
    if postInput {
      _ = try await webView.evaluateJavaScript(
        "document.getElementById('raw-source').dispatchEvent(new Event('input', {bubbles:true}))")
      try await waitUntil { document.tab.hasUnsavedEdits }
    }
  }

  private func waitUntil(_ condition: () -> Bool) async throws {
    for _ in 0..<200 {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(25))
    }
    throw GitReviewError(message: "Workspace state timeout")
  }

  private func waitForJavaScript(_ webView: WKWebView, _ source: String) async throws {
    for _ in 0..<200 {
      if (try? await webView.evaluateJavaScript(source)) as? Bool == true { return }
      try await Task.sleep(for: .milliseconds(25))
    }
    throw GitReviewError(message: "Workspace JavaScript timeout: \(source)")
  }

  @MainActor
  private struct Fixture {
    let git: GitReviewFixture
    let body: URL
    let comment: URL
    let reply: URL
    let unrelated: URL
    let store: ReviewMetadataStore

    init() throws {
      git = try GitReviewFixture()
      try git.write("code.swift", "let value = 1\n")
      try git.commit("base")
      try git.write("code.swift", "let value = 2\n")
      body = git.root.appendingPathComponent("body.md")
      comment = git.root.appendingPathComponent("comment.md")
      reply = git.root.appendingPathComponent("reply.md")
      unrelated = git.root.appendingPathComponent("unrelated.md")
      for url in [body, comment, reply, unrelated] {
        try "Saved draft".write(to: url, atomically: true, encoding: .utf8)
      }
      store = ReviewMetadataStore(directory: git.root.appendingPathComponent(".git/review-state"))
    }

    func workspace() -> WorkspaceController {
      WorkspaceController(suppressWindowPresentation: true, reviewStore: store)
    }

    func dispose(_ workspace: WorkspaceController) {
      workspace.closeAllForShutdown()
    }

    func remove() { git.remove() }
  }
}
