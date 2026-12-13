import Foundation
import XCTest

@testable import GalleyProof

final class AgentReviewObservationTests: XCTestCase {
  @MainActor
  func testDeferredEditAndDiscardGateReadyPresentationUntilDurable() async throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let review = try f.claim()
    try f.ready(review)
    let before = f.writes
    for revision in ["first", "latest"] {
      try f.controller.observeFeedbackDraft(
        workspaceID: review.id, resourceID: "note", revision: revision,
        text: "private \(revision)", deferPersistence: true)
    }
    XCTAssertEqual(f.writes, before)
    XCTAssertEqual(f.controller.inspect(review.id)?.changes.first?.revision, "latest")
    XCTAssertNil(try f.controller.readyApplication(workspaceID: review.id))
    XCTAssertNil(try f.persisted().privateDrafts[review.id])
    try await f.controller.flushWorkspaceFeedbackWhenIdle(workspaceID: review.id)
    XCTAssertEqual(f.writes, before + 1)
    XCTAssertEqual(try f.persisted().privateDrafts[review.id]?["note"], "private latest")
    XCTAssertNil(try f.controller.readyApplication(workspaceID: review.id))

    try f.controller.discardFeedbackDraft(
      workspaceID: review.id, resourceID: "note", deferPersistence: true)
    XCTAssertNil(
      try f.controller.readyApplication(workspaceID: review.id), "Discard is not durable yet")
    try f.controller.flushWorkspaceFeedback(workspaceID: review.id)
    XCTAssertNil(try f.persisted().privateDrafts[review.id]?["note"])
    XCTAssertNotNil(try f.controller.readyApplication(workspaceID: review.id))
    try await f.controller.flushWorkspaceFeedbackWhenIdle(workspaceID: review.id)
    XCTAssertEqual(f.writes, before + 2, "A superseded timer has nothing to persist")
  }

  @MainActor
  func testObservationWriterReceivesOnlyChangedWorkspaceAndDrafts() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let other = try f.claim()
    let target = try f.claim()
    try f.controller.observeFeedbackDraft(
      workspaceID: other.id, resourceID: "unrelated", revision: "1", text: "private elsewhere")
    try f.controller.observeWorkspace(workspaceID: "cold", drafts: [], isOpen: false)
    var writes: [[String]] = []
    let store = AgentReviewStore(fileURL: f.file) { patch in
      writes.append(Array(patch.workspaces.keys))
      XCTAssertEqual(Set(patch.privateDrafts.keys), [target.id])
      XCTAssertTrue(patch.coldWorkspaces.isEmpty)
      XCTAssertTrue(patch.requests.isEmpty)
    }
    let controller = AgentReviewController(store: store, profile: "preview-tests", clock: { f.now })
    try controller.observeFeedbackDraft(
      workspaceID: target.id, resourceID: "note", revision: "2", text: "current")
    XCTAssertEqual(writes, [[target.id]])
    let saved = try f.persisted()
    XCTAssertNotNil(saved.coldWorkspaces["cold"])
    XCTAssertEqual(saved.privateDrafts[other.id]?["unrelated"], "private elsewhere")
  }

  @MainActor
  func testSubmissionCommitsCurrentDeferredRevisionOrRetainsItForRetry() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let review = try f.claim()
    try f.controller.observeFeedbackDraft(
      workspaceID: review.id, resourceID: "note", revision: "old", text: "before")
    try f.controller.observeFeedbackDraft(
      workspaceID: review.id, resourceID: "note", revision: "new", text: "after",
      deferPersistence: true)
    func submit(_ revision: String) throws -> ReviewFeedbackBatch {
      try f.controller.submitFeedback(
        workspaceID: review.id, expectedRecipient: "session",
        changes: [.init(id: "note", revision: revision)],
        text: "after", submissionID: "stable")
    }
    XCTAssertThrowsError(try submit("old"))
    f.failWrites = true
    XCTAssertThrowsError(try submit("new"))
    XCTAssertEqual(try f.persisted().privateDrafts[review.id]?["note"], "before")
    XCTAssertEqual(
      f.controller.privateFeedbackDraft(workspaceID: review.id, resourceID: "note"), "after")
    f.failWrites = false
    try f.controller.retryPersistence()
    try f.controller.observeFeedbackDraft(
      workspaceID: review.id, resourceID: "note", revision: "final", text: "after",
      deferPersistence: true)
    let batch = try submit("final")
    f.reload()
    XCTAssertEqual(try submit("final"), batch)
    XCTAssertEqual(f.controller.submittedBatches(workspaceID: review.id), [batch])
    XCTAssertEqual(batch.changes.map(\.revision), ["final"])
    XCTAssertNil(f.controller.privateFeedbackDraft(workspaceID: review.id, resourceID: "note"))
  }

  @MainActor
  func testColdRestoreUsesSummaryAndFailedIndexedReadCannotReplaceRetainedRow() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let closed = "retained-review"
    try f.controller.observeWorkspace(
      workspaceID: closed, drafts: [.init(path: f.path(), role: .body)], isOpen: false,
      title: "Retained")
    let original = try XCTUnwrap(f.controller.presentation(workspaceID: closed))
    // Corrupt just the detail payload. Launch, authoritative session restoration and unrelated
    // edits use the indexed summary; the first targeted read must report the damaged record.
    try f.database.execute("UPDATE workspaces SET core=x'ff' WHERE id='retained-review'")
    f.reload()
    XCTAssertNil(f.controller.persistenceError)
    XCTAssertEqual(try f.controller.restorePresentations([]), [original])
    try f.controller.observeWorkspace(workspaceID: "unrelated", drafts: [], isOpen: true)
    XCTAssertThrowsError(try f.send(.state(workspaceID: closed)))
    XCTAssertNotNil(f.controller.persistenceError)
    XCTAssertThrowsError(try f.controller.retryPersistence())
    XCTAssertThrowsError(
      try f.controller.observeWorkspace(workspaceID: closed, drafts: [], isOpen: true))
    XCTAssertEqual(try f.database.integer("SELECT count(*) FROM workspaces WHERE core=x'ff'"), 1)
  }

  @MainActor
  func testPrivateByteBudgetIncludesPendingOtherReviewsAndFailedWrites() throws {
    var limits = AgentReviewLimits()
    limits.privateDraftBytes = 6
    let f = try AgentReviewFixture(limits: limits)
    defer { f.remove() }
    let first = try f.claim()
    let second = try f.claim()
    func edit(_ id: String, _ revision: String, _ text: String) throws {
      try f.controller.observeFeedbackDraft(
        workspaceID: id, resourceID: "note", revision: revision, text: text, deferPersistence: true)
    }
    try edit(first.id, "1", "öä")  // Four UTF-8 bytes.
    try edit(second.id, "1", "hi")
    XCTAssertThrowsError(try edit(second.id, "2", "abc"))
    XCTAssertEqual(
      f.controller.privateFeedbackDraft(workspaceID: second.id, resourceID: "note"), "hi")
    f.failWrites = true
    XCTAssertThrowsError(try f.controller.flushWorkspaceFeedback(workspaceID: first.id))
    try edit(first.id, "2", "a")
    try edit(second.id, "2", "abc")
    f.failWrites = false
    try f.controller.flushWorkspaceFeedback(workspaceID: second.id)
    f.reload()
    XCTAssertEqual(
      f.controller.privateFeedbackDraft(workspaceID: first.id, resourceID: "note"), "a")
    XCTAssertEqual(
      f.controller.privateFeedbackDraft(workspaceID: second.id, resourceID: "note"), "abc")
    XCTAssertThrowsError(try edit(first.id, "3", "four"))
  }
}
