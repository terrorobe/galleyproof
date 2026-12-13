import Foundation
import XCTest

@testable import GalleyProof

final class AgentReviewRetirementTests: XCTestCase {
  @MainActor
  func testExplicitRetirementReclaimsRequestCapacityAcrossRestarts() throws {
    var limits = AgentReviewLimits()
    limits.requests = 1
    let f = try AgentReviewFixture(limits: limits)
    defer { f.remove() }
    for index in 0..<4 {
      try f.heartbeat()
      let requestID = "claim-\(index)"
      let operation = ReviewControlOperation.claim(title: "Completed")
      let review = try XCTUnwrap(f.send(operation, requestID: requestID).workspaces.first)
      try f.send(.release(workspaceID: review.id, epoch: review.epoch!))
      XCTAssertThrowsError(try f.send(.claim(title: "Full"))) {
        XCTAssertTrue($0.localizedDescription.contains("request journal is full"))
      }
      f.reload()
      try f.heartbeat()
      XCTAssertThrowsError(try f.send(.claim(title: "Still full")))
      let candidate = try XCTUnwrap(f.controller.retirementCandidates().first)
      try f.controller.retireReview(candidate)
      XCTAssertTrue(f.controller.inspect().isEmpty)
      f.reload()
      XCTAssertNil(f.controller.persistenceError)
      XCTAssertTrue(f.controller.isRetired(workspaceID: review.id))
      try f.heartbeat()
      XCTAssertThrowsError(try f.send(operation, requestID: requestID))
      XCTAssertThrowsError(try f.send(.claim(title: "Changed payload"), requestID: requestID))
      XCTAssertThrowsError(
        try f.controller.observeWorkspace(workspaceID: review.id, drafts: [], isOpen: true))
    }
    XCTAssertNotNil(try f.claim().epoch)
  }

