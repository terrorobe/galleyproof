import XCTest

@testable import GalleyProof

@MainActor
final class WorkspaceFeedbackUITests: XCTestCase {
  func testConnectionAndSubmissionStatesRemainDistinct() {
    let model = WorkspacePresentationModel()
    XCTAssertEqual(model.connectionStatus.text, "No Pi session")
    XCTAssertEqual(model.connectionStatus.tone, .neutral)
    model.error = "Could not persist feedback"
    XCTAssertEqual(model.disabledSendStatus?.text, "Could not persist feedback")
    XCTAssertEqual(model.disabledSendStatus?.tone, .negative)
    model.error = nil
    let pending = ReviewChange(
      id: "annotation:exact-id", revision: "revision-one", kind: .annotation, saved: true)
    let acknowledged = ReviewChange(
      id: "document:exact-id", revision: "revision-two", kind: .document, saved: true,
      acknowledged: true)
    model.connection = connection(
      changes: [pending, acknowledged], ready: true, blocked: "A selection gesture is in progress.")
    XCTAssertEqual(model.connectionStatus.text, "Pi connected")
    XCTAssertEqual(model.connectionStatus.tone, .positive)
    XCTAssertEqual(model.pendingChanges, [pending])
    XCTAssertEqual(model.connection?.ownerSessionID, "new-owner-exact-session-id")
    model.connection = connection(ready: true)
    XCTAssertEqual(model.connectionStatus.text, "Pi connected")
    model.connection = connection(pending: "checkpoint-two")
    XCTAssertEqual(model.connectionStatus.text, "Pi connected")
    model.isWorking = true
    XCTAssertEqual(model.connectionStatus.text, "Pi working")
    XCTAssertEqual(model.connectionStatus.tone, .progress)
    model.connection = connection(active: false)
    XCTAssertEqual(model.connectionStatus.text, "Pi disconnected")
    XCTAssertEqual(model.connectionStatus.tone, .attention)
  }

  func testToolbarPreservesStatusPrecedenceAndActions() {
    let model = WorkspacePresentationModel()
    let hold = WorkspaceRecovery(
      id: "hold", actor: .pi, message: "Reconnect", tone: .attention, prominent: true)
    let failure = WorkspaceRecovery(
      id: "failure", actor: .you, message: "Could not save", tone: .negative, action: .retrySaving)
    let code = WorkspaceStatus(
      id: "pi-checkpoint", text: "Pi checkpoint ready", symbol: "sparkles", tone: .progress,
      actionTitle: "Show", action: .showPi)
    model.recovery = [hold, failure]
    model.isWorking = true
    model.receipt = "Sent"
    XCTAssertEqual(model.status(code: code)?.tone, .negative)
    XCTAssertEqual(model.status(code: code)?.action, .recovery(failure))
    model.recovery = [hold]
    XCTAssertEqual(model.status(code: code), code)
    XCTAssertEqual(model.status()?.tone, .attention)
    model.recovery = []
    XCTAssertEqual(model.status()?.tone, .progress)
    model.isWorking = false
    XCTAssertEqual(model.status()?.tone, .positive)
    XCTAssertEqual(model.status()?.action, .dismissReceipt)
    model.receipt = nil
    XCTAssertNil(model.status())
  }

  func testQuietStatusDescribesPendingPresentationNotApprovalOrSubmission() {
    let model = WorkspacePresentationModel()
    XCTAssertEqual(model.pendingUpdateSummary, "No Pi update pending")
    model.connection = connection(pending: "checkpoint-two")
    XCTAssertEqual(model.pendingUpdateSummary, "Pi update staged")
    model.connection = connection(pending: "checkpoint-two", ready: true)
    XCTAssertEqual(model.pendingUpdateSummary, "Pi update ready")
    model.connection = connection(active: false)
    model.draft.text = "Private, unsent feedback"
    XCTAssertEqual(model.pendingUpdateSummary, "No Pi update pending")
    XCTAssertEqual(model.draft.text, "Private, unsent feedback")
  }

  func testOnlyExplicitSubmissionAndForwardingInvokeCoordinatorCallbacks() {
    let model = WorkspacePresentationModel()
    let batch = ReviewFeedbackBatch(
      id: "submitted-batch", workspaceID: "workspace",
      recipientSessionID: "original-owner-exact-id",
      checkpointID: "checkpoint-one", createdAt: "2026-10-25T12:00:00Z",
      changes: [
        ReviewChange(id: "change", revision: "submitted-revision", kind: .feedback, saved: true)
      ],
      text: "Already submitted feedback", delivered: true)
    var submissions = 0
    var forwarded: [ReviewFeedbackBatch] = []
    var edits: [WorkspaceFeedbackDraft] = []
    model.onSubmit = { recipient in
      XCTAssertEqual(recipient, "new-owner-exact-session-id")
      submissions += 1
    }
    model.onForward = { confirmation in
      XCTAssertEqual(confirmation.recipient, "new-owner-exact-session-id")
      forwarded.append(confirmation.batch)
    }
    model.onEdit = { edits.append($0) }
    model.connection = connection()
    model.recipient = "new-owner-exact-session-id"
    model.submitted = [ReviewSubmittedFeedback(batch: batch, acknowledged: [])]
    model.draft.text = "Unsubmitted private draft"
    let draft = model.draft
    model.draft = draft
    XCTAssertEqual(edits, [draft])
    XCTAssertTrue(forwarded.isEmpty)
    XCTAssertEqual(submissions, 0)
    model.submit()
    XCTAssertEqual(submissions, 0)
    model.canSubmit = true
    model.submit()
    XCTAssertEqual(submissions, 1)
    XCTAssertEqual(model.draft, draft)
    XCTAssertTrue(model.canForward(batch))
    model.forward(batch)
    XCTAssertTrue(forwarded.isEmpty)
    XCTAssertEqual(model.forwardConfirmation?.recipient, "new-owner-exact-session-id")
    model.confirmForward()
    XCTAssertEqual(forwarded, [batch])
    XCTAssertEqual(model.batches, [batch])
    XCTAssertEqual(model.batches.first?.recipientSessionID, "original-owner-exact-id")
    XCTAssertEqual(model.draft, draft)
    XCTAssertEqual(submissions, 1)

    model.error = "Could not save feedback"
    XCTAssertFalse(model.canForward(batch))
    model.forward(batch)
    model.submit()
    XCTAssertEqual(forwarded, [batch])
    XCTAssertEqual(submissions, 1)
    model.error = nil
    model.connection = connection(active: false)
    XCTAssertFalse(model.canForward(batch))
    model.connection = connection(owner: batch.recipientSessionID)
    XCTAssertFalse(model.canForward(batch))
    model.connection = connection(owner: batch.recipientSessionID, changes: batch.changes)
    XCTAssertTrue(model.canForward(batch))
    model.connection = connection()
    model.submitted = []
    XCTAssertFalse(model.canForward(batch))
  }

  private func connection(
    owner: String = "new-owner-exact-session-id", active: Bool = true,
    changes: [ReviewChange] = [], pending: String? = nil, ready: Bool = false,
    blocked: String? = nil
  ) -> ReviewWorkspacePublicState {
    ReviewWorkspacePublicState(
      id: "workspace", title: "Review", root: nil, epoch: "epoch", ownerSessionID: owner,
      ownerActive: active, isOpen: true, drafts: [], displayedCheckpointID: "checkpoint-one",
      pendingCheckpointID: pending, pendingReady: ready, blockedReason: blocked, changes: changes)
  }
}
