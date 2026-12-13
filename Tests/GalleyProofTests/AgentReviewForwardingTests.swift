import Foundation
import XCTest

@testable import GalleyProof

final class AgentReviewForwardingTests: XCTestCase {
  @MainActor
  func testForwardPreservesOldBatchAndReferencesWithoutUnblockingNewChanges() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let workspace = try f.claim()
    try f.ready(workspace)
    try f.controller.markApplied(
      XCTUnwrap(f.controller.readyApplication(workspaceID: workspace.id)))
    let old = ReviewChangeReference(id: "note", revision: "v1")
    try f.controller.observeFeedbackDraft(
      workspaceID: workspace.id, resourceID: old.id, revision: old.revision,
      kind: .annotation, path: "old.swift", text: "old anchor")
    let original = try f.controller.submitFeedback(
      workspaceID: workspace.id, expectedRecipient: "session", changes: [old], text: "old anchor")
    try f.send(.receipt(batchID: original.id))
    try f.send(.acknowledge(workspaceID: workspace.id, epoch: workspace.epoch!, changes: [old]))
    try f.controller.observeFeedbackDraft(
      workspaceID: workspace.id, resourceID: "note", revision: "v2", path: "new.swift",
      text: "private")
    try f.send(.release(workspaceID: workspace.id, epoch: workspace.epoch!))
    let next = try f.claim(session: "next", client: "next", id: workspace.id)
    let forwarded = try f.controller.forwardFeedback(
      workspaceID: workspace.id, batchID: original.id, expectedRecipient: "next",
      submissionID: "forward")
    XCTAssertNotEqual(forwarded.id, original.id)
    XCTAssertEqual(forwarded.recipientSessionID, "next")
    XCTAssertEqual(forwarded.changes, original.changes)
    XCTAssertEqual(forwarded.text, original.text)
    XCTAssertEqual(forwarded.checkpointID, original.checkpointID)
    XCTAssertEqual(try f.send(.receive, session: "next", client: "next").batches, [forwarded])
    XCTAssertThrowsError(try f.send(.receipt(batchID: forwarded.id)))
    XCTAssertThrowsError(
      try f.send(
        .acknowledge(workspaceID: workspace.id, epoch: next.epoch!, changes: [old]),
        session: "next", client: "next"))
    try f.send(.receipt(batchID: forwarded.id), session: "next", client: "next")
    try f.send(
      .acknowledge(workspaceID: workspace.id, epoch: next.epoch!, changes: [old]),
      session: "next", client: "next")
    XCTAssertFalse(try f.inspect(workspace.id).changes.first { $0.revision == "v2" }!.acknowledged)
    XCTAssertEqual(
      f.controller.privateFeedbackDraft(workspaceID: workspace.id, resourceID: "note"), "private")
    var deliveredOriginal = original
    deliveredOriginal.delivered = true
    XCTAssertEqual(
      f.controller.submittedBatches(workspaceID: workspace.id).first, deliveredOriginal)
    let writes = f.writes
    XCTAssertEqual(
      try f.controller.forwardFeedback(
        workspaceID: workspace.id, batchID: original.id, expectedRecipient: "next",
        submissionID: "forward"), forwarded)
    XCTAssertEqual(f.writes, writes)
    XCTAssertFalse(
      try f.inspect(workspace.id).changes.contains { $0.reference == old && !$0.acknowledged })
    f.reload()
    // Retrying a completed UI action after restart does not require a new healthy lease or re-arm gates.
    XCTAssertEqual(
      try f.controller.forwardFeedback(
        workspaceID: workspace.id, batchID: original.id, expectedRecipient: "next",
        submissionID: "forward"), forwarded)
    XCTAssertEqual(
      f.controller.submittedBatches(workspaceID: workspace.id).first, deliveredOriginal)
    XCTAssertEqual(
      f.controller.privateFeedbackDraft(workspaceID: workspace.id, resourceID: "note"), "private")
  }

  @MainActor
  func testForwardValidatesWorkspaceRecipientHealthAndSubmissionIdentity() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let workspace = try f.claim()
    let unrelated = try f.claim()
    try f.controller.observeDocument(
      workspaceID: workspace.id, resourceID: "doc", path: f.path(), revision: "old", saved: true)
    let original = try f.controller.submitFeedback(
      workspaceID: workspace.id, expectedRecipient: "session",
      changes: [.init(id: "doc", revision: "old")],
      text: "old document")
    XCTAssertThrowsError(
      try f.controller.forwardFeedback(
        workspaceID: unrelated.id, batchID: original.id, expectedRecipient: "session"))
    XCTAssertThrowsError(
      try f.controller.forwardFeedback(
        workspaceID: workspace.id, batchID: "missing", expectedRecipient: "session"))
    XCTAssertThrowsError(
      try f.controller.forwardFeedback(
        workspaceID: workspace.id, batchID: original.id, expectedRecipient: "other"))
    f.now += 21
    XCTAssertThrowsError(
      try f.controller.forwardFeedback(
        workspaceID: workspace.id, batchID: original.id, expectedRecipient: "session"))
    try f.heartbeat()
    // A heartbeat after expiry registers a new connection, not a healthy owner for this workspace.
    XCTAssertThrowsError(
      try f.controller.forwardFeedback(
        workspaceID: workspace.id, batchID: original.id, expectedRecipient: "session"))
    _ = try f.claim(id: workspace.id)
    f.reload()
    XCTAssertTrue(try f.inspect(workspace.id).ownerActive)
    XCTAssertThrowsError(
      try f.controller.forwardFeedback(
        workspaceID: workspace.id, batchID: original.id, expectedRecipient: "session"))
    _ = try f.claim(id: workspace.id)
    let forwarded = try f.controller.forwardFeedback(
      workspaceID: workspace.id, batchID: original.id, expectedRecipient: "session",
      submissionID: "same")
    XCTAssertThrowsError(
      try f.controller.forwardFeedback(
        workspaceID: workspace.id, batchID: original.id, expectedRecipient: "other",
        submissionID: "same"))
    XCTAssertThrowsError(
      try f.controller.forwardFeedback(
        workspaceID: workspace.id, batchID: forwarded.id, expectedRecipient: "session",
        submissionID: "same"))
    XCTAssertThrowsError(
      try f.controller.submitFeedback(
        workspaceID: workspace.id, expectedRecipient: "session",
        changes: original.changes.map(\.reference),
        text: original.text, submissionID: "same"))
    XCTAssertEqual(f.controller.submittedBatches(workspaceID: workspace.id), [original, forwarded])
  }

  @MainActor
  func testCurrentOwnerSubmissionIsExplicitAndRequiresHealthyOwner() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let workspace = try f.claim()
    try f.ready(workspace)
    try f.controller.markApplied(
      XCTUnwrap(f.controller.readyApplication(workspaceID: workspace.id)))
    try f.send(.release(workspaceID: workspace.id, epoch: workspace.epoch!))
    _ = try f.claim(session: "next", client: "next", id: workspace.id)
    let reference = ReviewChangeReference(id: "question", revision: "v1")
    try f.controller.observeFeedbackDraft(
      workspaceID: workspace.id, resourceID: reference.id, revision: reference.revision,
      text: "question")
    XCTAssertEqual(f.controller.feedbackRecipient(workspaceID: workspace.id), "session")
    XCTAssertThrowsError(
      try f.controller.submitFeedback(
        workspaceID: workspace.id, expectedRecipient: "next", changes: [reference], text: "question"
      ))
    XCTAssertThrowsError(
      try f.controller.submitFeedback(
        workspaceID: workspace.id, expectedRecipient: "session", changes: [reference],
        text: "question",
        allowCurrentOwner: true))
    let batch = try f.controller.submitFeedback(
      workspaceID: workspace.id, expectedRecipient: "next", changes: [reference], text: "question",
      submissionID: "explicit", allowCurrentOwner: true)
    XCTAssertEqual(batch.recipientSessionID, "next")
    XCTAssertThrowsError(
      try f.controller.submitFeedback(
        workspaceID: workspace.id, expectedRecipient: "next", changes: [reference],
        text: "question",
        submissionID: "explicit"))
    f.now += 21
    XCTAssertThrowsError(
      try f.controller.submitFeedback(
        workspaceID: workspace.id, expectedRecipient: "next", changes: [reference],
        text: "question",
        allowCurrentOwner: true))
    XCTAssertEqual(
      try f.controller.submitFeedback(
        workspaceID: workspace.id, expectedRecipient: "next", changes: [reference],
        text: "question",
        submissionID: "explicit", allowCurrentOwner: true), batch)
  }

  @MainActor
  func testFailedForwardIsAtomicAndDoesNotEvictPendingFeedback() throws {
    var limits = AgentReviewLimits()
    limits.batches = 2
    let f = try AgentReviewFixture(limits: limits)
    defer { f.remove() }
    let workspace = try f.claim()
    try f.controller.observeFeedbackDraft(
      workspaceID: workspace.id, resourceID: "note", revision: "v1", text: "feedback")
    let original = try f.controller.submitFeedback(
      workspaceID: workspace.id, expectedRecipient: "session",
      changes: [.init(id: "note", revision: "v1")],
      text: "feedback")
    let before = try f.database.rows()
    f.failWrites = true
    XCTAssertThrowsError(
      try f.controller.forwardFeedback(
        workspaceID: workspace.id, batchID: original.id, expectedRecipient: "session",
        submissionID: "forward"))
    XCTAssertEqual(try f.database.rows(), before)
    XCTAssertEqual(f.controller.submittedBatches(workspaceID: workspace.id), [original])
    f.failWrites = false
    try f.controller.retryPersistence()
    let forwarded = try f.controller.forwardFeedback(
      workspaceID: workspace.id, batchID: original.id, expectedRecipient: "session",
      submissionID: "forward")
    XCTAssertThrowsError(
      try f.controller.forwardFeedback(
        workspaceID: workspace.id, batchID: original.id, expectedRecipient: "session"))
    XCTAssertEqual(try f.send(.receive).batches, [original, forwarded])
  }
}