  @MainActor
  func testCompletedBatchesAndRelatedMetadataRetireWithoutTouchingMarkdown() throws {
    var limits = AgentReviewLimits()
    limits.batches = 1
    let f = try AgentReviewFixture(limits: limits)
    defer { f.remove() }
    let path = f.path()
    try "Keep Markdown".write(toFile: path, atomically: true, encoding: .utf8)
    let review = try f.claim()
    try f.controller.observeWorkspace(
      workspaceID: review.id, drafts: [.init(path: path, role: .body)], isOpen: false)
    let written = ReviewControlOperation.written(
      path: path, revision: String(repeating: "a", count: 64))
    try f.send(written, requestID: "written")
    let reference = ReviewChangeReference(id: "note", revision: "v1")
    try f.controller.observeFeedbackDraft(
      workspaceID: review.id, resourceID: reference.id, revision: reference.revision, text: "sent")
    let batch = try f.controller.submitFeedback(
      workspaceID: review.id, expectedRecipient: "session", changes: [reference], text: "sent",
      submissionID: "submission")
    try f.send(.receipt(batchID: batch.id), requestID: "receipt")
    try f.send(.acknowledge(workspaceID: review.id, epoch: review.epoch!, changes: [reference]))
    try f.send(.release(workspaceID: review.id, epoch: review.epoch!))
    let candidate = try XCTUnwrap(f.controller.retirementCandidates().first)
    XCTAssertEqual(candidate.completedBatchCount, 1)
    try f.controller.retireReview(candidate)
    let store = AgentReviewStore(fileURL: f.file)
    let state = try store.load(profile: "preview-tests", now: f.now)
    XCTAssertNil(try store.loadWorkspace(id: review.id))
    XCTAssertTrue(state.batches.isEmpty)
    XCTAssertTrue(state.batchAcknowledgments.isEmpty)
    XCTAssertTrue(state.receipts.isEmpty)
    XCTAssertTrue(state.written.isEmpty)
    XCTAssertTrue(state.privateDrafts.isEmpty)
    XCTAssertNotNil(state.submissions[batch.id])
    XCTAssertEqual(
      state.requests.values.filter { !$0.isRetirementTombstone }.map(\.batchID), [batch.id])
    XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "Keep Markdown")
    f.limits.requests = 1  // Historical receipts must not consume the next claim's slot.
    f.reload()
    try f.heartbeat()
    XCTAssertThrowsError(try f.send(written, requestID: "written"))
    try f.send(.receipt(batchID: batch.id), requestID: "receipt")
    XCTAssertThrowsError(try f.send(.claim(), requestID: "receipt"))
    try f.send(.receipt(batchID: batch.id), requestID: "fresh-receipt")
    XCTAssertThrowsError(try f.send(.claim(), requestID: "fresh-receipt"))
    XCTAssertTrue(try f.send(.receive).batches.isEmpty)
    let next = try f.claim()
    try f.controller.observeFeedbackDraft(
      workspaceID: next.id, resourceID: "new", revision: "v1", text: "new")
    XCTAssertNoThrow(
      try f.controller.submitFeedback(
        workspaceID: next.id, expectedRecipient: "session",
        changes: [.init(id: "new", revision: "v1")],
        text: "new"))
  }

  @MainActor
  func testUnsafeRecordsStayAdmittedAndCannotBeRetiredAfterRestart() throws {
    for condition in [
      "lease", "open", "pending", "private", "empty-private", "unsaved", "unacknowledged",
      "observation",
    ] {
      let f = try AgentReviewFixture()
      defer { f.remove() }
      let review = try f.claim()
      switch condition {
      case "open":
        try f.controller.observeWorkspace(workspaceID: review.id, drafts: [], isOpen: true)
      case "pending": try f.ready(review)
      case "private", "empty-private":
        try f.controller.observeFeedbackDraft(
          workspaceID: review.id, resourceID: "note", revision: "v1",
          text: condition == "private" ? "private" : "")
      case "unsaved", "unacknowledged":
        try f.controller.observeDocument(
          workspaceID: review.id, resourceID: "doc", path: f.path(), revision: "v1",
          saved: condition != "unsaved")
      case "observation":
        try f.controller.blockHumanObservation(
          workspaceID: review.id, reason: "Unrepresented input")
      default: break
      }
      if condition != "lease" {
        try f.send(.release(workspaceID: review.id, epoch: review.epoch!))
      }
      XCTAssertTrue(f.controller.retirementCandidates().isEmpty, condition)
      f.reload()
      XCTAssertTrue(f.controller.retirementCandidates().isEmpty, condition)
      try f.heartbeat()
      let next = try XCTUnwrap(f.send(.claim(title: "Another review")).workspaces.first)
      XCTAssertNotEqual(next.id, review.id)
      XCTAssertEqual(try f.inspect(review.id).id, review.id, condition)
      XCTAssertFalse(f.controller.isRetired(workspaceID: review.id), condition)
    }
  }

  @MainActor
  func testNewClaimsAndObservationsDoNotRequireRetiringClosedWorkspaces() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let store = AgentReviewStore(fileURL: f.file)
    var seed = try f.persisted()
    // Fill the former lifetime limit. These closed reviews are retained, not live windows.
    for index in 0..<128 {
      let id = "closed-\(index)"
      seed.workspaces[id] = AgentReviewWorkspace(id: id, title: "Retained \(index)", root: nil)
    }
    try store.save(seed)
    let retained = try f.persisted()
    XCTAssertTrue(retained.workspaces.isEmpty)
    XCTAssertEqual(Set(retained.coldWorkspaces.keys), Set(seed.workspaces.keys))
    f.reload()
    let new = try f.claim()
    try f.controller.observeWorkspace(workspaceID: "observed", drafts: [], isOpen: true)
    f.reload()
    XCTAssertTrue(try f.inspect("observed").isOpen)
    XCTAssertEqual(try f.inspect(new.id).ownerSessionID, "session")
    _ = try store.load(profile: "preview-tests", now: f.now)
    for (id, original) in seed.workspaces {
      XCTAssertEqual(try store.loadWorkspace(id: id), original, id)
    }
  }

  @MainActor
  func testEveryRetainedBatchRequiresItsOwnReceiptAndAcknowledgments() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let review = try f.claim()
    let reference = ReviewChangeReference(id: "doc", revision: "saved")
    try f.controller.observeDocument(
      workspaceID: review.id, resourceID: reference.id, path: f.path(),
      revision: reference.revision,
      saved: true)
    let batch = try f.controller.submitFeedback(
      workspaceID: review.id, expectedRecipient: "session", changes: [reference], text: "Read file")
    try f.send(.acknowledge(workspaceID: review.id, epoch: review.epoch!, changes: [reference]))
    try f.send(.release(workspaceID: review.id, epoch: review.epoch!))
    XCTAssertTrue(f.controller.retirementCandidates().isEmpty, "Acknowledgment is not delivery")
    try f.send(.receipt(batchID: batch.id))
    XCTAssertFalse(f.controller.retirementCandidates().isEmpty)
    let next = try f.claim(session: "next", client: "next", id: review.id)
    let forwarded = try f.controller.forwardFeedback(
      workspaceID: review.id, batchID: batch.id, expectedRecipient: "next")
    try f.send(.receipt(batchID: forwarded.id), session: "next", client: "next")
    // Another recipient's document acknowledgment clears the gate, not the old recipient's batch.
    try f.send(
      .release(workspaceID: review.id, epoch: next.epoch!), session: "next", client: "next")
    let old = try f.claim(id: review.id)
    try f.send(.acknowledge(workspaceID: review.id, epoch: old.epoch!, changes: [reference]))
    try f.send(.release(workspaceID: review.id, epoch: old.epoch!))
    XCTAssertTrue(
      f.controller.retirementCandidates().isEmpty, "Forwarded batch is still unacknowledged")
    f.reload()
    XCTAssertTrue(f.controller.retirementCandidates().isEmpty)
    let owner = try f.claim(session: "next", client: "next", id: review.id)
    try f.send(
      .acknowledge(workspaceID: review.id, epoch: owner.epoch!, changes: [reference]),
      session: "next", client: "next")
    try f.send(
      .release(workspaceID: review.id, epoch: owner.epoch!), session: "next", client: "next")
    XCTAssertEqual(try XCTUnwrap(f.controller.retirementCandidates().first).completedBatchCount, 2)
  }

  @MainActor
  func testStaleConfirmationAndVolatileBlockersAreRechecked() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let review = try f.claim()
    try f.send(.release(workspaceID: review.id, epoch: review.epoch!))
    let candidate = try XCTUnwrap(f.controller.retirementCandidates().first)
    let owner = try f.claim(id: review.id)
    try f.send(.release(workspaceID: review.id, epoch: owner.epoch!))
    XCTAssertThrowsError(try f.controller.retireReview(candidate))
    let fresh = try XCTUnwrap(f.controller.retirementCandidates().first)
    f.controller.retirementBlocker = { _ in "Live editor appeared" }
    XCTAssertThrowsError(try f.controller.retireReview(fresh))
    f.controller.retirementBlocker = { _ in nil }
    f.controller.presentationBlocker = { _ in ReviewUpdateBlocker(.human, "Close pending") }
    XCTAssertThrowsError(try f.controller.retireReview(fresh))
    f.controller.presentationBlocker = { _ in nil }
    try f.controller.retireReview(fresh)
    XCTAssertThrowsError(try f.controller.retireReview(fresh))
  }

  @MainActor
  func testPersistenceFailurePreservesBothHistoryAndReplayStateAtomically() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let review = try f.claim()
    let reference = ReviewChangeReference(id: "note", revision: "saved")
    try f.controller.observeFeedbackDraft(
      workspaceID: review.id, resourceID: reference.id, revision: reference.revision,
      text: "Retain on failure")
    let batch = try f.controller.submitFeedback(
      workspaceID: review.id, expectedRecipient: "session", changes: [reference],
      text: "Retain on failure")
    try f.send(.receipt(batchID: batch.id))
    try f.send(.acknowledge(workspaceID: review.id, epoch: review.epoch!, changes: [reference]))
    try f.send(.release(workspaceID: review.id, epoch: review.epoch!))
    let history = f.controller.submittedFeedback(workspaceID: review.id)
    let candidate = try XCTUnwrap(f.controller.retirementCandidates().first)
    let before = try f.database.rows()
    f.failWrites = true
    XCTAssertThrowsError(try f.controller.retireReview(candidate))
    XCTAssertEqual(try f.database.rows(), before)
    XCTAssertNotNil(f.controller.inspect().first)
    XCTAssertEqual(f.controller.submittedFeedback(workspaceID: review.id), history)
    XCTAssertFalse(f.controller.isRetired(workspaceID: review.id))
    XCTAssertTrue(f.controller.retirementCandidates().isEmpty)
    f.failWrites = false
    try f.controller.retryPersistence()
    XCTAssertThrowsError(try f.controller.retireReview(candidate))
    f.reload()
    try f.controller.retireReview(try XCTUnwrap(f.controller.retirementCandidates().first))
    f.reload()
    XCTAssertTrue(f.controller.isRetired(workspaceID: review.id))
  }

  @MainActor
  func testExpiredLeaseCanRetireButRestartReconnectGraceMustExpireFirst() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let review = try f.claim()
    f.now += AgentReviewController.leaseDuration + 1
    XCTAssertFalse(f.controller.retirementCandidates().isEmpty)
    f.reload()
    XCTAssertTrue(f.controller.retirementCandidates().isEmpty)
    f.now += AgentReviewController.leaseDuration + 1
    try f.controller.retireReview(try XCTUnwrap(f.controller.retirementCandidates().first))
    XCTAssertTrue(f.controller.isRetired(workspaceID: review.id))
  }

  @MainActor
  func testUnknownLegacyAnnotationsAndNonemptyAnnotationEditorsBlockRetirement() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let id = f.directory.path
    try f.controller.observeWorkspace(workspaceID: id, drafts: [], isOpen: false, root: id)
    XCTAssertTrue(f.controller.retirementCandidates().isEmpty)
    f.reload()
    XCTAssertTrue(f.controller.retirementCandidates().isEmpty)
    _ = try f.controller.loadAnnotations(workspaceID: id, legacy: [])
    let note = ReviewNote(
      id: "note",
      location: ReviewLocation(
        file: GitReviewFile(path: "file.swift", oldPath: nil, status: "M"),
        oldEndpoint: GitReviewEndpoint(kind: .index, revision: nil, label: "Index"),
        newEndpoint: GitReviewEndpoint(kind: .workingTree, revision: nil, label: "Working tree"),
        contentDigest: "content"), side: "additions", start: 1, end: 1, body: "Keep this draft")
    try f.controller.setAnnotations(workspaceID: id, notes: [note])
    XCTAssertTrue(f.controller.retirementCandidates().isEmpty)
    f.reload()
    XCTAssertTrue(f.controller.retirementCandidates().isEmpty)
    XCTAssertEqual(try f.controller.loadAnnotations(workspaceID: id, legacy: nil), [note])
    try f.controller.setAnnotations(workspaceID: id, notes: [])
    XCTAssertFalse(f.controller.retirementCandidates().isEmpty)
  }

  @MainActor
  func testAcknowledgedSubmittedAnnotationHistoryCanBeRetired() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let review = try f.claim()
    _ = try f.controller.loadAnnotations(workspaceID: review.id, legacy: [])
    let note = ReviewNote(
      id: "annotation",
      location: ReviewLocation(
        file: GitReviewFile(path: "file.swift", oldPath: nil, status: "M"),
        oldEndpoint: GitReviewEndpoint(kind: .index, revision: nil, label: "Index"),
        newEndpoint: GitReviewEndpoint(kind: .workingTree, revision: nil, label: "Working tree"),
        contentDigest: "content"), side: "additions", start: 1, end: 1, body: "Completed note")
    try f.controller.setAnnotations(workspaceID: review.id, notes: [note])
    let reference = try note.change().reference
    let batch = try f.controller.submitFeedback(
      workspaceID: review.id, expectedRecipient: "session", changes: [reference],
      text: note.feedbackText)
    try f.send(.release(workspaceID: review.id, epoch: review.epoch!))
    XCTAssertTrue(f.controller.retirementCandidates().isEmpty)
    try f.send(.receipt(batchID: batch.id))
    XCTAssertTrue(f.controller.retirementCandidates().isEmpty)
    let reclaimed = try f.claim(id: review.id)
    try f.send(.acknowledge(workspaceID: review.id, epoch: reclaimed.epoch!, changes: [reference]))
    try f.send(.release(workspaceID: review.id, epoch: reclaimed.epoch!))
    f.reload()
    XCTAssertEqual(try f.controller.loadAnnotations(workspaceID: review.id, legacy: nil), [note])
    try f.controller.retireReview(try XCTUnwrap(f.controller.retirementCandidates().first))
    f.reload()
    XCTAssertTrue(f.controller.isRetired(workspaceID: review.id))
    XCTAssertTrue(f.controller.submittedBatches(workspaceID: review.id).isEmpty)
  }

  @MainActor
  func testSharedWrittenEvidenceAndUnassociatedLegacyRequestsAreNotDropped() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let first = try f.claim()
    let second = try f.claim()
    for review in [first, second] {
      try f.controller.observeWorkspace(
        workspaceID: review.id, drafts: [.init(path: f.path(), role: .body)], isOpen: false)
    }
    let written = ReviewControlOperation.written(
      path: f.path(), revision: String(repeating: "a", count: 64))
    try f.send(written, requestID: "written")
    try f.send(.release(workspaceID: first.id, epoch: first.epoch!))
    try f.send(.release(workspaceID: second.id, epoch: second.epoch!))
    let store = AgentReviewStore(fileURL: f.file)
    var legacy = try store.load(profile: "preview-tests", now: f.now)
    for key in legacy.requests.keys { legacy.requests[key]?.writtenPath = nil }
    try store.save(legacy)
    f.reload()
    try f.controller.retireReview(
      try XCTUnwrap(
        f.controller.retirementCandidates().first {
          $0.workspaceID == first.id
        }))
    XCTAssertEqual(try store.load(profile: "preview-tests", now: f.now).written.count, 1)
    try f.controller.retireReview(try XCTUnwrap(f.controller.retirementCandidates().first))
    let retired = try store.load(profile: "preview-tests", now: f.now)
    XCTAssertTrue(retired.written.isEmpty)
    XCTAssertEqual(retired.requests.values.filter { !$0.isRetirementTombstone }.count, 1)
    f.reload()
    try f.heartbeat()
    // Legacy exact replay is a no-op, not a repeat of its old written effect.
    try f.send(written, requestID: "written")
    XCTAssertTrue(try store.load(profile: "preview-tests", now: f.now).written.isEmpty)
  }

  @MainActor
  func testReusedCheckoutKeepsOldClaimAndSubmissionFences() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    try f.heartbeat()
    func claim(_ requestID: String) throws -> ReviewWorkspacePublicState {
      let result = try f.controller.perform(
        ControlRequest(
          command: .review, sessionID: "session", protocolVersion: 3, clientID: "client",
          requestID: requestID, review: .claim(checkout: f.directory.path)),
        resolvedCheckout: f.directory.path)
      return try XCTUnwrap(result.workspaces.first)
    }
    let review = try claim("original")
    XCTAssertTrue(f.controller.retirementCandidates().isEmpty)
    _ = try f.controller.loadAnnotations(workspaceID: review.id, legacy: [])
    let reference = ReviewChangeReference(id: "note", revision: "v1")
    try f.controller.observeFeedbackDraft(
      workspaceID: review.id, resourceID: reference.id, revision: reference.revision, text: "sent")
    let batch = try f.controller.submitFeedback(
      workspaceID: review.id, expectedRecipient: "session", changes: [reference], text: "sent",
      submissionID: "stable")
    try f.send(.receipt(batchID: batch.id))
    try f.send(.acknowledge(workspaceID: review.id, epoch: review.epoch!, changes: [reference]))
    try f.send(.release(workspaceID: review.id, epoch: review.epoch!))
    try f.controller.retireReview(try XCTUnwrap(f.controller.retirementCandidates().first))
    f.reload()
    try f.heartbeat()
    XCTAssertThrowsError(try claim("original"))
    let next = try claim("new")
    XCTAssertEqual(next.id, review.id)
    XCTAssertNotEqual(next.epoch, review.epoch)
    XCTAssertFalse(f.controller.isRetired(workspaceID: next.id))
    XCTAssertEqual(try f.controller.loadAnnotations(workspaceID: next.id, legacy: nil), [])
    try f.controller.observeFeedbackDraft(
      workspaceID: next.id, resourceID: reference.id, revision: reference.revision, text: "sent")
    XCTAssertThrowsError(
      try f.controller.submitFeedback(
        workspaceID: next.id, expectedRecipient: "session", changes: [reference], text: "sent",
        submissionID: "stable"))
    XCTAssertTrue(f.controller.submittedBatches(workspaceID: next.id).isEmpty)
    XCTAssertThrowsError(
      try f.send(.release(workspaceID: next.id, epoch: review.epoch!)))
  }
}
