import Foundation
import XCTest

@testable import GalleyProof

final class AgentReviewFeedbackHistoryTests: XCTestCase {
  @MainActor
  func testExactLifecyclePartialAcknowledgmentAndNewerPrivateRevisionsSurviveRestart() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let workspace = try f.claim()
    let note = ReviewChangeReference(id: "note", revision: "v1")
    let annotation = ReviewChangeReference(id: "annotation", revision: "v1")
    let document = ReviewChangeReference(id: "document", revision: "v1")
    let newer = ReviewChangeReference(id: annotation.id, revision: "v2")
    try f.controller.observeFeedbackDraft(
      workspaceID: workspace.id, resourceID: note.id, revision: note.revision, text: "question")
    try f.controller.observeFeedbackDraft(
      workspaceID: workspace.id, resourceID: annotation.id, revision: annotation.revision,
      kind: .annotation, path: "old.swift", text: "old annotation")
    try f.controller.observeDocument(
      workspaceID: workspace.id, resourceID: document.id, path: f.path(),
      revision: document.revision, saved: true)
    XCTAssertEqual(f.controller.feedbackPhase(workspaceID: workspace.id, reference: note), .draft)
    XCTAssertTrue(f.controller.submittedFeedback(workspaceID: "missing").isEmpty)
    XCTAssertEqual(f.controller.feedbackPhase(workspaceID: "missing", reference: note), .draft)
    let batch = try f.controller.submitFeedback(
      workspaceID: workspace.id, expectedRecipient: "session",
      changes: [note, annotation, document], text: "immutable outgoing payload")
    XCTAssertEqual(
      f.controller.feedbackPhase(workspaceID: workspace.id, reference: annotation), .submitted)
    XCTAssertEqual(
      f.controller.submittedFeedback(workspaceID: workspace.id).map(\.batch),
      f.controller.submittedBatches(workspaceID: workspace.id))
    try f.controller.observeFeedbackDraft(
      workspaceID: workspace.id, resourceID: newer.id, revision: newer.revision,
      kind: .annotation, path: "new.swift", text: "NEW PRIVATE ANNOTATION")
    try f.controller.observeFeedbackDraft(
      workspaceID: workspace.id, resourceID: note.id, revision: "v2", text: "NEW PRIVATE QUESTION")
    try f.send(.receipt(batchID: batch.id))
    XCTAssertEqual(
      f.controller.feedbackPhase(workspaceID: workspace.id, reference: annotation), .received)
    XCTAssertEqual(f.controller.feedbackPhase(workspaceID: workspace.id, reference: newer), .draft)
    XCTAssertTrue(f.controller.submittedFeedback(workspaceID: workspace.id)[0].acknowledged.isEmpty)
    try f.send(
      .acknowledge(workspaceID: workspace.id, epoch: workspace.epoch!, changes: [annotation]))
    let partial = try XCTUnwrap(f.controller.submittedFeedback(workspaceID: workspace.id).first)
    XCTAssertEqual(partial.acknowledged, [annotation])
    XCTAssertEqual(partial.statusTone, .progress)
    XCTAssertEqual(partial.phase(for: annotation), .acknowledged)
    XCTAssertEqual(partial.phase(for: note), .received)
    XCTAssertEqual(partial.phase(for: document), .received)
    XCTAssertFalse(try f.inspect(workspace.id).changes.contains { $0.reference == annotation })
    try f.controller.discardFeedbackDraft(workspaceID: workspace.id, resourceID: note.id)
    XCTAssertEqual(
      f.controller.feedbackPhase(workspaceID: workspace.id, reference: note), .received)
    let safe = String(
      decoding: try JSONEncoder().encode(f.send(.state(workspaceID: workspace.id))), as: UTF8.self)
    XCTAssertFalse(safe.contains("NEW PRIVATE"))
    XCTAssertFalse(safe.contains("immutable outgoing payload"))
    XCTAssertTrue(try f.send(.receive).batches.isEmpty)
    f.reload()
    XCTAssertEqual(f.controller.submittedFeedback(workspaceID: workspace.id), [partial])
    XCTAssertEqual(
      f.controller.feedbackPhase(workspaceID: workspace.id, reference: annotation), .acknowledged)
    XCTAssertEqual(f.controller.feedbackPhase(workspaceID: workspace.id, reference: newer), .draft)
    let reclaimed = try f.claim(id: workspace.id)
    try f.send(
      .acknowledge(workspaceID: workspace.id, epoch: reclaimed.epoch!, changes: [note, document]))
    let complete = try XCTUnwrap(f.controller.submittedFeedback(workspaceID: workspace.id).first)
    XCTAssertEqual(complete.acknowledged, [note, annotation, document])
    XCTAssertEqual(complete.title, ReviewFeedbackPhase.acknowledged.title)
    XCTAssertEqual(complete.statusTone, .positive)
    XCTAssertEqual(complete.batch.text, batch.text)
    XCTAssertEqual(complete.batch.changes, batch.changes)
    XCTAssertEqual(
      f.controller.privateFeedbackDraft(workspaceID: workspace.id, resourceID: newer.id),
      "NEW PRIVATE ANNOTATION")
  }

  @MainActor
  func testForwardKeepsOriginalPartialHistoryAndBindsNewAcknowledgmentsToRecipient() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let workspace = try f.claim()
    let first = ReviewChangeReference(id: "first", revision: "v1")
    let second = ReviewChangeReference(id: "second", revision: "v1")
    for reference in [first, second] {
      try f.controller.observeFeedbackDraft(
        workspaceID: workspace.id, resourceID: reference.id, revision: reference.revision,
        text: reference.id)
    }
    let original = try f.controller.submitFeedback(
      workspaceID: workspace.id, expectedRecipient: "session", changes: [first, second], text: "old"
    )
    try f.send(.receipt(batchID: original.id))
    try f.send(.acknowledge(workspaceID: workspace.id, epoch: workspace.epoch!, changes: [first]))
    let originalHistory = f.controller.submittedFeedback(workspaceID: workspace.id)[0]
    try f.send(.release(workspaceID: workspace.id, epoch: workspace.epoch!))
    let next = try f.claim(session: "next", client: "next", id: workspace.id)
    let forwarded = try f.controller.forwardFeedback(
      workspaceID: workspace.id, batchID: original.id, expectedRecipient: "next",
      submissionID: "forward")
    XCTAssertEqual(f.controller.submittedFeedback(workspaceID: workspace.id)[0], originalHistory)
    XCTAssertEqual(
      f.controller.feedbackPhase(workspaceID: workspace.id, reference: first), .submitted)
    XCTAssertThrowsError(try f.send(.receipt(batchID: forwarded.id)))
    XCTAssertThrowsError(
      try f.send(.acknowledge(workspaceID: workspace.id, epoch: workspace.epoch!, changes: [first]))
    )
    XCTAssertThrowsError(
      try f.send(
        .acknowledge(workspaceID: workspace.id, epoch: next.epoch!, changes: [first]),
        session: "next", client: "next"))
    try f.send(.receipt(batchID: forwarded.id), session: "next", client: "next")
    XCTAssertEqual(
      f.controller.feedbackPhase(workspaceID: workspace.id, reference: first), .received)
    try f.send(
      .acknowledge(workspaceID: workspace.id, epoch: next.epoch!, changes: [first, second]),
      session: "next", client: "next")
    let history = f.controller.submittedFeedback(workspaceID: workspace.id)
    XCTAssertEqual(history[0], originalHistory)
    XCTAssertEqual(history[1].acknowledged, [first, second])
    XCTAssertEqual(history[1].batch.changes, original.changes)
    XCTAssertEqual(history[1].batch.text, original.text)
    XCTAssertEqual(history[1].batch.recipientSessionID, "next")
    XCTAssertEqual(
      f.controller.feedbackPhase(workspaceID: workspace.id, reference: first), .acknowledged)
    f.reload()
    let writes = f.writes
    XCTAssertEqual(
      try f.controller.forwardFeedback(
        workspaceID: workspace.id, batchID: original.id, expectedRecipient: "next",
        submissionID: "forward"), forwarded)
    XCTAssertEqual(f.writes, writes)
    XCTAssertEqual(f.controller.submittedFeedback(workspaceID: workspace.id), history)
  }

  @MainActor
  func testResendNeedsItsOwnReceiptAndFreshAcknowledgmentEvenForSupersededRevision() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let workspace = try f.claim()
    let old = ReviewChangeReference(id: "note", revision: "v1")
    let newer = ReviewChangeReference(id: "note", revision: "v2")
    try f.controller.observeFeedbackDraft(
      workspaceID: workspace.id, resourceID: old.id, revision: old.revision, text: "old")
    let original = try f.controller.submitFeedback(
      workspaceID: workspace.id, expectedRecipient: "session", changes: [old], text: "old")
    try f.send(.receipt(batchID: original.id))
    let acknowledge = ReviewControlOperation.acknowledge(
      workspaceID: workspace.id, epoch: workspace.epoch!, changes: [old])
    try f.send(acknowledge)
    try f.controller.observeFeedbackDraft(
      workspaceID: workspace.id, resourceID: newer.id, revision: newer.revision, text: "private")
    let resend = try f.controller.forwardFeedback(
      workspaceID: workspace.id, batchID: original.id, expectedRecipient: "session")
    // The old receipt still satisfies the protocol gate, but cannot acknowledge an unreceived resend.
    try f.send(acknowledge, requestID: "before-receipt")
    XCTAssertFalse(try f.inspect(workspace.id).changes.contains { $0.reference == old })
    XCTAssertEqual(
      f.controller.feedbackPhase(workspaceID: workspace.id, reference: old), .submitted)
    try f.send(.receipt(batchID: resend.id))
    try f.send(acknowledge, requestID: "before-receipt")
    XCTAssertEqual(f.controller.feedbackPhase(workspaceID: workspace.id, reference: old), .received)
    try f.send(acknowledge)
    XCTAssertEqual(
      f.controller.feedbackPhase(workspaceID: workspace.id, reference: old), .acknowledged)
    XCTAssertEqual(f.controller.feedbackPhase(workspaceID: workspace.id, reference: newer), .draft)
    XCTAssertEqual(
      f.controller.submittedFeedback(workspaceID: workspace.id).map(\.acknowledged), [[old], [old]])
    XCTAssertFalse(
      try f.inspect(workspace.id).changes.first { $0.reference == newer }!.acknowledged)
  }

  @MainActor
  func testSavedDocumentAcknowledgmentIsIndependentOfReceiptButStillRecipientScoped() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let workspace = try f.claim()
    let reference = ReviewChangeReference(id: "document", revision: "saved")
    try f.controller.observeDocument(
      workspaceID: workspace.id, resourceID: reference.id, path: f.path(),
      revision: reference.revision, saved: true)
    try f.send(
      .acknowledge(workspaceID: workspace.id, epoch: workspace.epoch!, changes: [reference]))
    XCTAssertEqual(
      f.controller.feedbackPhase(workspaceID: workspace.id, reference: reference), .acknowledged)
    XCTAssertTrue(f.controller.submittedFeedback(workspaceID: workspace.id).isEmpty)
    let batch = try f.controller.submitFeedback(
      workspaceID: workspace.id, expectedRecipient: "session", changes: [reference],
      text: "read file")
    XCTAssertEqual(
      f.controller.feedbackPhase(workspaceID: workspace.id, reference: reference), .submitted)
    try f.send(.release(workspaceID: workspace.id, epoch: workspace.epoch!))
    let next = try f.claim(session: "next", client: "next", id: workspace.id)
    try f.send(
      .acknowledge(workspaceID: workspace.id, epoch: next.epoch!, changes: [reference]),
      session: "next", client: "next")
    XCTAssertTrue(f.controller.submittedFeedback(workspaceID: workspace.id)[0].acknowledged.isEmpty)
    let forwarded = try f.controller.forwardFeedback(
      workspaceID: workspace.id, batchID: batch.id, expectedRecipient: "next")
    try f.send(
      .acknowledge(workspaceID: workspace.id, epoch: next.epoch!, changes: [reference]),
      session: "next", client: "next")
    let history = f.controller.submittedFeedback(workspaceID: workspace.id)
    XCTAssertEqual(history.map(\.acknowledged), [[], [reference]])
    XCTAssertFalse(history[1].batch.delivered)
    XCTAssertEqual(history[1].phase(for: reference), .acknowledged)
    XCTAssertEqual(try f.send(.receive, session: "next", client: "next").batches, [forwarded])
    try f.controller.observeDocument(
      workspaceID: workspace.id, resourceID: reference.id, path: f.path(), revision: "buffer",
      saved: false)
    XCTAssertEqual(
      f.controller.feedbackPhase(
        workspaceID: workspace.id, reference: .init(id: reference.id, revision: "buffer")),
      .draft)
    f.reload()
    XCTAssertNil(f.controller.persistenceError)
    XCTAssertEqual(f.controller.submittedFeedback(workspaceID: workspace.id), history)
  }

  @MainActor
  func testRejectedAndFailedAcknowledgmentsAreAtomicAndReceiptFailureCannotAdvancePhase() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let workspace = try f.claim()
    let reference = ReviewChangeReference(id: "note", revision: "v1")
    try f.controller.observeFeedbackDraft(
      workspaceID: workspace.id, resourceID: reference.id, revision: reference.revision,
      text: "note")
    let batch = try f.controller.submitFeedback(
      workspaceID: workspace.id, expectedRecipient: "session", changes: [reference], text: "note")
    let submitted = try f.database.rows()
    f.failWrites = true
    XCTAssertThrowsError(try f.send(.receipt(batchID: batch.id), requestID: "receipt"))
    XCTAssertEqual(try f.database.rows(), submitted)
    XCTAssertEqual(
      f.controller.feedbackPhase(workspaceID: workspace.id, reference: reference), .submitted)
    f.failWrites = false
    try f.controller.retryPersistence()
    try f.send(.receipt(batchID: batch.id), requestID: "receipt")
    XCTAssertThrowsError(
      try f.send(
        .acknowledge(
          workspaceID: workspace.id, epoch: workspace.epoch!,
          changes: [reference, .init(id: "missing", revision: "v1")])))
    XCTAssertTrue(f.controller.submittedFeedback(workspaceID: workspace.id)[0].acknowledged.isEmpty)
    let received = try f.database.rows()
    let acknowledge = ReviewControlOperation.acknowledge(
      workspaceID: workspace.id, epoch: workspace.epoch!, changes: [reference])
    f.failWrites = true
    XCTAssertThrowsError(try f.send(acknowledge, requestID: "ack"))
    XCTAssertEqual(try f.database.rows(), received)
    XCTAssertEqual(
      f.controller.feedbackPhase(workspaceID: workspace.id, reference: reference), .received)
    XCTAssertFalse(try f.inspect(workspace.id).changes.first!.acknowledged)
    f.failWrites = false
    try f.controller.retryPersistence()
    try f.send(acknowledge, requestID: "ack")
    f.reload()
    XCTAssertEqual(
      f.controller.feedbackPhase(workspaceID: workspace.id, reference: reference), .acknowledged)
  }

  @MainActor
  func testFailedForwardAndResubmissionPreserveHistoryAndRespectBatchAndByteCapacity() throws {
    var limits = AgentReviewLimits()
    limits.batches = 2
    let f = try AgentReviewFixture(limits: limits)
    defer { f.remove() }
    let workspace = try f.claim()
    let reference = ReviewChangeReference(id: "note", revision: "v1")
    try f.controller.observeFeedbackDraft(
      workspaceID: workspace.id, resourceID: reference.id, revision: reference.revision,
      text: "note")
    let original = try f.controller.submitFeedback(
      workspaceID: workspace.id, expectedRecipient: "session", changes: [reference], text: "note")
    try f.send(.receipt(batchID: original.id))
    try f.send(
      .acknowledge(workspaceID: workspace.id, epoch: workspace.epoch!, changes: [reference]))
    let history = f.controller.submittedFeedback(workspaceID: workspace.id)
    let before = try f.database.rows()
    f.failWrites = true
    XCTAssertThrowsError(
      try f.controller.forwardFeedback(
        workspaceID: workspace.id, batchID: original.id, expectedRecipient: "session"))
    XCTAssertEqual(try f.database.rows(), before)
    XCTAssertEqual(f.controller.submittedFeedback(workspaceID: workspace.id), history)
    f.failWrites = false
    try f.controller.retryPersistence()
    f.failWrites = true
    XCTAssertThrowsError(
      try f.controller.submitFeedback(
        workspaceID: workspace.id, expectedRecipient: "session", changes: [reference],
        text: "resend"))
    XCTAssertEqual(
      f.controller.feedbackPhase(workspaceID: workspace.id, reference: reference), .acknowledged)
    f.failWrites = false
    try f.controller.retryPersistence()
    let resend = try f.controller.submitFeedback(
      workspaceID: workspace.id, expectedRecipient: "session", changes: [reference], text: "resend",
      submissionID: "resend")
    XCTAssertEqual(f.controller.submittedFeedback(workspaceID: workspace.id)[0], history[0])
    XCTAssertEqual(
      f.controller.feedbackPhase(workspaceID: workspace.id, reference: reference), .submitted)
    XCTAssertThrowsError(
      try f.controller.forwardFeedback(
        workspaceID: workspace.id, batchID: original.id, expectedRecipient: "session"))
    XCTAssertEqual(
      f.controller.submittedFeedback(workspaceID: workspace.id).map(\.id), [original.id, resend.id])
    try f.send(.receipt(batchID: resend.id))
    f.reload()
    XCTAssertNil(f.controller.persistenceError)
    // Acknowledgment rows also count toward the store limit, independently of request journaling.
    let used = try f.database.integer("SELECT logical_bytes FROM metadata WHERE id = 1")
    let boundedStore = AgentReviewStore(fileURL: f.file, maximumBytes: used)
    var expanded = try boundedStore.load(profile: "preview-tests", now: f.now)
    XCTAssertEqual(expanded.batchAcknowledgments, [original.id: [reference]])
    expanded.batchAcknowledgments[resend.id] = [reference]
    let beforeGrowth = try f.database.rows()
    XCTAssertThrowsError(try boundedStore.save(expanded))
    XCTAssertEqual(try f.database.rows(), beforeGrowth)
    XCTAssertEqual(
      f.controller.feedbackPhase(workspaceID: workspace.id, reference: reference), .received)
  }

  @MainActor
  func testMissingChangesReceiptsAndWorkspaceGatesCannotReconstructBatchAcknowledgments() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let workspace = try f.claim()
    let acknowledged = ReviewChangeReference(id: "acknowledged", revision: "v1")
    let received = ReviewChangeReference(id: "received", revision: "v1")
    let document = ReviewChangeReference(id: "document", revision: "v1")
    for reference in [acknowledged, received] {
      try f.controller.observeFeedbackDraft(
        workspaceID: workspace.id, resourceID: reference.id, revision: reference.revision,
        text: reference.id)
    }
    try f.controller.observeDocument(
      workspaceID: workspace.id, resourceID: document.id, path: f.path(),
      revision: document.revision,
      saved: true)
    let batch = try f.controller.submitFeedback(
      workspaceID: workspace.id, expectedRecipient: "session",
      changes: [acknowledged, received, document], text: "for review")
    try f.send(.receipt(batchID: batch.id))
    try f.send(
      .acknowledge(
        workspaceID: workspace.id, epoch: workspace.epoch!, changes: [acknowledged, document]))
    for reference in [acknowledged, received] {
      try f.controller.observeFeedbackDraft(
        workspaceID: workspace.id, resourceID: reference.id, revision: "v2", text: "replacement")
      try f.controller.discardFeedbackDraft(workspaceID: workspace.id, resourceID: reference.id)
    }
    // A workspace gate for the document is not a batch-specific acknowledgment.
    let store = AgentReviewStore(fileURL: f.file)
    var stored = try store.load(profile: "preview-tests", now: f.now)
    XCTAssertEqual(stored.batchAcknowledgments[batch.id], [acknowledged, document])
    stored.batchAcknowledgments[batch.id] = [acknowledged]
    try store.save(stored)
    let writes = f.writes
    f.reload()
    XCTAssertNil(f.controller.persistenceError)
    XCTAssertEqual(f.writes, writes)
    XCTAssertEqual(
      f.controller.submittedFeedback(workspaceID: workspace.id)[0].acknowledged, [acknowledged])
    XCTAssertEqual(
      f.controller.feedbackPhase(workspaceID: workspace.id, reference: received), .received)
    XCTAssertEqual(
      f.controller.feedbackPhase(workspaceID: workspace.id, reference: document), .received)
    _ = try f.claim(id: workspace.id)
    let forwarded = try f.controller.forwardFeedback(
      workspaceID: workspace.id, batchID: batch.id, expectedRecipient: "session")
    f.reload()
    XCTAssertEqual(
      f.controller.submittedFeedback(workspaceID: workspace.id).map(\.acknowledged),
      [[acknowledged], []])
    XCTAssertEqual(
      f.controller.feedbackPhase(workspaceID: workspace.id, reference: acknowledged), .submitted)
    // No acknowledgment rows is authoritative, even with repeated submissions and a matching gate.
    stored = try store.load(profile: "preview-tests", now: f.now)
    stored.batchAcknowledgments = [:]
    stored.workspaces[workspace.id]?.acknowledged.insert(acknowledged)
    try store.save(stored)
    f.reload()
    XCTAssertTrue(
      f.controller.submittedFeedback(workspaceID: workspace.id).allSatisfy {
        $0.acknowledged.isEmpty
      })
    XCTAssertEqual(f.controller.submittedBatches(workspaceID: workspace.id).last?.id, forwarded.id)
  }

  @MainActor
  func testLoadRejectsAcknowledgmentMetadataOutsideRetainedEligibleReferences() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let workspace = try f.claim()
    let reference = ReviewChangeReference(id: "note", revision: "v1")
    try f.controller.observeFeedbackDraft(
      workspaceID: workspace.id, resourceID: reference.id, revision: reference.revision,
      text: "note")
    let batch = try f.controller.submitFeedback(
      workspaceID: workspace.id, expectedRecipient: "session", changes: [reference], text: "note")
    let retainedBatch = "(SELECT id FROM batches)"
    for (batchKey, revision, receipt) in [
      ("'unknown-batch'", "v1", true), (retainedBatch, "unknown", true),
      (retainedBatch, "v1", false),  // A private note requires a durable receipt.
    ] {
      try f.database.execute(
        """
        PRAGMA foreign_keys = OFF;
        BEGIN;
        DELETE FROM batch_acks;
        DELETE FROM receipts;
        \(receipt ? "INSERT INTO receipts(id) SELECT id FROM batches;" : "")
        UPDATE batches SET acks_present = 1;
        INSERT INTO batch_acks(batch_id, resource_id, revision) VALUES (\(batchKey), 'note', '\(revision)');
        COMMIT;
        """)
      let invalid = try f.database.rows()
      f.reload()
      XCTAssertNotNil(f.controller.persistenceError)
      XCTAssertThrowsError(try f.controller.retryPersistence())
      XCTAssertEqual(try f.database.rows(), invalid)
    }
    // The same exact reference with durable receipt evidence is eligible.
    try f.database.execute("INSERT INTO receipts(id) SELECT id FROM batches")
    f.reload()
    XCTAssertNil(f.controller.persistenceError)
    let restored = try XCTUnwrap(f.controller.submittedFeedback(workspaceID: workspace.id).first)
    XCTAssertEqual(restored.id, batch.id)
    XCTAssertEqual(restored.acknowledged, [reference])
  }
}
