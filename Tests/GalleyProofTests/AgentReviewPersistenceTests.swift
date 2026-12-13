import Foundation
import XCTest

@testable import GalleyProof

final class AgentReviewPersistenceTests: XCTestCase {
  @MainActor
  func testFailedReceiptAndSubmissionPreserveDurableBatchAcrossRestart() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let workspace = try f.claim()
    let reference = ReviewChangeReference(id: "note", revision: "v1")
    try f.controller.observeFeedbackDraft(
      workspaceID: workspace.id, resourceID: reference.id, revision: reference.revision,
      text: "submitted")
    let batch = try f.controller.submitFeedback(
      workspaceID: workspace.id, expectedRecipient: "session", changes: [reference],
      text: "submitted")
    let before = try f.database.rows()
    f.failWrites = true
    XCTAssertThrowsError(try f.send(.receipt(batchID: batch.id), requestID: "receipt"))
    XCTAssertEqual(try f.database.rows(), before)
    XCTAssertEqual(try f.send(.receive).batches, [batch])
    f.failWrites = false
    f.reload()
    try f.heartbeat(client: "reconnected")
    XCTAssertEqual(try f.send(.receive, client: "reconnected").batches, [batch])
    try f.send(.receipt(batchID: batch.id), client: "reconnected")
    XCTAssertTrue(f.controller.submittedBatches(workspaceID: workspace.id).first!.delivered)
    let reclaimed = try f.claim(client: "reconnected", id: workspace.id)
    XCTAssertFalse(try f.inspect(workspace.id).changes.first!.acknowledged)
    try f.send(
      .acknowledge(workspaceID: workspace.id, epoch: reclaimed.epoch!, changes: [reference]),
      client: "reconnected")
    try f.controller.observeFeedbackDraft(
      workspaceID: workspace.id, resourceID: "note", revision: "v2", text: "private replacement")
    // Abort a statement inside the actual submission transaction, after SQLite inserted the batch.
    try f.database.execute(
      """
      CREATE TRIGGER reject_batch AFTER INSERT ON batches BEGIN
        SELECT RAISE(ABORT, 'injected submission failure');
      END;
      """)
    let receipted = try f.database.rows()
    XCTAssertThrowsError(
      try f.controller.submitFeedback(
        workspaceID: workspace.id, expectedRecipient: "session",
        changes: [.init(id: "note", revision: "v2")], text: "replacement")
    ) {
      XCTAssertTrue($0.localizedDescription.contains("injected submission failure"))
    }
    XCTAssertEqual(try f.database.rows(), receipted)
    XCTAssertEqual(
      f.controller.privateFeedbackDraft(workspaceID: workspace.id, resourceID: "note"),
      "private replacement")
    XCTAssertEqual(f.controller.submittedBatches(workspaceID: workspace.id).map(\.id), [batch.id])
    try f.database.execute("DROP TRIGGER reject_batch")
    f.reload()
    XCTAssertNil(f.controller.persistenceError)
    XCTAssertEqual(f.controller.submittedBatches(workspaceID: workspace.id).map(\.id), [batch.id])
    XCTAssertEqual(
      f.controller.privateFeedbackDraft(workspaceID: workspace.id, resourceID: "note"),
      "private replacement")
    for suffix in ["", "-wal", "-shm"] {
      let path = f.file.path + suffix
      if !suffix.isEmpty && !FileManager.default.fileExists(atPath: path) { continue }
      let attributes = try FileManager.default.attributesOfItem(atPath: path)
      XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600, path)
    }
  }

  @MainActor
  func testOldSavedDocumentBatchAcknowledgmentCannotUnblockNewerRevision() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let workspace = try f.claim()
    try f.ready(workspace)
    try f.controller.observeDocument(
      workspaceID: workspace.id, resourceID: "doc", path: f.path(), revision: "v1", saved: true)
    let batch = try f.controller.submitFeedback(
      workspaceID: workspace.id, expectedRecipient: "session",
      changes: [.init(id: "doc", revision: "v1")], text: "Read saved document")
    try f.controller.observeDocument(
      workspaceID: workspace.id, resourceID: "doc", path: f.path(), revision: "v2", saved: true)
    try f.send(
      .acknowledge(
        workspaceID: workspace.id, epoch: workspace.epoch!, changes: batch.changes.map(\.reference))
    )
    XCTAssertNil(try f.controller.readyApplication(workspaceID: workspace.id))
    XCTAssertFalse(try f.inspect(workspace.id).changes.first { $0.revision == "v2" }!.acknowledged)
    XCTAssertEqual(f.controller.submittedBatches(workspaceID: workspace.id), [batch])

    let receipt = ReviewControlOperation.receipt(batchID: batch.id)
    try f.send(receipt, requestID: "receipt")
    let complete = f.controller.submittedFeedback(workspaceID: workspace.id)
    let before = try f.database.rows()
    f.failWrites = true
    XCTAssertThrowsError(try f.controller.pruneAcknowledgedFeedback(workspaceID: workspace.id))
    XCTAssertEqual(try f.database.rows(), before)
    XCTAssertEqual(f.controller.submittedFeedback(workspaceID: workspace.id), complete)
    f.failWrites = false
    try f.controller.retryPersistence()
    try f.controller.pruneAcknowledgedFeedback(workspaceID: workspace.id)
    f.reload()
    try f.heartbeat()
    try f.send(receipt, requestID: "receipt")
    try f.send(receipt)
    XCTAssertTrue(f.controller.submittedFeedback(workspaceID: workspace.id).isEmpty)
    XCTAssertFalse(try f.inspect(workspace.id).changes.first { $0.revision == "v2" }!.acknowledged)
  }

  @MainActor
  func testObservationCapacityFailureRemainsBlockedAfterSuccessfulDiskRetry() throws {
    var limits = AgentReviewLimits()
    limits.changesPerWorkspace = 1
    let f = try AgentReviewFixture(limits: limits)
    defer { f.remove() }
    let workspace = try f.claim()
    try f.ready(workspace)
    try f.controller.observeDocument(
      workspaceID: workspace.id, resourceID: "a", path: f.path(), revision: "v1", saved: true)
    try f.send(
      .acknowledge(
        workspaceID: workspace.id, epoch: workspace.epoch!,
        changes: [.init(id: "a", revision: "v1")]))
    XCTAssertThrowsError(
      try f.controller.observeDocument(
        workspaceID: workspace.id, resourceID: "b", path: f.path("second.md"), revision: "unsaved",
        saved: false))
    try f.controller.retryPersistence()
    XCTAssertNil(try f.controller.readyApplication(workspaceID: workspace.id))
    XCTAssertTrue(try f.inspect(workspace.id).blockedReason!.contains("reconcile"))
    f.reload()
    XCTAssertTrue(try f.inspect(workspace.id).blockedReason!.contains("reconcile"))
  }

  @MainActor
  func testRejectedRequestIDsRetainPayloadIdentity() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let workspace = try f.claim()
    let rejected = ReviewControlOperation.stage(
      workspaceID: workspace.id, epoch: workspace.epoch!,
      checkpoint: ReviewCheckpoint(id: "invalid", selected: "code"))
    XCTAssertThrowsError(try f.send(rejected, requestID: "rejected"))
    let replacement = ReviewControlOperation.stage(
      workspaceID: workspace.id, epoch: workspace.epoch!, checkpoint: ReviewCheckpoint(id: "valid"))
    XCTAssertThrowsError(try f.send(replacement, requestID: "rejected"))
    f.reload()
    XCTAssertThrowsError(try f.send(rejected, requestID: "rejected"))
    XCTAssertThrowsError(try f.send(replacement, requestID: "rejected"))
    XCTAssertNil(try f.inspect(workspace.id).pendingCheckpointID)
  }

  @MainActor
  func testRequestCapacityRejectsWithoutEvictionButStableReplayWorks() throws {
    var limits = AgentReviewLimits()
    limits.requests = 1
    let f = try AgentReviewFixture(limits: limits)
    defer { f.remove() }
    try f.heartbeat()
    let request = ReviewControlOperation.claim(title: "Docs")
    let claimed = try f.send(request, requestID: "stable")
    XCTAssertThrowsError(try f.send(.claim(title: "Another")))
    XCTAssertEqual(try f.send(request, requestID: "stable"), claimed)
    XCTAssertEqual(f.controller.inspect().count, 1)
  }

  @MainActor
  func testHistoricalWriteDigestCannotHideLaterExternalReversion() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let workspace = try f.claim()
    let a = String(repeating: "a", count: 64)
    let b = String(repeating: "b", count: 64)
    try f.send(.written(path: f.path(), revision: a))
    try f.send(.written(path: f.path(), revision: b))
    try f.controller.observeExternalFileChange(
      workspaceID: workspace.id, path: f.path(), revision: a)
    XCTAssertEqual(try f.inspect(workspace.id).changes.first?.revision, a)
    try f.controller.observeExternalFileChange(
      workspaceID: workspace.id, path: f.path(), revision: b)
    XCTAssertEqual(try f.inspect(workspace.id).changes.first?.revision, b)
  }

  @MainActor
  func testRestoredSubmittedDraftRejectsChangedTextUnderOldRevision() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let workspace = try f.claim()
    try f.controller.observeFeedbackDraft(
      workspaceID: workspace.id, resourceID: "note", revision: "v1", text: "original")
    let batch = try f.controller.submitFeedback(
      workspaceID: workspace.id, expectedRecipient: "session",
      changes: [.init(id: "note", revision: "v1")], text: "original")
    f.reload()
    XCTAssertThrowsError(
      try f.controller.observeFeedbackDraft(
        workspaceID: workspace.id, resourceID: "note", revision: "v1",
        text: "changed under same revision"))
    XCTAssertEqual(f.controller.submittedBatches(workspaceID: workspace.id), [batch])
  }

  @MainActor
  func testPrivateDraftRestorationAndAtomicDiscardWithoutIPCDisclosure() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let workspace = try f.claim()
    try f.controller.observeFeedbackDraft(
      workspaceID: workspace.id, resourceID: "question", revision: "v1", text: "PRIVATE QUESTION")
    try f.controller.observeDocument(
      workspaceID: workspace.id, resourceID: "doc", path: f.path(), revision: "buffer-id",
      saved: false)
    f.reload()
    XCTAssertEqual(
      f.controller.privateFeedbackDraft(workspaceID: workspace.id, resourceID: "question"),
      "PRIVATE QUESTION")
    XCTAssertNil(f.controller.privateFeedbackDraft(workspaceID: workspace.id, resourceID: "doc"))
    XCTAssertFalse(
      String(
        decoding: try JSONEncoder().encode(f.send(.state(workspaceID: workspace.id))), as: UTF8.self
      ).contains("PRIVATE QUESTION"))
    let before = try f.database.rows()
    f.failWrites = true
    XCTAssertThrowsError(
      try f.controller.discardFeedbackDraft(workspaceID: workspace.id, resourceID: "question"))
    XCTAssertEqual(try f.database.rows(), before)
    XCTAssertNil(
      f.controller.privateFeedbackDraft(workspaceID: workspace.id, resourceID: "question"))
    f.failWrites = false
    try f.controller.retryPersistence()
    f.reload()
    XCTAssertNil(
      f.controller.privateFeedbackDraft(workspaceID: workspace.id, resourceID: "question"))
    XCTAssertFalse(try f.inspect(workspace.id).changes.contains { $0.id == "question" })
  }

  @MainActor
  func testFailedPrivateObservationRetainsLatestDraftForExplicitPersistenceRetry() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let workspace = try f.claim()
    try f.controller.observeFeedbackDraft(
      workspaceID: workspace.id, resourceID: "note", revision: "v1", text: "first")
    let before = try f.database.rows()
    f.failWrites = true
    XCTAssertThrowsError(
      try f.controller.observeFeedbackDraft(
        workspaceID: workspace.id, resourceID: "note", revision: "v2", text: "latest"))
    XCTAssertEqual(try f.database.rows(), before)
    XCTAssertEqual(
      f.controller.privateFeedbackDraft(workspaceID: workspace.id, resourceID: "note"), "latest")
    XCTAssertEqual(try f.inspect(workspace.id).changes.first?.revision, "v2")
    f.failWrites = false
    try f.controller.retryPersistence()
    f.reload()
    XCTAssertEqual(
      f.controller.privateFeedbackDraft(workspaceID: workspace.id, resourceID: "note"), "latest")
    XCTAssertEqual(try f.inspect(workspace.id).changes.first?.revision, "v2")
  }

  @MainActor
  func testReobservingIdenticalAnnotationsRetriesAFailedWrite() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let id = try f.claim().id
    _ = try f.controller.loadAnnotations(workspaceID: id, legacy: [])
    let note = ReviewNote(
      location: ReviewLocation(
        file: GitReviewFile(path: "code.swift", oldPath: nil, status: "M"),
        oldEndpoint: GitReviewEndpoint(kind: .index, revision: nil, label: "Index"),
        newEndpoint: GitReviewEndpoint(kind: .workingTree, revision: nil, label: "Working tree"),
        contentDigest: "content"), side: "additions", start: 1, end: 1, body: "Retain this note")
    let before = try f.database.rows()
    f.failWrites = true
    XCTAssertThrowsError(try f.controller.setAnnotations(workspaceID: id, notes: [note]))
    XCTAssertEqual(try f.database.rows(), before)
    f.failWrites = false
    let writes = f.writes
    try f.controller.setAnnotations(workspaceID: id, notes: [note])
    XCTAssertNil(f.controller.persistenceError)
    XCTAssertEqual(f.writes, writes + 1)
    try f.controller.setAnnotations(workspaceID: id, notes: [note])
    XCTAssertEqual(f.writes, writes + 1, "A durable, unchanged observation needs no write")
    f.reload()
    XCTAssertEqual(try f.controller.loadAnnotations(workspaceID: id, legacy: nil), [note])
    XCTAssertEqual(try f.inspect(id).changes.map(\.reference), [try note.change().reference])
  }

  @MainActor
  func testInvalidHumanObservationKeepsSafetyLatchUntilExplicitReconciliation() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let workspace = try f.claim()
    try f.ready(workspace)
    try f.controller.observeFeedbackDraft(
      workspaceID: workspace.id, resourceID: "note", revision: "v1", text: "first")
    XCTAssertThrowsError(
      try f.controller.observeFeedbackDraft(
        workspaceID: workspace.id, resourceID: "note", revision: "v1", text: "different"))
    XCTAssertEqual(
      f.controller.privateFeedbackDraft(workspaceID: workspace.id, resourceID: "note"), "first")
    try f.controller.discardFeedbackDraft(workspaceID: workspace.id, resourceID: "note")
    try f.controller.retryPersistence()
    XCTAssertNil(try f.controller.readyApplication(workspaceID: workspace.id))
    XCTAssertTrue(try f.inspect(workspace.id).blockedReason!.contains("new revision"))
    try f.controller.blockHumanObservation(workspaceID: workspace.id, reason: nil)
    XCTAssertNotNil(try f.controller.readyApplication(workspaceID: workspace.id))
  }

  @MainActor
  func testInvalidDocumentObservationCannotOverwritePrivateDraftOrClearItsLatch() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let workspace = try f.claim()
    try f.controller.observeFeedbackDraft(
      workspaceID: workspace.id, resourceID: "note", revision: "v1", text: "private")
    XCTAssertThrowsError(
      try f.controller.observeDocument(
        workspaceID: workspace.id, resourceID: "note", path: f.path(), revision: "v2", saved: false)
    )
    XCTAssertEqual(
      f.controller.privateFeedbackDraft(workspaceID: workspace.id, resourceID: "note"), "private")
    f.reload()
    XCTAssertNil(f.controller.persistenceError)
    XCTAssertTrue(try f.inspect(workspace.id).blockedReason!.contains("cannot replace"))
    try f.controller.discardFeedbackDraft(workspaceID: workspace.id, resourceID: "note")
    XCTAssertTrue(try f.inspect(workspace.id).blockedReason!.contains("cannot replace"))
    XCTAssertThrowsError(
      try f.controller.observeDocument(
        workspaceID: workspace.id, resourceID: "doc", path: "not-absolute", revision: "v1",
        saved: false))
    try f.controller.retryPersistence()
    XCTAssertTrue(try f.inspect(workspace.id).blockedReason!.contains("cannot replace"))
  }

  @MainActor
  func testRenameDoesNotTreatClosedConfigurationAsLiveOwnership() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let closed = try f.claim()
    let live = try f.claim()
    try f.controller.observeWorkspace(
      workspaceID: closed.id, drafts: [.init(path: f.path("renamed.md"), role: .body)],
      isOpen: false)
    try f.controller.observeWorkspace(
      workspaceID: live.id, drafts: [.init(path: f.path(), role: .body)], isOpen: true)
    try f.controller.renameResourcePaths(from: f.path(), to: f.path("renamed.md"))
    XCTAssertEqual(try f.inspect(live.id).drafts.first?.path, f.path("renamed.md"))
  }

  @MainActor
  func testNoPrivateDraftRowsAreInventedForDocumentChangesOnRestart() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let workspace = try f.claim()
    try f.controller.observeDocument(
      workspaceID: workspace.id, resourceID: "doc", path: f.path(), revision: "unsaved",
      saved: false)
    f.reload()
    XCTAssertNil(f.controller.persistenceError)
    let change = try XCTUnwrap(f.inspect(workspace.id).changes.first)
    XCTAssertFalse(change.saved)
    XCTAssertEqual(change.revision, "unsaved")
    XCTAssertTrue(try f.persisted().privateDrafts.isEmpty)
  }

  @MainActor
  func testFailedEpochRotationRollsBackReplayCompactionAndOwner() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let workspace = try f.claim()
    try f.ready(workspace)
    let before = try f.database.rows()
    f.now += 21
    try f.heartbeat(session: "next", client: "next")
    f.failWrites = true
    XCTAssertThrowsError(
      try f.send(
        .claim(workspaceID: workspace.id), session: "next", client: "next", requestID: "claim"))
    XCTAssertEqual(try f.database.rows(), before)
    XCTAssertEqual(try f.inspect(workspace.id).ownerSessionID, "session")
    f.failWrites = false
    try f.controller.retryPersistence()
    let next = try XCTUnwrap(
      f.send(.claim(workspaceID: workspace.id), session: "next", client: "next", requestID: "claim")
        .workspaces.first)
    XCTAssertEqual(next.ownerSessionID, "next")
    XCTAssertNotEqual(next.epoch, workspace.epoch)
  }

  @MainActor
  func testClosedAndInvalidatedConfigurationsDoNotReserveLiveEditors() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let first = try f.claim()
    let second = try f.claim()
    let attachment = ReviewAttachment(path: f.path(), role: .body)
    try f.controller.observeWorkspace(workspaceID: first.id, drafts: [attachment], isOpen: false)
    let checkpoint = ReviewCheckpoint(id: "attach", drafts: [attachment])
    try f.send(.stage(workspaceID: second.id, epoch: second.epoch!, checkpoint: checkpoint))
    try f.controller.observeWorkspace(
      workspaceID: first.id, drafts: try f.inspect(first.id).drafts, isOpen: true)
    try f.send(.publish(workspaceID: second.id, epoch: second.epoch!, checkpointID: checkpoint.id))
    XCTAssertThrowsError(try f.controller.readyApplication(workspaceID: second.id))
    try f.controller.observeWorkspace(
      workspaceID: first.id, drafts: try f.inspect(first.id).drafts, isOpen: false)
    XCTAssertNotNil(try f.controller.readyApplication(workspaceID: second.id))
    try f.send(.release(workspaceID: second.id, epoch: second.epoch!))
    // A stage from a released lease is not a live editor reservation.
    try f.send(.stage(workspaceID: first.id, epoch: first.epoch!, checkpoint: checkpoint))
    try f.controller.observeWorkspace(workspaceID: first.id, drafts: [], isOpen: false)
    let third = try f.claim()
    // A detached configuration invalidates a pending stage's base and releases its reservation.
    try f.send(.stage(workspaceID: third.id, epoch: third.epoch!, checkpoint: checkpoint))
  }

  @MainActor
  func testLiveAttachmentChangeBlocksAStagedReplacement() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let workspace = try f.claim()
    try f.ready(workspace)
    try f.controller.observeWorkspace(
      workspaceID: workspace.id, drafts: [.init(path: f.path(), role: .body)], isOpen: true)
    XCTAssertNil(try f.controller.readyApplication(workspaceID: workspace.id))
    try f.ready(workspace, checkpointID: "restaged")
    let application = try XCTUnwrap(f.controller.readyApplication(workspaceID: workspace.id))
    XCTAssertEqual(application.drafts.map(\.path), [f.path()])
  }
}
