import AppKit
import XCTest

@testable import GalleyProof

@MainActor
final class WorkspaceFeedbackRefinementTests: XCTestCase {
  func testDurableSuccessRetiresOnlySubmittedDraftAndReturnsToReview() {
    let model = WorkspacePresentationModel()
    model.beginGeneral(path: "/review/body.md")
    model.draft.text = "Explain this"
    let sent = model.draft
    let revision = model.inputRevision
    var visibility: [Bool] = []
    var announcements: [String] = []
    model.onVisibilityChange = { visibility.append($0) }
    model.onAnnounce = { announcements.append($0) }
    model.submittedSuccessfully(batch(), draft: sent, inputRevision: revision)
    XCTAssertFalse(model.showing)
    XCTAssertFalse(model.showingGeneralEditor)
    XCTAssertEqual(model.draft.text, "")
    XCTAssertNil(model.draft.path)
    XCTAssertEqual(visibility, [false])
    XCTAssertTrue(announcements.first?.contains("submitted locally") == true)
    XCTAssertNotNil(model.receipt)
  }

  func testNewerInputIsNotClearedOrHiddenByAnOlderSuccess() {
    let model = WorkspacePresentationModel()
    model.beginGeneral()
    model.draft.text = "First revision"
    let sent = model.draft
    let revision = model.inputRevision
    model.draft.text = "A newer revision"
    model.submittedSuccessfully(batch(), draft: sent, inputRevision: revision)
    XCTAssertTrue(model.showing)
    XCTAssertEqual(model.draft.text, "A newer revision")
  }

  func testAnnotationOnlySuccessDoesNotEraseAnUnsentGeneralDraft() {
    let model = WorkspacePresentationModel()
    model.beginGeneral()
    model.draft.text = "Keep this unsent"
    let original = model.draft
    model.submittedSuccessfully(
      batch(id: "annotation-one"), draft: original,
      inputRevision: model.inputRevision - 1)
    XCTAssertEqual(model.draft, original)
    XCTAssertTrue(model.showing)
  }

  func testNavigationCannotRetargetAnExistingGeneralNote() {
    let model = WorkspacePresentationModel()
    model.beginGeneral(path: "/review/first.md")
    model.draft.text = "Document question"
    model.selectedPath = "/review/second.md"
    model.beginGeneral(path: "/review/second.md")
    XCTAssertEqual(model.draft.path, "/review/first.md")
    XCTAssertTrue(model.generalScopeNotice?.contains("first.md") == true)
    model.removeGeneral()
    XCTAssertEqual(model.draft.path, "/review/first.md")
    model.confirmRemoval()
    model.beginGeneral(path: "/review/second.md")
    XCTAssertNil(model.generalScopeNotice)
    XCTAssertEqual(model.draft.path, "/review/second.md")
  }

