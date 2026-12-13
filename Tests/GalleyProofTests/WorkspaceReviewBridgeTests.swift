import AppKit
import CryptoKit
import WebKit
import XCTest

@testable import GalleyProof

@MainActor
final class WorkspaceReviewBridgeTests: XCTestCase {
  func testIdleTicksAndHealthyPollingSkipPresentationsButActivityAndExpiryRefreshOwner()
    async throws
  {
    var now = Date()
    let f = try Fixture(clock: { now })
    defer { f.dispose() }
    let windows = (0..<12).map { index in
      f.workspace.openWorkspace(
        ReviewWorkspaceSession(
          drafts: [], selectedDraftPath: nil, frame: nil, id: "idle-\(index)"))
    }
    let review = windows[0]
    _ = try await f.send(.claim(workspaceID: review.id))
    var refreshed: [String] = []
    f.bridge.didRefreshPresentation = { refreshed.append($0) }
    func register(active: Bool) {
      let response = f.workspace.handleControlRequest(
        ControlRequest(
          command: .sessionRegister, sessionID: f.session, protocolVersion: 3,
          clientID: f.client, activityGeneration: 1, activityActive: active))
      XCTAssertTrue(response.ok)
    }
    register(active: true)
    XCTAssertEqual(refreshed, [review.id])
    XCTAssertTrue(review.presentationModel.isWorking)
    refreshed.removeAll()
    for _ in 0..<8 {
      now += 5
      _ = try await f.send(.heartbeat(interactive: true, cwd: f.git.root.path))
      register(active: true)
      _ = try await f.send(.receive)
      await f.bridge.processReadyReviews()
    }
    XCTAssertTrue(refreshed.isEmpty)
    XCTAssertEqual(review.presentationModel.connection?.ownerActive, true)

    now += AgentReviewController.leaseDuration + 1
    await f.bridge.processReadyReviews()
    XCTAssertEqual(Set(refreshed), [review.id])
    XCTAssertEqual(review.presentationModel.connection?.ownerActive, false)
    XCTAssertFalse(review.presentationModel.isWorking)
    refreshed.removeAll()
    await f.bridge.processReadyReviews()
    XCTAssertTrue(refreshed.isEmpty)
    _ = try await f.send(.heartbeat(interactive: true, cwd: f.git.root.path))
    register(active: true)
    _ = try await f.send(.claim(workspaceID: review.id))
    XCTAssertTrue(review.presentationModel.isWorking)
    XCTAssertEqual(review.presentationModel.connection?.ownerActive, true)
    review.presentationModel.draft.text = "Question for Pi"
    XCTAssertTrue(review.presentationModel.canSubmit)
    XCTAssertEqual(Set(refreshed), [review.id])
  }

  func testDocumentOnlyStageWaitsForPublicationAndDoesNotReopenTwice() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let claimed = try await f.send(.claim(title: "Issue draft"))
    let owner = try XCTUnwrap(claimed.workspaces.first)
    XCTAssertNil(owner.root)
    XCTAssertTrue(f.workspace.reviews.isEmpty)
    let checkpoint = ReviewCheckpoint(
      id: "first", drafts: [ReviewAttachment(path: f.draft.path, role: .body)],
      selected: f.draft.path)
    _ = try await f.send(
      .stage(workspaceID: owner.id, epoch: try XCTUnwrap(owner.epoch), checkpoint: checkpoint))
    await f.bridge.processReadyReviews()
    XCTAssertTrue(f.workspace.reviews.isEmpty)
    _ = try await f.send(
      .publish(
        workspaceID: owner.id, epoch: try XCTUnwrap(owner.epoch), checkpointID: checkpoint.id))
    await f.bridge.processReadyReviews()
    let review = try XCTUnwrap(f.workspace.reviews[owner.id])
    XCTAssertNil(review.root)
    XCTAssertNil(review.model)
    XCTAssertEqual(review.workspaceTitle, "Issue draft")
    XCTAssertEqual(review.selectedDocument?.fileURL, f.draft)
    XCTAssertEqual(review.state.drafts.first?.role, .body)
    XCTAssertTrue(review.selectedDocument?.tab.managedPresentation == true)
    XCTAssertFalse(f.workspace.canAutoClose(tabID: try XCTUnwrap(review.selectedDocument?.tab.id)))
    let snapshot = f.workspace.session()
    let roundTrip = try JSONDecoder().decode(
      ViewerSession.self, from: JSONEncoder().encode(snapshot))
    XCTAssertEqual(roundTrip, snapshot)
    review.close()
    XCTAssertTrue(f.workspace.reviews.isEmpty)
    _ = try await f.send(
      .publish(
        workspaceID: owner.id, epoch: try XCTUnwrap(owner.epoch), checkpointID: checkpoint.id))
    await f.bridge.processReadyReviews()
    XCTAssertTrue(f.workspace.reviews.isEmpty)
  }

  private func expectRejected(
    _ operation: ReviewControlOperation, in f: Fixture, requestID: String = UUID().uuidString,
    containing reason: String? = nil, file: StaticString = #filePath, line: UInt = #line
  ) async {
    do {
      _ = try await f.send(operation, requestID: requestID)
      XCTFail("Expected rejection", file: file, line: line)
    } catch {
      if let reason {
        XCTAssertTrue(
          error.localizedDescription.contains(reason), error.localizedDescription, file: file,
          line: line)
      }
    }
  }

  func testOwnerCloseCommitsOnePresentationAndCannotReplayAgainstReopenedWindow() async throws {
    var fail = false
    let f = try Fixture(beforeCommit: { _ in
      if fail { throw AgentReviewError(message: "Injected close failure") }
    })
    defer { f.dispose() }
    let target = try await f.present()
    let epoch = try XCTUnwrap(target.epoch)
    let review = try XCTUnwrap(f.workspace.reviews[target.id])
    let document = try XCTUnwrap(review.bodyDocument)
    let close = ReviewControlOperation.close(workspaceID: target.id, epoch: epoch)
    let publish = ReviewControlOperation.publish(
      workspaceID: target.id, epoch: epoch, checkpointID: "next")
    _ = try await f.send(
      .stage(workspaceID: target.id, epoch: epoch, checkpoint: .init(id: "next")))
    _ = try await f.send(publish, requestID: "publish-next")
    f.session = "other"
    f.client = "other-runtime"
    _ = try await f.send(.heartbeat(interactive: true, cwd: f.git.root.path))
    await expectRejected(close, in: f, containing: "stale")
    XCTAssertTrue(f.workspace.reviews[target.id] === review)
    let otherClaim = try await f.send(.claim(title: "Other"))
    let otherID = try XCTUnwrap(otherClaim.workspaces.first?.id)
    let other = f.workspace.openWorkspace(
      .init(drafts: [], selectedDraftPath: nil, frame: nil, id: otherID))
    f.workspace.focusReview(other, activate: false)
    other.presentationModel.beginGeneral()
    other.presentationModel.draft.text = "Keep editing here"
    other.presentationModel.focusedEditor = "general"
    f.session = "session"
    f.client = "client"

    fail = true
    await expectRejected(close, in: f, containing: "Injected close failure")
    XCTAssertFalse(review.isClosed)
    XCTAssertFalse(document.isClosed)
    XCTAssertEqual(f.bridge.controller.inspect(target.id)?.ownerSessionID, f.session)
    XCTAssertEqual(f.bridge.controller.inspect(target.id)?.pendingReady, true)
    fail = false
    try f.bridge.controller.retryPersistence()
    let result = try await f.send(close, requestID: "close-one")
    XCTAssertEqual(result.workspaces.map(\.id), [target.id])
    XCTAssertEqual(result.workspaces.first?.isOpen, false)
    XCTAssertNil(result.workspaces.first?.ownerSessionID)
    XCTAssertNil(result.workspaces.first?.pendingCheckpointID)
    XCTAssertTrue(document.isClosed)
    XCTAssertTrue(review.isClosed)
    XCTAssertNil(f.workspace.reviews[target.id])
    let saved = try XCTUnwrap(f.workspace.session().reviews.first { $0.id == target.id })
    XCTAssertFalse(saved.isOpen)
    XCTAssertEqual(saved.drafts.map(\.path), [f.draft.path])
    XCTAssertEqual(f.bridge.controller.presentation(workspaceID: target.id)?.drafts, saved.drafts)
    await f.bridge.processReadyReviews()
    XCTAssertTrue(f.workspace.activeReview === other)
    XCTAssertEqual(other.presentationModel.draft.text, "Keep editing here")
    XCTAssertEqual(other.presentationModel.focusedEditor, "general")
    XCTAssertNil(f.workspace.reviews[target.id])
    let reopened = f.workspace.openWorkspace(saved)
    _ = try await f.send(.claim(workspaceID: target.id))
    await expectRejected(close, in: f, requestID: "close-one")
    await expectRejected(publish, in: f, requestID: "publish-next")
    await f.bridge.processReadyReviews()
    XCTAssertTrue(f.workspace.reviews[target.id] === reopened)
    XCTAssertNotNil(reopened.bodyDocument)
    XCTAssertEqual(f.bridge.controller.inspect(target.id)?.displayedCheckpointID, "first")
  }

  func testOwnerClosePreservesUnreportedMarkdownBuffer() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let owner = try await f.present()
    let review = try XCTUnwrap(f.workspace.reviews[owner.id])
    let document = try XCTUnwrap(review.bodyDocument)
    let tab = document.tab
    try await waitForJavaScript(tab.webView, "typeof window.renderSource === 'function'")
    tab.setDisplayMode(.edit)
    try await waitForJavaScript(tab.webView, "!document.getElementById('raw-source').readOnly")
    _ = try await tab.webView.evaluateJavaScript(
      "document.getElementById('raw-source').value = 'Unreported private text'; true")
    XCTAssertFalse(tab.hasUnsavedEdits)
    let close = ReviewControlOperation.close(
      workspaceID: owner.id, epoch: try XCTUnwrap(owner.epoch))
    await expectRejected(close, in: f, containing: "editor")
    XCTAssertFalse(document.isClosed)
    XCTAssertFalse(review.isClosed)
    XCTAssertFalse(tab.isTerminationPending)
    XCTAssertEqual(tab.displayMode, .edit)
    try await waitForJavaScript(
      tab.webView, "document.getElementById('raw-source').value === 'Unreported private text'")
    XCTAssertEqual(try String(contentsOf: f.draft, encoding: .utf8), "Issue title\n\nBody")
  }

  func testOwnerCloseChecksLiveCompositionDialogsGesturesAndCloseGate() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let (review, model, epoch) = try await presentCodeReview(f)
    let close = ReviewControlOperation.close(workspaceID: review.id, epoch: epoch)
    let feedback = review.presentationModel
    review.observeActivity(.leftMouseDown)
    await expectRejected(close, in: f, containing: "selection gesture")
    review.observeActivity(.leftMouseUp)
    review.targetStatus.showingEditor = true
    await expectRejected(close, in: f, containing: "dialog")
    review.targetStatus.showingEditor = false
    feedback.isSubmitting = true
    await expectRejected(close, in: f)
    feedback.isSubmitting = false
    feedback.beginGeneral()
    await expectRejected(close, in: f, containing: "feedback editor")
    feedback.showing = false
    let tx = try XCTUnwrap(f.workspace.closeCoordinator.begin(documents: []))
    await expectRejected(close, in: f, containing: "in progress")
    XCTAssertTrue(f.workspace.closeCoordinator.active === tx)
    f.workspace.closeCoordinator.end(tx)
    model.addNote()
    let composer = try XCTUnwrap(model.composingNoteID)
    await expectRejected(close, in: f, containing: "annotation")
    XCTAssertEqual(model.composingNoteID, composer)
    XCTAssertFalse(review.isClosed)
    XCTAssertEqual(f.bridge.controller.inspect(review.id)?.ownerSessionID, f.session)
    try model.endComposing(composer, captured: "")
    _ = try await f.send(close)
    XCTAssertTrue(review.isClosed)
    let reopened = try await f.workspace.openReview(f.git.root, focus: false)
    XCTAssertFalse(reopened.isClosed)
    XCTAssertEqual(reopened.id, review.id)
    XCTAssertFalse(f.bridge.controller.isRetired(workspaceID: reopened.id))
  }

  func testBackgroundReviewTabsPreserveAnotherOwnersCompositionAndGateFocus() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let firstOwner = try await f.present()
    let first = try XCTUnwrap(f.workspace.reviews[firstOwner.id])
    f.workspace.focusReview(first, activate: false)
    first.presentationModel.beginGeneral()
    first.presentationModel.draft.text = "Private feedback for the first review"
    f.session = "second-session"
    f.client = "second-client"
    _ = try await f.send(.heartbeat(interactive: true, cwd: f.git.root.path))
    let claimed = try await f.send(.claim(title: "Second review"))
    let secondOwner = try XCTUnwrap(claimed.workspaces.first)
    let epoch = try XCTUnwrap(secondOwner.epoch)
    func publish(_ id: String, focus: Bool? = nil) async throws {
      _ = try await f.send(
        .stage(
          workspaceID: secondOwner.id, epoch: epoch,
          checkpoint: ReviewCheckpoint(id: id, title: id, focus: focus)))
      _ = try await f.send(.publish(workspaceID: secondOwner.id, epoch: epoch, checkpointID: id))
      await f.bridge.processReadyReviews()
    }
    try await publish("background")
    let second = try XCTUnwrap(f.workspace.reviews[secondOwner.id])
    XCTAssertTrue(first.window?.tabGroup === second.window?.tabGroup)
    XCTAssertTrue(f.workspace.activeReview === first)
    XCTAssertEqual(second.workspaceTitle, "background")
    try await publish("focus-requested", focus: true)
    XCTAssertTrue(f.workspace.activeReview === first)
    XCTAssertEqual(second.workspaceTitle, "background")
    let blocked = try await f.send(.state(workspaceID: secondOwner.id))
    XCTAssertTrue(blocked.workspaces.first?.blockedReason?.contains("switch review tabs") == true)
    try await publish("background-update", focus: false)
    XCTAssertEqual(second.workspaceTitle, "background-update")
    XCTAssertTrue(f.workspace.activeReview === first)
    first.presentationModel.showing = false
    first.presentationModel.focusedEditor = nil
    try await publish("default-update")
    XCTAssertEqual(second.workspaceTitle, "default-update")
    XCTAssertTrue(f.workspace.activeReview === first)
    try await publish("focus-allowed", focus: true)
    XCTAssertTrue(f.workspace.activeReview === second)
    XCTAssertEqual(first.presentationModel.draft.text, "Private feedback for the first review")
    XCTAssertEqual(first.presentationModel.recipient, "session")
    XCTAssertEqual(second.presentationModel.recipient, "second-session")
    XCTAssertTrue(f.bridge.controller.submittedBatches(workspaceID: first.id).isEmpty)
    XCTAssertTrue(f.bridge.controller.submittedBatches(workspaceID: second.id).isEmpty)
    XCTAssertEqual(first.window?.alphaValue, 0)
    XCTAssertEqual(second.window?.alphaValue, 0)
    XCTAssertEqual(first.window?.isKeyWindow, false)
    XCTAssertEqual(second.window?.isKeyWindow, false)
  }

  func testRevealSelectsTheExistingTabWithoutApplyingItsBlockedUpdateOrReclaiming() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let owner = try await f.present()
    let target = try XCTUnwrap(f.workspace.reviews[owner.id])
    let other = try await f.workspace.openReview(f.git.root)
    f.workspace.detachReview(other)  // Revealing the target would leave an editor in another group.
    target.selectDraft(path: f.draft.path)
    let selected = try XCTUnwrap(target.selectedDocument)
    target.presentationModel.draft.text = "Private, unsent feedback"
    _ = try await f.send(
      .stage(
        workspaceID: owner.id, epoch: try XCTUnwrap(owner.epoch),
        checkpoint: ReviewCheckpoint(id: "next", title: "Not displayed")))
    _ = try await f.send(
      .publish(workspaceID: owner.id, epoch: try XCTUnwrap(owner.epoch), checkpointID: "next"))
    await f.bridge.processReadyReviews()
    let queued = try await f.send(.state(workspaceID: owner.id))
    XCTAssertEqual(queued.workspaces.first?.pendingReady, true)
    XCTAssertTrue(queued.workspaces.first?.blockedReason?.contains("private feedback") == true)

    // Reconnecting this session restores a connection, not its old management lease.
    _ = try await f.send(.disconnect)
    _ = try await f.send(.heartbeat(interactive: true, cwd: f.git.root.path))
    let before = try await f.send(.state(workspaceID: owner.id))
    XCTAssertEqual(before.workspaces.first?.ownerActive, false)
    XCTAssertTrue(before.workspaces.first?.blockedReason?.contains("reclaim") == true)
    let op = ReviewControlOperation.reveal(workspaceID: owner.id)
    other.presentationModel.focusedEditor = "general"
    do {
      _ = try await f.send(op)
      XCTFail("Reveal switched away from an active editor")
    } catch { XCTAssertTrue(error.localizedDescription.contains("Cannot switch review tabs")) }
    XCTAssertTrue(f.workspace.activeReview === other)
    other.presentationModel.focusedEditor = nil
    let revealed = try await f.send(op, requestID: "show-once")
    XCTAssertEqual(revealed.workspaces, before.workspaces)
    XCTAssertTrue(f.workspace.activeReview === target)
    XCTAssertTrue(target.selectedDocument === selected)
    XCTAssertEqual(target.presentationModel.draft.text, "Private, unsent feedback")
    XCTAssertNotEqual(target.workspaceTitle, "Not displayed")
    let unowned = try await f.send(.reveal(workspaceID: other.id))
    XCTAssertNil(unowned.workspaces.first?.ownerSessionID)
    _ = try await f.send(op, requestID: "show-once")
    XCTAssertTrue(f.workspace.activeReview === other, "A socket retry must not refocus")
  }

  func testRevealRefusesUnknownClosedAndForeignReviewsWithoutOpeningOrClaiming() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let owner = try await f.present()
    let target = try XCTUnwrap(f.workspace.reviews[owner.id])
    let closed = try await f.send(.claim(title: "Never opened"))
    let closedID = try XCTUnwrap(closed.workspaces.first?.id)
    f.session = "other"
    f.client = "other-client"
    _ = try await f.send(.heartbeat(interactive: true, cwd: f.git.root.path))
    for (id, reason) in [
      ("unknown", "Unknown review"), (closedID, "not open"), (owner.id, "owning session"),
    ] {
      do {
        _ = try await f.send(.reveal(workspaceID: id))
        XCTFail("Unexpected reveal of \(id)")
      } catch {
        XCTAssertTrue(error.localizedDescription.contains(reason), error.localizedDescription)
      }
    }
    XCTAssertEqual(Array(f.workspace.reviews.keys), [owner.id])
    XCTAssertTrue(f.workspace.reviews[owner.id] === target)
    let after = try await f.send(.state(workspaceID: owner.id))
    XCTAssertEqual(after.workspaces.first?.ownerSessionID, owner.ownerSessionID)
    XCTAssertNil(after.workspaces.first?.pendingCheckpointID)
  }

  func testSubmittedFeedbackNeedsExplicitExactAcknowledgmentBeforeUpdate() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let owner = try await f.present()
    let review = try XCTUnwrap(f.workspace.reviews[owner.id])
    review.presentationModel.draft.text = "Please explain the failure behavior."
    review.presentationModel.draft.kind = "question"
    let before = try await f.send(.state(workspaceID: owner.id))
    let firstChange = try XCTUnwrap(before.workspaces.first?.changes.first)
    XCTAssertFalse(firstChange.submitted)
    XCTAssertFalse(
      String(decoding: try JSONEncoder().encode(before), as: UTF8.self).contains("Please explain"))
    let checkpoint = ReviewCheckpoint(id: "second", title: "Updated issue")
    _ = try await f.send(
      .stage(workspaceID: owner.id, epoch: try XCTUnwrap(owner.epoch), checkpoint: checkpoint))
    _ = try await f.send(
      .publish(workspaceID: owner.id, epoch: try XCTUnwrap(owner.epoch), checkpointID: "second"))
    await f.bridge.processReadyReviews()
    XCTAssertEqual(review.workspaceTitle, "Issue draft")
    review.presentationModel.submit()
    try await waitForSubmission(review)
    let received = try await f.send(.receive)
    let batch = try XCTUnwrap(received.batches.first)
    XCTAssertTrue(batch.text.contains("Please explain the failure behavior."))
    _ = try await f.send(.receipt(batchID: batch.id))
    await f.bridge.processReadyReviews()
    XCTAssertEqual(review.workspaceTitle, "Issue draft")
    review.presentationModel.draft.text = "Also describe recovery."
    _ = try await f.send(
      .acknowledge(
        workspaceID: owner.id, epoch: try XCTUnwrap(owner.epoch),
        changes: batch.changes.map(\.reference)))
    await f.bridge.processReadyReviews()
    XCTAssertEqual(review.workspaceTitle, "Issue draft")
    review.presentationModel.submit()
    try await waitForSubmission(review)
    let nextResponse = try await f.send(.receive)
    let next = try XCTUnwrap(nextResponse.batches.first)
    _ = try await f.send(.receipt(batchID: next.id))
    _ = try await f.send(
      .acknowledge(
        workspaceID: owner.id, epoch: try XCTUnwrap(owner.epoch),
        changes: next.changes.map(\.reference)))
    await f.bridge.processReadyReviews()
    XCTAssertEqual(review.workspaceTitle, "Updated issue")
  }

  func testPrivateDraftAndForwardingSurviveTakeover() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let owner = try await f.present()
    let review = try XCTUnwrap(f.workspace.reviews[owner.id])
    review.presentationModel.draft.text = "Human context retained for the next session"
    review.presentationModel.submit()
    try await waitForSubmission(review)
    let originalResponse = try await f.send(.receive)
    let original = try XCTUnwrap(originalResponse.batches.first)
    _ = try await f.send(.disconnect)
    f.session = "new-session"
    f.client = "new-client"
    _ = try await f.send(.heartbeat(interactive: true, cwd: f.git.root.path))
    let claimResponse = try await f.send(.claim(workspaceID: owner.id))
    let claimed = try XCTUnwrap(claimResponse.workspaces.first)
    XCTAssertEqual(review.presentationModel.recipient, "session")
    let emptyInbox = try await f.send(.receive)
    XCTAssertTrue(emptyInbox.batches.isEmpty)
    review.presentationModel.forward(original)
    review.presentationModel.confirmForward()
    let forwardResponse = try await f.send(.receive)
    let forwarded = try XCTUnwrap(forwardResponse.batches.first)
    XCTAssertNotEqual(original.id, forwarded.id)
    XCTAssertEqual(forwarded.recipientSessionID, "new-session")
    XCTAssertEqual(forwarded.text, original.text)
    XCTAssertEqual(
      f.bridge.controller.submittedBatches(workspaceID: owner.id).first?.recipientSessionID,
      "session")
    _ = try await f.send(.receipt(batchID: forwarded.id))
    _ = try await f.send(
      .acknowledge(
        workspaceID: owner.id, epoch: try XCTUnwrap(claimed.epoch),
        changes: forwarded.changes.map(\.reference)))
    let acknowledged = try await f.send(.state(workspaceID: owner.id))
    XCTAssertTrue(acknowledged.workspaces.first?.changes.allSatisfy(\.acknowledged) == true)
  }

  func testUnsubmittedFeedbackCanBeExplicitlySentToTheNewOwner() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let owner = try await f.present()
    let review = try XCTUnwrap(f.workspace.reviews[owner.id])
    review.presentationModel.draft.text = "Unsubmitted human feedback"
    _ = try await f.send(.disconnect)
    f.session = "new-session"
    f.client = "new-client"
    _ = try await f.send(.heartbeat(interactive: true, cwd: f.git.root.path))
    _ = try await f.send(.claim(workspaceID: owner.id))
    XCTAssertEqual(review.presentationModel.recipient, "session")
    XCTAssertTrue(review.presentationModel.canSubmitToCurrentOwner)
    review.presentationModel.submitToCurrentOwner()
    review.presentationModel.confirmCurrentRecipient()
    try await waitForSubmission(review)
    let received = try await f.send(.receive)
    XCTAssertEqual(received.batches.first?.recipientSessionID, "new-session")
    XCTAssertEqual(received.batches.first?.text.contains("Unsubmitted human feedback"), true)
  }

  func testSendRejectsStaleDisplayedRecipientWithoutRetiringTheDraft() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    // A manually opened review without a displayed Pi checkpoint uses the claimed recipient.
    let review = f.workspace.openWorkspace(
      ReviewWorkspaceSession(drafts: [], selectedDraftPath: nil, frame: nil, id: "manual"))
    _ = try await f.send(.claim(workspaceID: review.id))
    let feedback = review.presentationModel
    feedback.beginGeneral()
    feedback.draft.text = "Private note for the displayed recipient"
    let draft = feedback.draft
    let change = try XCTUnwrap(feedback.eligibleChanges.first)
    let original = try XCTUnwrap(feedback.recipient)
    let privateText = try XCTUnwrap(
      f.bridge.controller.privateFeedbackDraft(workspaceID: review.id, resourceID: change.id))
    try await f.takeOver(review.id, as: "replacement")
    XCTAssertEqual(f.bridge.controller.feedbackRecipient(workspaceID: review.id), "replacement")
    feedback.recipient = original  // The queued projection has not reached Send yet.
    feedback.submit()
    try await waitForSubmission(review)
    XCTAssertTrue(feedback.notice?.contains("recipient changed") == true)
    // Even if the model has refreshed, an already rendered footer still names the old session.
    XCTAssertEqual(feedback.recipient, "replacement")
    feedback.submit(to: original)
    try await waitForSubmission(review)
    XCTAssertTrue(feedback.showing)
    XCTAssertEqual(
      f.bridge.controller.privateFeedbackDraft(workspaceID: review.id, resourceID: change.id),
      privateText)
    XCTAssertEqual(feedback.draft, draft)
    XCTAssertEqual(feedback.eligibleChanges, [change])
    XCTAssertTrue(f.bridge.controller.submittedBatches(workspaceID: review.id).isEmpty)
  }

  func testSendToConfirmedOwnerRejectsStaleProjectionWithoutChangingTheRecipient() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let owner = try await f.present(drafts: [])
    let feedback = try XCTUnwrap(f.workspace.reviews[owner.id]).presentationModel
    feedback.beginGeneral()
    feedback.draft.text = "Private note for the confirmed owner"
    let change = try XCTUnwrap(feedback.eligibleChanges.first)
    try await f.takeOver(owner.id, as: "confirmed")
    let shown = try XCTUnwrap(feedback.connection)
    feedback.submitToCurrentOwner()
    XCTAssertEqual(feedback.currentRecipientConfirmation, "confirmed")
    try await f.takeOver(owner.id, as: "replacement")
    feedback.connection = shown  // The confirmation still shows the previous owner.
    feedback.confirmCurrentRecipient()
    try await waitUntil { !feedback.isSubmitting }
    XCTAssertTrue(feedback.notice?.contains("Current agent changed") == true)
    XCTAssertTrue(feedback.showing)
    XCTAssertEqual(feedback.draft.text, "Private note for the confirmed owner")
    XCTAssertEqual(feedback.eligibleChanges, [change])
    XCTAssertEqual(feedback.recipient, "session")
    XCTAssertTrue(f.bridge.controller.submittedBatches(workspaceID: owner.id).isEmpty)
  }

  func testOriginalRecipientConnectionAndOfflineSendAreIndependentOfTheNewOwner() async throws {
    var now = Date()
    let f = try Fixture(clock: { now })
    defer { f.dispose() }
    let owner = try await f.present(drafts: [])
    let review = try XCTUnwrap(f.workspace.reviews[owner.id])
    let feedback = review.presentationModel
    _ = try await f.send(.release(workspaceID: owner.id, epoch: try XCTUnwrap(owner.epoch)))
    now += AgentReviewController.leaseDuration / 2
    f.session = "replacement"
    f.client = "replacement-client"
    _ = try await f.send(.heartbeat(interactive: true, cwd: f.git.root.path))
    _ = try await f.send(.claim(workspaceID: owner.id))
    XCTAssertEqual(feedback.recipient, "session")
    XCTAssertTrue(feedback.recipientConnected, "Release did not disconnect the original recipient")
    now += AgentReviewController.leaseDuration / 2 + 1
    await f.bridge.processReadyReviews()
    XCTAssertEqual(feedback.connection?.ownerActive, true)
    XCTAssertFalse(feedback.recipientConnected)

    feedback.draft.text = "Send only to the original session"
    feedback.submit()
    try await waitForSubmission(review)
    let batch = try XCTUnwrap(feedback.batches.first)
    XCTAssertEqual(batch.recipientSessionID, "session")
    let otherInbox = try await f.send(.receive)
    XCTAssertTrue(otherInbox.batches.isEmpty)
    f.session = "session"
    f.client = "reconnected-client"
    _ = try await f.send(.heartbeat(interactive: true, cwd: f.git.root.path))
    XCTAssertTrue(feedback.recipientConnected)
    let inbox = try await f.send(.receive)
    XCTAssertEqual(inbox.batches, [batch])
    _ = try await f.send(.disconnect)
    XCTAssertFalse(feedback.recipientConnected)
  }

  func testResolvedGitCheckpointDoesNotFollowMovedHEAD() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    try f.git.write("code.swift", "let n = 1\n")
    try f.git.commit("first")
    let base = try f.git.git(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
    try f.git.write("code.swift", "let n = 2\n")
    try f.git.commit("second")
    let target = try f.git.git(["rev-parse", "HEAD"]).trimmingCharacters(
      in: .whitespacesAndNewlines)
    let claimResponse = try await f.send(.claim(checkout: f.git.root.path))
    let owner = try XCTUnwrap(claimResponse.workspaces.first)
    let epoch = try XCTUnwrap(owner.epoch)
    try f.git.git(["branch", "fixed-base", base])
    let checkpoint = ReviewCheckpoint(
      id: "fixed", comparison: ReviewComparison(scope: .custom, base: "fixed-base", target: "HEAD"))
    let stage = ReviewControlOperation.stage(
      workspaceID: owner.id, epoch: epoch, checkpoint: checkpoint)
    _ = try await f.send(stage, requestID: "stage-fixed")
    try f.git.write("code.swift", "let n = 3\n")
    try f.git.commit("third")
    try f.git.git(["branch", "-D", "fixed-base"])
    let replay = try await f.send(stage, requestID: "stage-fixed")
    XCTAssertEqual(replay.workspaces.first?.resolvedComparison?.oldEndpoint.revision, base)
    XCTAssertEqual(replay.workspaces.first?.resolvedComparison?.newEndpoint.revision, target)
    let repeated = try await f.send(stage)
    XCTAssertEqual(
      repeated.workspaces.first?.resolvedComparison, replay.workspaces.first?.resolvedComparison)
    var changed = checkpoint
    changed.title = "Not an exact replay"
    do {
      _ = try await f.send(
        .stage(workspaceID: owner.id, epoch: epoch, checkpoint: changed), requestID: "stage-fixed")
      XCTFail("Reused request ID accepted a different checkpoint")
    } catch {
      XCTAssertEqual(error.localizedDescription, "Request ID was reused with a different payload.")
    }
    _ = try await f.send(
      .publish(workspaceID: owner.id, epoch: try XCTUnwrap(owner.epoch), checkpointID: "fixed"))
    await f.bridge.processReadyReviews()
    let model = try XCTUnwrap(f.workspace.reviews[owner.id]?.model)
    XCTAssertEqual(model.comparison?.newEndpoint.revision, target)
    XCTAssertEqual(model.comparison?.oldEndpoint.revision, base)
    XCTAssertFalse(model.isLoading)
    XCTAssertEqual(
      f.workspace.reviews[owner.id]?.presentationModel.connection?.displayedCheckpointID, "fixed")
  }

  private func presentCodeReview(_ f: Fixture) async throws -> (
    review: ReviewWorkspaceWindow, model: RepositoryReviewModel, epoch: String
  ) {
    try f.git.write("code.swift", "let n = 1\n")
    try f.git.commit("first")
    try f.git.write("code.swift", "let n = 2\n")
    let claim = try await f.send(.claim(checkout: f.git.root.path))
    let owner = try XCTUnwrap(claim.workspaces.first)
    let epoch = try XCTUnwrap(owner.epoch)
    _ = try await f.send(
      .stage(
        workspaceID: owner.id, epoch: epoch,
        checkpoint: ReviewCheckpoint(id: "one", comparison: ReviewComparison(scope: .uncommitted))))
    _ = try await f.send(.publish(workspaceID: owner.id, epoch: epoch, checkpointID: "one"))
    await f.bridge.processReadyReviews()
    let review = try XCTUnwrap(f.workspace.reviews[owner.id])
    let model = try XCTUnwrap(review.model)
    try await waitUntil { model.canAnnotate }
    return (review, model, epoch)
  }

  func testCodeOnlyReviewReportsOwnerWorkAndLiveEditorsToInstaller() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let (review, model, _) = try await presentCodeReview(f)
    func list() -> ControlResponse {
      f.workspace.handleControlRequest(ControlRequest(command: .list))
    }
    func register(_ session: String, active: Bool) {
      let reply = f.workspace.handleControlRequest(
        ControlRequest(
          command: .sessionRegister, sessionID: session, protocolVersion: 3, clientID: f.client,
          activityGeneration: 1, activityActive: active))
      XCTAssertTrue(reply.ok)
    }
    XCTAssertTrue(list().tabs.isEmpty)
    XCTAssertEqual(list().reviews?.map(\.id), [review.id])
    register("unrelated", active: true)
    XCTAssertEqual(list().reviewBusy, false)
    register(f.session, active: true)
    // In the application a list request can arrive before the queued toolbar refresh.
    review.presentationModel.isWorking = false
    XCTAssertEqual(list().reviewBusy, true)
    register(f.session, active: false)
    XCTAssertEqual(list().reviewBusy, false)

    model.addNote()
    let id = try XCTUnwrap(model.composingNoteID)
    model.updateComposedText(id, "private inline text")
    XCTAssertEqual(list().reviewBusy, true)
    let json = String(decoding: try JSONEncoder().encode(list()), as: UTF8.self)
    XCTAssertFalse(json.contains("private inline text"))
    model.endComposing(id)
    XCTAssertEqual(list().reviewBusy, false, "A retained private draft alone is not live editing")
    let feedback = review.presentationModel
    feedback.beginGeneral()
    XCTAssertEqual(list().reviewBusy, true)
    feedback.showing = false
    feedback.isSubmitting = true
    XCTAssertEqual(list().reviewBusy, true)
    feedback.isSubmitting = false
    feedback.error = "Feedback could not be saved"
    XCTAssertEqual(list().reviewBusy, true)
    feedback.error = nil
    XCTAssertEqual(list().reviewBusy, false)
  }

  func testQuitRechecksWorkingOwnerOfStagedFirstCheckpointBeforeReplying() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let claim = try await f.send(.claim(title: "First review"))
    let owner = try XCTUnwrap(claim.workspaces.first)
    _ = try await f.send(
      .stage(
        workspaceID: owner.id, epoch: try XCTUnwrap(owner.epoch),
        checkpoint: ReviewCheckpoint(id: "first")))
    XCTAssertTrue(f.workspace.reviews.isEmpty)
    let session = f.session
    f.session = "unrelated"
    _ = try await f.send(.heartbeat(interactive: true, cwd: f.git.root.path))
    f.register(active: true)
    f.session = session
    XCTAssertEqual(f.list().reviewBusy, false)
    let suite = "GalleyProofTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let delegate = AppDelegate(
      sessionStore: ViewerSessionStore(defaults: defaults), workspace: f.workspace)
    var reply: Bool?
    XCTAssertEqual(delegate.requestTermination { reply = $0 }, .terminateLater)
    // The working registration arrives between Quit's initial and final checks.
    f.register(active: true)
    try await waitUntil { reply != nil }
    XCTAssertEqual(reply, false)
    XCTAssertFalse(f.workspace.hasPendingClose)
    XCTAssertEqual(f.list().reviewBusy, true)
    XCTAssertEqual(
      delegate.requestTermination { _ in
        XCTFail("Quit should refuse active staged work immediately")
      }, .terminateCancel)
    f.register(active: false)
    XCTAssertEqual(
      f.list().reviewBusy, false,
      "A canceled, unpublished stage must not hold Quit after settlement")
    let pending = try XCTUnwrap(f.bridge.controller.inspect(owner.id))
    XCTAssertEqual(pending.pendingCheckpointID, "first")
    XCTAssertFalse(pending.pendingReady)
    XCTAssertTrue(pending.changes.isEmpty)
    reply = nil
    XCTAssertEqual(delegate.requestTermination { reply = $0 }, .terminateLater)
    try await waitUntil { reply != nil }
    XCTAssertEqual(reply, true)
    delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
    XCTAssertTrue(f.workspace.reviews.isEmpty)
    XCTAssertTrue(f.bridge.controller.submittedBatches(workspaceID: owner.id).isEmpty)
  }

  func testPreWindowStageRequiresTheWorkingRegistrationsLiveOwnerEpoch() async throws {
    var now = Date()
    let f = try Fixture(clock: { now })
    defer { f.dispose() }
    let claim = try await f.send(.claim(title: "First review"))
    let owner = try XCTUnwrap(claim.workspaces.first)
    let epoch = try XCTUnwrap(owner.epoch)
    f.register(active: true)
    XCTAssertEqual(f.list().reviewBusy, false, "A claim alone is not staging work")
    _ = try await f.send(
      .stage(workspaceID: owner.id, epoch: epoch, checkpoint: ReviewCheckpoint(id: "first")))
    XCTAssertEqual(f.list().reviewBusy, true)
    now += AgentReviewController.leaseDuration + 1
    XCTAssertNotNil(f.workspace.registeredSessions[f.session]?.activeGeneration)
    XCTAssertEqual(f.list().reviewBusy, false, "Quit need not wait for an expiry timer tick")
    _ = try await f.send(.heartbeat(interactive: true, cwd: f.git.root.path))
    XCTAssertEqual(f.list().reviewBusy, false)
    let reclaim = try await f.send(.claim(workspaceID: owner.id))
    let next = try XCTUnwrap(reclaim.workspaces.first)
    XCTAssertNotEqual(epoch, next.epoch)
    XCTAssertEqual(next.pendingCheckpointID, "first")
    XCTAssertEqual(
      f.list().reviewBusy, false, "The old epoch's stage cannot bind the new registration")
  }

  func testFirstStageIsBusyWhileGitResolvesButNotAfterFailedResolution() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    try f.git.commit("base")
    let claim = try await f.send(.claim(checkout: f.git.root.path))
    let owner = try XCTUnwrap(claim.workspaces.first)
    let epoch = try XCTUnwrap(owner.epoch)
    f.register(active: true)
    // Queue the inventory on this actor, then enter the handler in the same turn. Its first
    // suspension is the Git read; there is no durable checkpoint or window during that read.
    let inventory = Task { @MainActor in
      XCTAssertTrue(f.workspace.reviews.isEmpty)
      XCTAssertNil(f.bridge.controller.pendingApplication(workspaceID: owner.id))
      XCTAssertEqual(f.list().reviewBusy, true)
    }
    let response = await f.bridge.handle(
      ControlRequest(
        command: .review, sessionID: f.session, protocolVersion: 3, clientID: f.client,
        requestID: UUID().uuidString,
        review: .stage(
          workspaceID: owner.id, epoch: epoch,
          checkpoint: ReviewCheckpoint(
            id: "invalid",
            comparison: ReviewComparison(scope: .custom, base: "missing", target: "HEAD")))))
    await inventory.value
    XCTAssertFalse(response.ok)
    XCTAssertNil(f.bridge.controller.pendingApplication(workspaceID: owner.id))
    XCTAssertEqual(f.list().reviewBusy, false)
  }

  private func submitFileNote(_ model: RepositoryReviewModel, in review: ReviewWorkspaceWindow)
    async throws -> (String, ReviewFeedbackBatch)
  {
    model.addNote()
    let id = try XCTUnwrap(model.composingNoteID)
    model.updateComposedText(id, "Sent from this review")
    model.endComposing(id)
    review.presentationModel.submit()
    try await waitForSubmission(review)
    return (id, try XCTUnwrap(review.presentationModel.batches.first))
  }

  func testClosedReviewPrunesDeliveredAcknowledgedNotesAfterPendingCloseEnds() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let domain = f.bridge.controller
    let (review, model, epoch) = try await presentCodeReview(f)
    let (id, batch) = try await submitFileNote(model, in: review)
    review.close()
    try await waitUntil { f.workspace.reviews[review.id] == nil }
    _ = try await f.send(.receipt(batchID: batch.id))
    XCTAssertEqual(domain.submittedBatches(workspaceID: review.id).map(\.id), [batch.id])

    // An unrelated close decision also holds cleanup, even with no review window left.
    let close = try XCTUnwrap(f.workspace.closeCoordinator.begin(documents: []))
    _ = try await f.send(
      .acknowledge(workspaceID: review.id, epoch: epoch, changes: batch.changes.map(\.reference)))
    XCTAssertEqual(try domain.loadAnnotations(workspaceID: review.id, legacy: nil).map(\.id), [id])
    let held = domain.submittedFeedback(workspaceID: review.id)
    XCTAssertEqual(held.first?.isFullyAcknowledged, true)
    f.workspace.closeCoordinator.end(close)
    await f.bridge.processReadyReviews()
    XCTAssertTrue(domain.submittedBatches(workspaceID: review.id).isEmpty)
    XCTAssertTrue(try domain.loadAnnotations(workspaceID: review.id, legacy: nil).isEmpty)
    XCTAssertNil(f.workspace.reviews[review.id])
  }

  func testRestartPrunesClosedBatchButKeepsNoteReferencedByUnreceivedForward() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let (review, model, epoch) = try await presentCodeReview(f)
    let (id, batch) = try await submitFileNote(model, in: review)
    let forward = try f.bridge.controller.forwardFeedback(
      workspaceID: review.id, batchID: batch.id, expectedRecipient: f.session)
    review.close()
    try await waitUntil { f.workspace.reviews[review.id] == nil }

    // Quit after both pieces of evidence are durable but before deferred cleanup can run.
    let transaction = try XCTUnwrap(f.workspace.closeCoordinator.begin(documents: []))
    _ = try await f.send(.receipt(batchID: batch.id))
    _ = try await f.send(
      .acknowledge(workspaceID: review.id, epoch: epoch, changes: batch.changes.map(\.reference)))
    f.bridge.stop()
    f.workspace.closeCoordinator.end(transaction)
    let restored = WorkspaceController(suppressWindowPresentation: true, reviewStore: f.store)
    defer { restored.closeAllForShutdown() }
    await restored.reviewBridge.processReadyReviews()
    let domain = restored.reviewBridge.controller
    XCTAssertEqual(domain.submittedBatches(workspaceID: review.id), [forward])
    XCTAssertEqual(try domain.loadAnnotations(workspaceID: review.id, legacy: nil).map(\.id), [id])
    XCTAssertTrue(restored.reviews.isEmpty)
  }

  func testClosedReviewWaitsForDocumentBatchReceiptAfterAcknowledgment() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let owner = try await f.present()
    let domain = f.bridge.controller
    let doc = ReviewChangeReference(id: "document", revision: "saved")
    try domain.observeDocument(
      workspaceID: owner.id, resourceID: doc.id, path: f.draft.path, revision: doc.revision,
      saved: true)
    let batch = try domain.submitFeedback(
      workspaceID: owner.id, expectedRecipient: f.session, changes: [doc], text: "Read the file")
    try XCTUnwrap(f.workspace.reviews[owner.id]).close()
    try await waitUntil { f.workspace.reviews[owner.id] == nil }
    _ = try await f.send(
      .acknowledge(workspaceID: owner.id, epoch: try XCTUnwrap(owner.epoch), changes: [doc]))
    XCTAssertEqual(domain.submittedBatches(workspaceID: owner.id).map(\.id), [batch.id])
    _ = try await f.send(.receipt(batchID: batch.id))
    XCTAssertTrue(domain.submittedBatches(workspaceID: owner.id).isEmpty)
    XCTAssertEqual(domain.inspect(owner.id)?.changes.map(\.reference), [doc])
  }

  func testFullyAcknowledgedFeedbackIsPrunedButRevisedNotesAndPartialBatchesStay() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let (review, model, epoch) = try await presentCodeReview(f)
    let feedback = review.presentationModel
    var ids: [String] = []
    for text in ["Sent and acknowledged", "Revised after sending"] {
      model.addNote()
      let id = try XCTUnwrap(model.composingNoteID)
      model.updateComposedText(id, text)
      model.endComposing(id)
      ids.append(id)
    }
    try await waitUntil { feedback.canSubmit }
    feedback.submit()
    try await waitForSubmission(review)
    let batch = try XCTUnwrap(feedback.batches.first)
    XCTAssertEqual(batch.changes.count, 2)
    let revised = try XCTUnwrap(model.notes.firstIndex { $0.id == ids[1] })
    model.notes[revised].body = "Revised after sending, again"
    _ = try await f.send(.receipt(batchID: batch.id))

    // A partly acknowledged batch stays.
    _ = try await f.send(
      .acknowledge(workspaceID: review.id, epoch: epoch, changes: [batch.changes[0].reference]))
    await f.bridge.processReadyReviews()
    XCTAssertEqual(feedback.batches.map(\.id), [batch.id])
    XCTAssertEqual(model.notes.count, 2)

    // A live editor holds even fully acknowledged feedback. Done with unchanged text produces
    // no new ledger revision, but releases the deferred cleanup.
    model.editNote(ids[0])
    XCTAssertEqual(model.composingNoteID, ids[0])
    _ = try await f.send(
      .acknowledge(workspaceID: review.id, epoch: epoch, changes: batch.changes.map(\.reference)))
    await f.bridge.processReadyReviews()
    XCTAssertEqual(feedback.batches.map(\.id), [batch.id])
    model.endComposing(ids[0])
    await f.bridge.processReadyReviews()
    try await waitUntil { feedback.batches.isEmpty }
    XCTAssertEqual(model.notes.map(\.id), [ids[1]])
    XCTAssertEqual(model.notes.first?.body, "Revised after sending, again")
    XCTAssertEqual(feedback.notePhases[ids[1]], .draft)
    XCTAssertTrue(feedback.canSubmit)
    XCTAssertEqual(feedback.status()?.text, "Pi acknowledged your feedback")
    // A receipt retry for the old batch neither requeues it nor acknowledges the revised note.
    _ = try await f.send(.receipt(batchID: batch.id))
    let inbox = try await f.send(.receive)
    XCTAssertTrue(inbox.batches.isEmpty)
    XCTAssertEqual(feedback.notePhases[ids[1]], .draft)
    XCTAssertNil(feedback.error)
  }

  func testHumanViewStaysWhilePiCheckpointsMarkPiAndSupplyTheBase() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    try f.git.write("code.swift", "let n = 1\n")
    try f.git.commit("first")
    try f.git.write("code.swift", "let n = 2\n")
    try f.git.commit("second")
    let claim = try await f.send(.claim(checkout: f.git.root.path))
    let owner = try XCTUnwrap(claim.workspaces.first)
    let epoch = try XCTUnwrap(owner.epoch)
    _ = try await f.send(
      .stage(
        workspaceID: owner.id, epoch: epoch,
        checkpoint: ReviewCheckpoint(
          id: "one", comparison: ReviewComparison(scope: .custom, base: "HEAD~1", target: "HEAD"))))
    _ = try await f.send(.publish(workspaceID: owner.id, epoch: epoch, checkpointID: "one"))
    await f.bridge.processReadyReviews()
    let model = try XCTUnwrap(f.workspace.reviews[owner.id]?.model)
    try await waitUntil { !model.isLoading && model.comparison != nil }
    XCTAssertEqual(model.comparisonView, .pi)
    XCTAssertEqual(model.agentComparison?.selection.scope, .custom)

    model.showView(.uncommitted)
    try await waitUntil { !model.isLoading && model.comparisonView == .uncommitted }
    XCTAssertFalse(f.bridge.controller.followsAgentComparison(workspaceID: owner.id))
    try f.git.write("code.swift", "let n = 3\n")
    _ = try await f.send(
      .stage(
        workspaceID: owner.id, epoch: epoch,
        checkpoint: ReviewCheckpoint(
          id: "two",
          comparison: ReviewComparison(
            scope: .branchAndLocal, base: "main", sinceDivergence: true))))
    _ = try await f.send(.publish(workspaceID: owner.id, epoch: epoch, checkpointID: "two"))
    await f.bridge.processReadyReviews()
    XCTAssertEqual(
      f.workspace.reviews[owner.id]?.presentationModel.connection?.displayedCheckpointID, "two")
    XCTAssertEqual(model.comparisonView, .uncommitted)
    XCTAssertEqual(model.comparison?.selection.scope, .uncommitted)
    XCTAssertTrue(model.preference.agentUnseen)
    XCTAssertEqual(model.agentComparison?.selection.scope, .branchAndLocal)
    XCTAssertEqual(model.preference.base, ReviewBaseChoice(ref: "main", source: .pi))
    // A restart restores the human view and keeps Pi's comparison for its segment.
    let restored = try XCTUnwrap(f.bridge.controller.committedComparison(workspaceID: owner.id))
    XCTAssertEqual(restored.selection.scope, .uncommitted)
    XCTAssertEqual(restored.preference.view, .uncommitted)
    XCTAssertTrue(restored.preference.agentUnseen)
    XCTAssertEqual(restored.agentComparison?.selection.scope, .branchAndLocal)

    model.showView(.pi)
    try await waitUntil { !model.isLoading && model.comparisonView == .pi }
    XCTAssertEqual(model.comparison?.selection.scope, .branchAndLocal)
    XCTAssertFalse(model.preference.agentUnseen)
    XCTAssertTrue(f.bridge.controller.followsAgentComparison(workspaceID: owner.id))
    XCTAssertEqual(
      f.bridge.controller.comparisonPreference(workspaceID: owner.id)?.agentUnseen, false)
  }

  func testPreparationFailureWaitsForRetryOrNewCheckpointWithoutReplacingTheView() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    try f.git.write("code.swift", "let n = 1\n")
    try f.git.commit("first")
    let base = try f.git.git(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
    try f.git.write("code.swift", "let n = 2\n")
    try f.git.commit("second")
    let target = try f.git.git(["rev-parse", "HEAD"]).trimmingCharacters(
      in: .whitespacesAndNewlines)
    let claim = try await f.send(.claim(checkout: f.git.root.path))
    let owner = try XCTUnwrap(claim.workspaces.first)
    let epoch = try XCTUnwrap(owner.epoch)
    let comparison = ReviewComparison(scope: .custom, base: base, target: target)
    _ = try await f.send(
      .stage(
        workspaceID: owner.id, epoch: epoch,
        checkpoint: ReviewCheckpoint(id: "missing-object", comparison: comparison)))
    let object = f.git.root.appendingPathComponent(
      ".git/objects/\(target.prefix(2))/\(target.dropFirst(2))")
    let data = try Data(contentsOf: object)
    try FileManager.default.removeItem(at: object)
    _ = try await f.send(
      .publish(workspaceID: owner.id, epoch: epoch, checkpointID: "missing-object"))
    await f.bridge.processReadyReviews()
    XCTAssertTrue(f.workspace.reviews.isEmpty)
    let failed = try await f.send(.state(workspaceID: owner.id))
    XCTAssertEqual(failed.workspaces.first?.blockedReason?.contains("Review update failed"), true)
    try data.write(to: object)
    await f.bridge.processReadyReviews()
    XCTAssertTrue(f.workspace.reviews.isEmpty)
    _ = try await f.send(
      .stage(
        workspaceID: owner.id, epoch: epoch,
        checkpoint: ReviewCheckpoint(id: "retry", comparison: comparison)))
    _ = try await f.send(.publish(workspaceID: owner.id, epoch: epoch, checkpointID: "retry"))
    await f.bridge.processReadyReviews()
    XCTAssertEqual(f.workspace.reviews[owner.id]?.model?.comparison?.newEndpoint.revision, target)
  }

  func testUnavailableUnsavedRecordRequiresExplicitHumanDiscard() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let owner = try await f.present(drafts: [])
    let review = try XCTUnwrap(f.workspace.reviews[owner.id])
    try f.bridge.controller.observeDocument(
      workspaceID: owner.id, resourceID: "lost-buffer",
      path: f.draft.path, revision: "lost-revision", saved: false)
    let state = try await f.send(.state(workspaceID: owner.id))
    let lost = try XCTUnwrap(state.workspaces.first?.changes.first { $0.id == "lost-buffer" })
    XCTAssertTrue(review.presentationModel.unavailableEdits.contains(lost.reference))
    // Even an unattached editor at the same path can protect this saved recovery record.
    let standalone = f.workspace.open(f.draft, focus: false)
    await f.bridge.processReadyReviews()
    standalone.tab.setDisplayMode(.edit)
    await f.bridge.processReadyReviews()
    XCTAssertFalse(review.presentationModel.unavailableEdits.contains(lost.reference))
    standalone.finishClosing()
    await f.bridge.processReadyReviews()
    XCTAssertTrue(review.presentationModel.unavailableEdits.contains(lost.reference))
    review.presentationModel.onDiscardUnavailableEdit?(lost)
    let after = try await f.send(.state(workspaceID: owner.id))
    XCTAssertFalse(after.workspaces.first?.changes.contains { $0.id == "lost-buffer" } == true)
    XCTAssertEqual(try String(contentsOf: f.draft, encoding: .utf8), "Issue title\n\nBody")
  }

  func testUndoToSavedBytesIsAcknowledgableWithoutAnotherSave() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let owner = try await f.present()
    let review = try XCTUnwrap(f.workspace.reviews[owner.id])
    let document = try XCTUnwrap(review.bodyDocument)
    let view = document.tab.webView
    try await waitForJavaScript(view, "typeof window.renderSource === 'function'")
    document.tab.setDisplayMode(.edit)
    try await waitForJavaScript(view, "!document.getElementById('raw-source').readOnly")
    for text in ["Changed", "Issue title\n\nBody"] {
      let encoded = String(decoding: try JSONEncoder().encode(text), as: UTF8.self)
      _ = try await view.evaluateJavaScript(
        "document.getElementById('raw-source').value = \(encoded); document.getElementById('raw-source').dispatchEvent(new Event('input', {bubbles:true})); true"
      )
      let revision = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
      try await waitUntil {
        f.bridge.controller.inspect(owner.id)?.changes.contains { $0.revision == revision } == true
      }
    }
    let state = try await f.send(.state(workspaceID: owner.id))
    let change = try XCTUnwrap(state.workspaces.first?.changes.first)
    XCTAssertTrue(change.saved)
    XCTAssertFalse(change.acknowledged)
    XCTAssertFalse(document.tab.hasUnsavedEdits)
    let recovery = try XCTUnwrap(
      review.presentationModel.recovery.first { $0.id == "saved-revisions" })
    XCTAssertEqual(recovery.action, .savedEdits)
    review.presentationModel.perform(recovery)
    XCTAssertEqual(review.presentationModel.section, .drafts)
    XCTAssertEqual(review.presentationModel.savedEdits, [change])
    XCTAssertTrue(review.presentationModel.submitted.isEmpty)
    _ = try await f.send(
      .acknowledge(
        workspaceID: owner.id, epoch: try XCTUnwrap(owner.epoch), changes: [change.reference]))
    XCTAssertTrue(f.bridge.controller.inspect().first?.changes.allSatisfy(\.acknowledged) == true)
  }

  func testIdenticalNewGeneralNoteSurvivesReopenWithoutResendingTheOldComposition() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let owner = try await f.present(drafts: [])
    let review = try XCTUnwrap(f.workspace.reviews[owner.id])
    let feedback = review.presentationModel
    feedback.beginGeneral()
    feedback.draft.text = "Same general note"
    let first = feedback.draft
    feedback.submit()
    try await waitForSubmission(review)
    let batch = try XCTUnwrap(feedback.batches.first)
    _ = try await f.send(.receipt(batchID: batch.id))
    _ = try await f.send(
      .acknowledge(
        workspaceID: owner.id, epoch: try XCTUnwrap(owner.epoch),
        changes: batch.changes.map(\.reference)))
    XCTAssertTrue(feedback.batches.isEmpty)

    // Reconciling the old editor is not a request to submit the old note again.
    feedback.onEdit?(first)
    XCTAssertFalse(feedback.submissionEnabled)
    feedback.beginGeneral()
    feedback.draft.text = first.text  // Paste in a single edit; no intermediate revision.
    let replacement = try XCTUnwrap(feedback.eligibleChanges.first)
    XCTAssertNotEqual(replacement.revision, batch.changes.first?.revision)
    XCTAssertTrue(feedback.submissionEnabled)
    feedback.showingGeneralEditor = false
    let session = review.session()
    review.close()
    try await waitUntil { review.isClosed }

    try f.bridge.controller.reloadForRestoration()
    let reopened = f.workspace.openWorkspace(session)
    let restored = reopened.presentationModel
    XCTAssertEqual(restored.draft.text, first.text)
    XCTAssertNil(restored.draft.path)
    restored.onRetry?()
    XCTAssertEqual(restored.eligibleChanges, [replacement])
    let second = restored.draft
    restored.submit()
    try await waitForSubmission(reopened)
    let next = try XCTUnwrap(restored.batches.first)
    XCTAssertEqual(next.changes.map(\.reference), [replacement.reference])
    XCTAssertEqual(next.text, batch.text)
    XCTAssertNotEqual(next.id, batch.id)
    restored.draft = second  // Retry with a stale snapshot of the now-submitted composer.
    restored.onRetry?()
    XCTAssertNil(restored.error)
    XCTAssertTrue(restored.eligibleChanges.isEmpty)
    XCTAssertFalse(restored.submissionEnabled)
    restored.submit()
    try await waitForSubmission(reopened)
    XCTAssertEqual(restored.batches, [next])
  }

  func testRestoredLegacyGeneralDraftRetainsItsExactRevisionAndScope() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let claim = try await f.send(.claim(title: "Legacy review"))
    let owner = try XCTUnwrap(claim.workspaces.first)
    let text = "Please explain this document."
    // Use the pre-composition-ID payload and digest, not the current draft encoder.
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let data = try encoder.encode(["kind": "question", "path": f.draft.path, "text": text])
    let revision = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    let reference = ReviewChangeReference(id: "workspace-feedback", revision: revision)
    let encoded = String(decoding: data, as: UTF8.self)
    try f.bridge.controller.observeFeedbackDraft(
      workspaceID: owner.id, resourceID: reference.id, revision: revision, path: f.draft.path,
      text: encoded)
    try f.bridge.controller.reloadForRestoration()
    _ = try await f.send(.heartbeat(interactive: true, cwd: f.git.root.path))
    let reclaimed = try await f.send(.claim(workspaceID: owner.id))
    let review = f.workspace.openWorkspace(
      ReviewWorkspaceSession(drafts: [], selectedDraftPath: nil, frame: nil, id: owner.id))
    let feedback = review.presentationModel
    XCTAssertEqual(feedback.draft.path, f.draft.path)
    XCTAssertEqual(feedback.draft.kind, "question")
    XCTAssertEqual(feedback.draft.text, text)
    feedback.onRetry?()
    XCTAssertEqual(
      f.bridge.controller.privateFeedbackDraft(workspaceID: owner.id, resourceID: reference.id),
      encoded)
    feedback.submit()
    try await waitForSubmission(review)
    let batch = try XCTUnwrap(feedback.batches.first)
    XCTAssertEqual(batch.changes.map(\.reference), [reference])
    XCTAssertEqual(batch.text, "General note — \(f.draft.path):\n\(text)")

    feedback.beginGeneral(path: f.draft.path)
    feedback.draft.kind = "question"
    feedback.draft.text = text
    let replacement = try XCTUnwrap(feedback.eligibleChanges.first)
    XCTAssertEqual(replacement.path, f.draft.path)
    XCTAssertNotEqual(replacement.reference, reference)
    let received = try await f.send(.receive)
    XCTAssertEqual(received.batches, [batch])
    _ = try await f.send(.receipt(batchID: batch.id))
    _ = try await f.send(
      .acknowledge(
        workspaceID: owner.id, epoch: try XCTUnwrap(reclaimed.workspaces.first?.epoch),
        changes: [reference]))
    XCTAssertEqual(feedback.eligibleChanges, [replacement])
  }

  func testSuccessfulSubmissionRetiresComposerAndShowsExactHistory() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let owner = try await f.present()
    let review = try XCTUnwrap(f.workspace.reviews[owner.id])
    let feedback = review.presentationModel
    feedback.beginGeneral(path: f.draft.path)
    feedback.draft.kind = "question"
    feedback.draft.text = "Explain this document"
    feedback.submit()
    XCTAssertTrue(feedback.isSubmitting)
    XCTAssertFalse(review.confirmClosing())
    try await waitForSubmission(review)
    XCTAssertNil(feedback.notice)
    XCTAssertFalse(feedback.showing)
    XCTAssertEqual(feedback.draft.text, "")
    XCTAssertNil(feedback.draft.path)
    XCTAssertEqual(feedback.draft.kind, "change")
    let batch = try XCTUnwrap(feedback.submitted.first?.batch)
    let recovery = try XCTUnwrap(feedback.recovery.first { $0.id == "acknowledgment" })
    XCTAssertEqual(recovery.action, .submitted)
    feedback.perform(recovery)
    XCTAssertEqual(feedback.section, .submitted)
    XCTAssertTrue(feedback.showing)
    feedback.showing = false
    XCTAssertTrue(batch.text.contains(f.draft.path))
    XCTAssertTrue(batch.text.contains("Explain this document"))
    XCTAssertEqual(feedback.submitted.first?.title, ReviewFeedbackPhase.submitted.title)
    XCTAssertEqual(feedback.status()?.tone, .progress)
    _ = try await f.send(.receipt(batchID: batch.id))
    XCTAssertEqual(feedback.submitted.first?.title, ReviewFeedbackPhase.received.title)
    XCTAssertEqual(feedback.status()?.tone, .progress)
    _ = try await f.send(
      .acknowledge(
        workspaceID: owner.id, epoch: try XCTUnwrap(owner.epoch),
        changes: batch.changes.map(\.reference)))
    // A fully acknowledged batch is pruned; the send status reports acknowledgment.
    XCTAssertTrue(feedback.submitted.isEmpty)
    XCTAssertEqual(feedback.status()?.text, "Pi acknowledged your feedback")
    XCTAssertFalse(review.window?.isVisible == true)
  }

  func testSubmissionCapturesLateEditorInputWithoutSendingOrDiscardingIt() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let owner = try await f.present()
    let review = try XCTUnwrap(f.workspace.reviews[owner.id])
    let document = try XCTUnwrap(review.bodyDocument)
    let view = document.tab.webView
    try await waitForJavaScript(view, "typeof window.renderSource === 'function'")
    document.tab.setDisplayMode(.edit)
    try await waitForJavaScript(view, "!document.getElementById('raw-source').readOnly")
    review.presentationModel.draft.text = "A ready general note"
    _ = try await view.evaluateJavaScript(
      "document.getElementById('raw-source').value = 'Input before its notification'; true")
    XCTAssertFalse(document.tab.hasUnsavedEdits)
    review.presentationModel.showing = true
    review.presentationModel.submit()
    try await waitForSubmission(review)
    XCTAssertTrue(document.tab.hasUnsavedEdits)
    XCTAssertFalse(document.tab.isTerminationPending)
    XCTAssertTrue(review.presentationModel.showing)
    XCTAssertEqual(review.presentationModel.draft.text, "A ready general note")
    XCTAssertTrue(review.presentationModel.submitted.isEmpty)
    XCTAssertNotNil(review.presentationModel.notice)
    let source =
      try await view.evaluateJavaScript("document.getElementById('raw-source').value") as? String
    XCTAssertEqual(source, "Input before its notification")
    XCTAssertEqual(try String(contentsOf: f.draft, encoding: .utf8), "Issue title\n\nBody")
  }

  func testReadOnlyHistoryDoesNotHoldAReadyCheckpointAndPrivateDraftNamesHumanAction() async throws
  {
    let f = try Fixture()
    defer { f.dispose() }
    let owner = try await f.present()
    let review = try XCTUnwrap(f.workspace.reviews[owner.id])
    review.presentationModel.showSubmitted()
    _ = try await f.send(
      .stage(
        workspaceID: owner.id, epoch: try XCTUnwrap(owner.epoch),
        checkpoint: ReviewCheckpoint(id: "second", title: "New title")))
    _ = try await f.send(
      .publish(workspaceID: owner.id, epoch: try XCTUnwrap(owner.epoch), checkpointID: "second"))
    await f.bridge.processReadyReviews()
    XCTAssertEqual(review.workspaceTitle, "New title")
    review.presentationModel.draft.text = "Private question"
    let reason = try XCTUnwrap(
      review.presentationModel.recovery.first { $0.id == "private-drafts" })
    XCTAssertEqual(reason.actor, .you)
    XCTAssertEqual(reason.action, .feedback)
  }

  func testOmittedComparisonDoesNotResolveHEADForAPresentationOnlyUpdate() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    try f.git.write("code.swift", "let n = 1\n")
    try f.git.commit("Base")
    let base = try f.git.git(["rev-parse", "HEAD"]).trimmingCharacters(in: .newlines)
    try f.git.write("code.swift", "let n = 2\n")
    try f.git.commit("Target")
    let target = try f.git.git(["rev-parse", "HEAD"]).trimmingCharacters(in: .newlines)
    let claimed = try await f.send(.claim(checkout: f.git.root.path))
    let owner = try XCTUnwrap(claimed.workspaces.first)
    let epoch = try XCTUnwrap(owner.epoch)
    _ = try await f.send(
      .stage(
        workspaceID: owner.id, epoch: epoch,
        checkpoint: ReviewCheckpoint(
          id: "pinned", comparison: ReviewComparison(scope: .custom, base: base, target: target))))
    _ = try await f.send(.publish(workspaceID: owner.id, epoch: epoch, checkpointID: "pinned"))
    await f.bridge.processReadyReviews()
    let review = try XCTUnwrap(f.workspace.reviews[owner.id])
    let model = try XCTUnwrap(review.model)
    try f.git.write(".git/refs/heads/main", String(repeating: "1", count: 40) + "\n")
    _ = try await f.send(
      .stage(
        workspaceID: owner.id, epoch: epoch,
        checkpoint: ReviewCheckpoint(id: "layout", title: "Presentation only")))
    _ = try await f.send(.publish(workspaceID: owner.id, epoch: epoch, checkpointID: "layout"))
    await f.bridge.processReadyReviews()
    XCTAssertEqual(review.workspaceTitle, "Presentation only")
    XCTAssertTrue(review.model === model)
    XCTAssertEqual(model.comparison?.newEndpoint.revision, target)
  }

  func testRecoveryActorUsesBlockerKindNotMessageWording() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let owner = try await f.present(drafts: [])
    let review = try XCTUnwrap(f.workspace.reviews[owner.id])
    _ = try await f.send(
      .stage(
        workspaceID: owner.id, epoch: try XCTUnwrap(owner.epoch),
        checkpoint: ReviewCheckpoint(id: "held", title: "Held update")))
    _ = try await f.send(
      .publish(workspaceID: owner.id, epoch: try XCTUnwrap(owner.epoch), checkpointID: "held"))
    for (kind, text, actor, tone) in [
      (
        ReviewUpdateBlocker.Kind.restage, "The source context no longer matches.",
        WorkspaceRecovery.Actor.pi, WorkspaceTone.attention
      ),
      (.human, "A human message containing claim and stage again.", .you, .attention),
      (.interaction, "Waiting for the reader.", .automatic, .progress),
      (.failure, "Waiting for the reader.", .you, .negative),
    ] {
      f.bridge.controller.presentationBlocker = { _ in ReviewUpdateBlocker(kind, text) }
      await f.bridge.processReadyReviews()
      let held = try XCTUnwrap(review.presentationModel.recovery.first { $0.id == "held-update" })
      XCTAssertEqual(held.actor, actor)
      XCTAssertEqual(held.tone, tone)
      XCTAssertEqual(f.bridge.controller.inspect().first?.blockedReason, text)
      var refreshed: [String] = []
      f.bridge.didRefreshPresentation = { refreshed.append($0) }
      await f.bridge.processReadyReviews()
      XCTAssertTrue(refreshed.isEmpty, "An unchanged blocker must not rebuild the presentation")
    }
    f.bridge.controller.presentationBlocker = { _ in nil }
    await f.bridge.processReadyReviews()
    XCTAssertEqual(review.workspaceTitle, "Held update")
  }

  func testPrivateRemovalConfirmsBeforeChangingPersistedFeedback() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let owner = try await f.present()
    let review = try XCTUnwrap(f.workspace.reviews[owner.id])
    let feedback = review.presentationModel
    feedback.draft.text = "Retain this private feedback"
    let before = f.bridge.controller.privateFeedbackDraft(
      workspaceID: owner.id, resourceID: "workspace-feedback")
    XCTAssertNotNil(before)
    feedback.removeGeneral()
    XCTAssertEqual(
      f.bridge.controller.privateFeedbackDraft(
        workspaceID: owner.id, resourceID: "workspace-feedback"), before)
    XCTAssertTrue(
      review.automaticUpdateBlocker(now: Date())?.message.contains("confirmation") == true)
    feedback.removalCandidate = nil
    XCTAssertEqual(feedback.draft.text, "Retain this private feedback")
    feedback.removeGeneral()
    feedback.confirmRemoval()
    XCTAssertNil(
      f.bridge.controller.privateFeedbackDraft(
        workspaceID: owner.id, resourceID: "workspace-feedback"))
    XCTAssertTrue(feedback.submitted.isEmpty)
  }

  func testCompactNavigationRevealsContentAndEditorWithoutLosingDrafts() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    try f.git.write("code.swift", "old\n")
    try f.git.commit("base")
    try f.git.write("code.swift", "new\n")
    let review = try await f.workspace.openReview(f.git.root, focus: false)
    let document = try f.workspace.attachDraft(f.draft, to: review, role: .body, focus: false)
    let model = try XCTUnwrap(review.model)
    let window = try XCTUnwrap(review.window)
    window.orderBack(nil)
    window.setContentSize(NSSize(width: 900, height: 780))
    window.contentView?.layoutSubtreeIfNeeded()
    let body = try XCTUnwrap(review.tabView.superview as? WorkspaceContentView)
    body.layoutSubtreeIfNeeded()
    try await waitUntil { !model.isLoading && model.location != nil }
    model.selectFile("code.swift")
    try await waitUntil { !model.isLoadingFile && model.location?.file.path == "code.swift" }
    model.addNote()
    model.notes[0].body = "Keep this annotation"
    let note = try XCTUnwrap(model.notes.first)
    let feedback = review.presentationModel
    feedback.draft.text = "Keep general feedback too"
    feedback.showDrafts()
    XCTAssertTrue(body.readingView.isHidden)
    feedback.onShowNote?(note.id)
    XCTAssertFalse(feedback.showing)
    XCTAssertFalse(body.readingView.isHidden)
    XCTAssertTrue(review.isCodeSelected)
    XCTAssertEqual(model.selectedPath, "code.swift")
    XCTAssertEqual(model.notes, [note])
    feedback.showDrafts()
    feedback.onSelectDocument?(f.draft.path)
    XCTAssertTrue(review.selectedDocument === document)
    XCTAssertFalse(feedback.showing)
    feedback.showDrafts()
    review.selectTab(number: 1)
    XCTAssertTrue(review.isCodeSelected)
    XCTAssertFalse(feedback.showing)
    feedback.showDrafts()
    review.stepTab(backwards: false)
    XCTAssertTrue(review.selectedDocument === document)
    XCTAssertFalse(feedback.showing)

    let tab = document.tab
    try await waitForJavaScript(tab.webView, "typeof window.renderSource === 'function'")
    tab.setDisplayMode(.edit)
    try await waitForJavaScript(tab.webView, "!document.getElementById('raw-source').readOnly")
    _ = try await tab.webView.evaluateJavaScript(
      "document.getElementById('raw-source').value = 'Private editor buffer'; true")
    tab.setDisplayMode(.raw)
    try await waitUntil { tab.displayMode == .raw && !tab.isTransitioning }
    XCTAssertTrue(tab.hasUnsavedEdits)
    feedback.showDrafts()
    feedback.onOpenEditor?(f.draft.path)
    try await waitForJavaScript(
      tab.webView,
      "document.getElementById('raw-source').value === 'Private editor buffer' && !document.getElementById('raw-source').readOnly"
    )
    XCTAssertEqual(tab.displayMode, .edit)
    XCTAssertFalse(feedback.showing)
    XCTAssertTrue(tab.hasUnsavedEdits)
    XCTAssertEqual(feedback.draft.text, "Keep general feedback too")
    XCTAssertEqual(try String(contentsOf: f.draft, encoding: .utf8), "Issue title\n\nBody")

    window.setContentSize(NSSize(width: 1420, height: 780))
    window.contentView?.layoutSubtreeIfNeeded()
    body.layoutSubtreeIfNeeded()
    feedback.showDrafts()
    feedback.onShowNote?(note.id)
    XCTAssertFalse(body.compact)
    XCTAssertTrue(feedback.showing)  // The desktop inspector can stay docked.
    XCTAssertFalse(body.readingView.isHidden)
    XCTAssertEqual(window.alphaValue, 0)
    XCTAssertFalse(window.isKeyWindow)
  }

  func testUnavailableShowKeepsDocumentFeedbackAndCodeSelection() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    try f.git.write("a.txt", "base\n")
    try f.git.commit("base")
    try f.git.write("a.txt", "work\n")
    try f.git.write("z.txt", "private work\n")
    let review = try await f.workspace.openReview(f.git.root, focus: false)
    let document = try f.workspace.attachDraft(f.draft, to: review, role: .body, focus: false)
    let model = try XCTUnwrap(review.model)
    try await waitUntil { !model.isLoading && model.location != nil }
    model.selectFile("z.txt")
    try await waitUntil { model.location?.file.path == "z.txt" }
    model.addNote()
    let id = try XCTUnwrap(model.composingNoteID)
    model.updateComposedText(id, "Keep the original anchor")
    model.endComposing(id)
    let note = try XCTUnwrap(model.notes.first { $0.id == id })
    model.showView(.commits)
    try await waitUntil { model.comparisonView == .commits && model.selectedPath == "a.txt" }
    try FileManager.default.removeItem(at: f.git.root.appendingPathComponent("z.txt"))
    let originalView = model.comparison?.identity
    let feedback = review.presentationModel
    review.select(document)
    feedback.showDrafts()
    feedback.onShowNote?(id)
    try await waitUntil { feedback.notice?.contains("z.txt") == true }
    XCTAssertTrue(feedback.notice?.contains("Outdated") == true)
    XCTAssertTrue(review.selectedDocument === document)
    XCTAssertTrue(feedback.showing)
    XCTAssertEqual(model.comparison?.identity, originalView)
    XCTAssertEqual(model.comparisonView, .commits)
    XCTAssertEqual(model.selectedPath, "a.txt")
    XCTAssertEqual(model.notes.first { $0.id == id }, note)
  }

  func testDocumentCommentCallbackTracksAttachmentWithoutRetargetingExistingText() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let owner = try await f.present()
    let review = try XCTUnwrap(f.workspace.reviews[owner.id])
    let document = try XCTUnwrap(review.bodyDocument)
    XCTAssertNotNil(document.tab.onReviewComment)
    document.tab.onReviewComment?("First line\n\nLast line")
    XCTAssertEqual(review.presentationModel.draft.path, f.draft.path)
    XCTAssertEqual(review.presentationModel.draft.text, "> First line\n> \n> Last line\n\n")
    review.presentationModel.draft.text += "Please clarify."
    document.tab.onReviewComment?("Second passage")
    XCTAssertTrue(
      review.presentationModel.draft.text.hasSuffix("Please clarify.\n\n> Second passage\n\n"))
    review.presentationModel.draft.path = nil
    review.presentationModel.draft.text = "Whole review feedback"
    document.tab.onReviewComment?("Do not add this passage")
    XCTAssertNil(review.presentationModel.draft.path)
    XCTAssertTrue(review.presentationModel.generalScopeNotice?.contains("Whole review") == true)
    f.workspace.detachDraft(document, focus: false)
    XCTAssertNil(document.tab.onReviewComment)
    let attached = try f.workspace.attachDraft(f.draft, to: review, role: .body, focus: false)
    XCTAssertTrue(attached === document)
    XCTAssertNotNil(document.tab.onReviewComment)
    XCTAssertEqual(review.presentationModel.draft.text, "Whole review feedback")
  }

  private func waitForSubmission(
    _ review: ReviewWorkspaceWindow, file: StaticString = #filePath, line: UInt = #line
  ) async throws {
    try await waitUntil(file: file, line: line) { !review.presentationModel.isSubmitting }
  }

  @MainActor
  final class Fixture {
    let git: GitReviewFixture
    let draft: URL
    let store: ReviewMetadataStore
    let workspace: WorkspaceController
    var bridge: WorkspaceReviewBridge { workspace.reviewBridge }
    var session = "session"
    var client = "client"

    init(
      clock: @escaping () -> Date = Date.init,
      beforeCommit: ((AgentReviewPersistedState) throws -> Void)? = nil
    ) throws {
      git = try GitReviewFixture()
      draft = git.root.appendingPathComponent("issue.md")
      try "Issue title\n\nBody".write(to: draft, atomically: true, encoding: .utf8)
      store = ReviewMetadataStore(directory: git.root.appendingPathComponent(".git/review"))
      workspace = WorkspaceController(
        suppressWindowPresentation: true, reviewStore: store,
        agentStore: AgentReviewStore(fileURL: store.agentStateURL, beforeCommit: beforeCommit),
        reviewClock: clock)
      _ = try bridge.controller.perform(
        ControlRequest(
          command: .review, sessionID: session,
          protocolVersion: ControlEndpoint.protocolVersion, clientID: client,
          requestID: UUID().uuidString,
          review: .heartbeat(interactive: true, cwd: git.root.path)))
    }

    func send(_ operation: ReviewControlOperation, requestID: String = UUID().uuidString)
      async throws -> ReviewControlResult
    {
      let response = await bridge.handle(
        ControlRequest(
          command: .review, sessionID: session,
          protocolVersion: ControlEndpoint.protocolVersion, clientID: client,
          requestID: requestID,
          review: operation))
      guard response.ok, let result = response.review else {
        throw GitReviewError(message: response.error ?? "No review response")
      }
      return result
    }

    func present(drafts: [ReviewAttachment]? = nil) async throws -> ReviewWorkspacePublicState {
      let response = try await send(.claim(title: "Issue draft"))
      let owner = try XCTUnwrap(response.workspaces.first)
      _ = try await send(
        .stage(
          workspaceID: owner.id, epoch: try XCTUnwrap(owner.epoch),
          checkpoint: ReviewCheckpoint(
            id: "first", drafts: drafts ?? [ReviewAttachment(path: draft.path, role: .body)])))
      _ = try await send(
        .publish(workspaceID: owner.id, epoch: try XCTUnwrap(owner.epoch), checkpointID: "first"))
      await bridge.processReadyReviews()
      return owner
    }

    func takeOver(_ workspaceID: String, as newSession: String) async throws {
      _ = try await send(.disconnect)
      session = newSession
      client = newSession + "-client"
      _ = try await send(.heartbeat(interactive: true, cwd: git.root.path))
      _ = try await send(.claim(workspaceID: workspaceID))
    }

    func register(active: Bool) {
      let reply = workspace.handleControlRequest(
        ControlRequest(
          command: .sessionRegister, sessionID: session,
          protocolVersion: ControlEndpoint.protocolVersion, clientID: client,
          activityGeneration: 1, activityActive: active))
      XCTAssertTrue(reply.ok, reply.error ?? "")
    }

    func list() -> ControlResponse {
      workspace.handleControlRequest(ControlRequest(command: .list))
    }

    func dispose() {
      bridge.stop()
      for review in workspace.orderedReviews { review.finishClosing() }
      for document in Array(workspace.controllers) { document.finishClosing() }
      git.remove()
    }
  }
}