  func testLegacyGeneralDraftKeepsItsIdentityAndRequiresExactRemovalConfirmation() throws {
    let model = WorkspacePresentationModel()
    model.draft = try JSONDecoder().decode(
      WorkspaceFeedbackDraft.self, from: Data(#"{"kind":"change","text":"\u00e9"}"#.utf8))
    let original = model.draft
    let revision = model.inputRevision
    model.removeGeneral()
    model.draft.text = "e\u{301}"
    XCTAssertGreaterThan(model.inputRevision, revision)
    XCTAssertFalse(model.canConfirmRemoval)
    model.confirmRemoval()
    model.submittedSuccessfully(batch(), draft: original, inputRevision: revision)
    XCTAssertEqual(Data(model.draft.text.utf8), Data([0x65, 0xcc, 0x81]))
    let encoded = try JSONEncoder().encode(model.draft)
    let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    XCTAssertNil(object["compositionID"])
    XCTAssertNil(object["path"])
  }

  func testRemovingGeneralFeedbackRequiresConfirmationOfTheUnchangedDraft() {
    let model = WorkspacePresentationModel()
    model.beginGeneral(path: "/review/body.md")
    model.draft.text = "Private feedback"
    model.draft.kind = "question"
    let original = model.draft
    model.removeGeneral()
    XCTAssertEqual(model.draft, original)
    XCTAssertEqual(model.removalCandidate, .general(original))
    XCTAssertTrue(model.canConfirmRemoval)
    model.removalCandidate = nil  // Cancel preserves scope, intent, and text.
    XCTAssertEqual(model.draft, original)
    model.removeGeneral()
    model.draft.text = "Newer input"
    XCTAssertFalse(model.canConfirmRemoval)
    model.confirmRemoval()
    XCTAssertEqual(model.draft.text, "Newer input")
    XCTAssertNotNil(model.notice)
    model.removeGeneral()
    model.isSubmitting = true
    XCTAssertFalse(model.canConfirmRemoval)
    model.isSubmitting = false
    model.confirmRemoval()
    XCTAssertEqual(model.draft.text, "")
    XCTAssertNil(model.draft.path)
    XCTAssertEqual(model.draft.kind, "change")
    XCTAssertFalse(model.showingGeneralEditor)
    XCTAssertNil(model.removalCandidate)
    model.beginGeneral()
    model.removeGeneral()  // Empty placeholders need no confirmation.
    XCTAssertNil(model.removalCandidate)
    XCTAssertFalse(model.showingGeneralEditor)
  }

  func testAnnotationRemovalKeepsExactAnchorAndSubmittedHistoryProtected() {
    let model = WorkspacePresentationModel()
    let note = ReviewNote(
      location: ReviewLocation(
        file: GitReviewFile(path: "code.swift", oldPath: nil, status: "M"),
        oldEndpoint: GitReviewEndpoint(kind: .commit, revision: "base", label: "Base"),
        newEndpoint: GitReviewEndpoint(kind: .workingTree, revision: nil, label: "Working tree"),
        contentDigest: "exact-content"), side: "additions", start: 2, end: 4,
      kind: "question", body: "Keep this annotation")
    model.notes = [note]
    var removed: [String] = []
    model.onRemoveNote = { removed.append($0.id) }
    model.removeNote(note.id)
    XCTAssertEqual(model.removalCandidate, .note(note))
    XCTAssertTrue(removed.isEmpty)
    model.removalCandidate = nil
    XCTAssertEqual(model.notes, [note])
    model.removeNote(note.id)
    model.notes[0].side = "deletions"
    XCTAssertFalse(model.canConfirmRemoval)
    model.confirmRemoval()
    XCTAssertTrue(removed.isEmpty)
    model.notes = [note]
    model.removeNote(note.id)
    model.notePhases[note.id] = .submitted
    XCTAssertFalse(model.canConfirmRemoval)
    model.confirmRemoval()
    XCTAssertTrue(removed.isEmpty)
    model.removeNote(note.id)
    XCTAssertNil(model.removalCandidate)
    model.notePhases[note.id] = .draft
    model.removeNote(note.id)
    model.confirmRemoval()
    XCTAssertEqual(removed, [note.id])
    model.notes[0].body = " \n"
    model.removeNote(note.id)
    XCTAssertNil(model.removalCandidate)
    XCTAssertEqual(removed, [note.id, note.id])
  }

  func testRecoveredRemovalRequiresTheSameTextAndReference() {
    let model = WorkspacePresentationModel()
    let recovered = RecoveredReviewAnnotation(
      change: ReviewChange(id: "recovered", revision: "original", kind: .annotation, saved: true),
      text: "Unmatched \u{e9}")
    model.recoveredAnnotations = [recovered]
    var removed: [ReviewChange] = []
    model.onRemoveRecoveredAnnotation = { removed.append($0) }
    model.removeRecoveredAnnotation(recovered.change)
    XCTAssertEqual(model.removalCandidate, .recovered(recovered))
    XCTAssertTrue(removed.isEmpty)
    model.recoveredAnnotations = [
      RecoveredReviewAnnotation(change: recovered.change, text: "Unmatched e\u{301}")
    ]
    XCTAssertFalse(model.canConfirmRemoval)
    model.confirmRemoval()
    XCTAssertTrue(removed.isEmpty)
    model.recoveredAnnotations = [recovered]
    model.removeRecoveredAnnotation(recovered.change)
    model.confirmRemoval()
    XCTAssertEqual(removed, [recovered.change])
  }

  func testSendShortcutCannotSubmitWithoutARenderedFooter() {
    let model = WorkspacePresentationModel()
    model.canSubmit = true
    model.recipient = "owner"
    var submissions = 0
    model.onSubmit = { _ in submissions += 1 }
    XCTAssertEqual(model.sendMenuTitle, "Review and Send Feedback…")
    model.reviewAndSend()
    XCTAssertTrue(model.showing)
    model.reviewAndSend()
    XCTAssertEqual(submissions, 0)
  }

  func testForwardConfirmationCannotFollowAChangedOwner() {
    let model = WorkspacePresentationModel()
    let original = batch(recipient: "old-owner")
    model.connection = connection(owner: "new-owner")
    model.submitted = [ReviewSubmittedFeedback(batch: original, acknowledged: [])]
    var forwarded = false
    model.onForward = { _ in forwarded = true }
    model.forward(original)
    XCTAssertNotNil(model.forwardConfirmation)
    XCTAssertFalse(forwarded)
    model.connection = connection(owner: "other-owner")
    model.confirmForward()
    XCTAssertFalse(forwarded)
    XCTAssertNotNil(model.notice)
    XCTAssertNil(model.forwardConfirmation)
  }

  func testReadOnlyHistoryIsNotCompositionAndFailureKeepsInput() {
    let model = WorkspacePresentationModel()
    model.beginGeneral()
    model.draft.text = "Private feedback"
    model.focusedEditor = "general"
    model.showSubmitted()
    XCTAssertNil(model.focusedEditor)
    model.showDrafts()
    model.error = "Storage failed"
    model.canSubmit = true
    model.recipient = "owner"
    var sent = false
    model.onSubmit = { _ in sent = true }
    model.submit()
    XCTAssertFalse(sent)
    XCTAssertEqual(model.draft.text, "Private feedback")
    XCTAssertTrue(model.showing)
    XCTAssertEqual(model.disabledSendStatus?.text, "Storage failed")
  }

  func testCompactFeedbackKeepsBothNativeHostsMounted() {
    let reading = NSView()
    let feedback = NSView()
    let body = WorkspaceContentView(readingView: reading, feedbackView: feedback)
    body.frame = NSRect(x: 0, y: 0, width: 1420, height: 700)
    body.feedbackVisible = true
    body.layoutSubtreeIfNeeded()
    XCTAssertFalse(body.compact)
    XCTAssertFalse(reading.isHidden)
    XCTAssertEqual(feedback.frame.width, WorkspaceContentView.inspectorWidth)
    XCTAssertEqual(reading.frame.maxX, feedback.frame.minX)
    body.frame.size.width = 900
    body.needsLayout = true
    body.layoutSubtreeIfNeeded()
    XCTAssertTrue(body.compact)
    XCTAssertTrue(reading.isHidden)
    XCTAssertEqual(feedback.frame, body.bounds)
    XCTAssertTrue(reading.superview === body)
    XCTAssertTrue(feedback.superview === body)
    body.feedbackVisible = false
    body.layoutSubtreeIfNeeded()
    XCTAssertFalse(reading.isHidden)
    XCTAssertTrue(feedback.isHidden)
    XCTAssertEqual(reading.frame, body.bounds)
  }

  func testHitAtReadingButtonFollowsFeedbackVisibility() {
    // Model the native hit observed from the inspector hosting view even while hidden.
    final class Inspector: NSView {
      override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }
    }
    let inspector = Inspector()
    let reading = NSView()
    let button = NSButton(title: "Feedback", target: nil, action: nil)
    reading.addSubview(button)
    let body = WorkspaceContentView(readingView: reading, feedbackView: inspector)
    let parent = NSView(frame: NSRect(x: 0, y: 0, width: 1500, height: 800))
    parent.addSubview(body)

    for width: CGFloat in [1420, 900] {
      body.frame = NSRect(x: 20, y: 30, width: width, height: 700)
      button.frame = NSRect(x: width - 100, y: 660, width: 80, height: 24)
      let point = button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: parent)
      for visible in [false, true, false] {
        body.feedbackVisible = visible
        body.layoutSubtreeIfNeeded()
        XCTAssertTrue(
          parent.hitTest(point) === (visible ? inspector : button),
          "Feedback visible: \(visible), workspace width: \(width)")
      }
    }
  }

  private func connection(owner: String) -> ReviewWorkspacePublicState {
    ReviewWorkspacePublicState(
      id: "workspace", title: "Review", root: nil, epoch: "epoch",
      ownerSessionID: owner, ownerActive: true, isOpen: true, drafts: [],
      displayedCheckpointID: "first", pendingCheckpointID: nil, pendingReady: false,
      blockedReason: nil, changes: [])
  }
  private func batch(id: String = "workspace-feedback", recipient: String = "owner")
    -> ReviewFeedbackBatch
  {
    ReviewFeedbackBatch(
      id: "batch", workspaceID: "workspace", recipientSessionID: recipient,
      checkpointID: "first", createdAt: "2026-10-25T12:00:00Z",
      changes: [ReviewChange(id: id, revision: "one", kind: .feedback, saved: true)],
      text: "Explicit human feedback", delivered: false)
  }
}
