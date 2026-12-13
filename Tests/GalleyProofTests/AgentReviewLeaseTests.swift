import Foundation
import XCTest

@testable import GalleyProof

final class AgentReviewLeaseTests: XCTestCase {
  @MainActor
  func testHeartbeatsDoNotWriteOrConsumeTheDurableJournal() throws {
    var limits = AgentReviewLimits()
    limits.requests = 1
    limits.heartbeatRequests = 8
    let f = try AgentReviewFixture(limits: limits)
    defer { f.remove() }
    try f.heartbeat()
    XCTAssertEqual(f.writes, 0)
    XCTAssertTrue(try f.persisted().requests.isEmpty)
    let workspace = try XCTUnwrap(f.send(.claim(), requestID: "claim").workspaces.first)
    // Establish a real GUI presentation once; a claim alone is not applied UI.
    try f.controller.observeWorkspace(workspaceID: workspace.id, drafts: [], isOpen: false)
    let before = try f.database.rows()
    let writes = f.writes
    var changes: [Set<String>] = []
    f.controller.didChange = { changes.append($0) }
    for _ in 0..<1000 {
      f.now += 5
      try f.heartbeat()
    }
    XCTAssertTrue(try f.inspect(workspace.id).ownerActive)
    XCTAssertEqual(try f.database.rows(), before)
    XCTAssertEqual(f.writes, writes)
    XCTAssertTrue(changes.isEmpty)
    XCTAssertEqual(try f.send(.state()).workspaces.first?.epoch, workspace.epoch)
    // Persist unrelated state long after the original claim. Recovery must use the renewed
    // connection's expiry at save time, even though no heartbeat updated the workspace row.
    try f.controller.observeWorkspace(workspaceID: "unrelated", drafts: [], isOpen: false)
    f.reload()
    XCTAssertTrue(try f.inspect(workspace.id).ownerActive)
    XCTAssertNil(try f.send(.state()).workspaces.first?.epoch)
    // The persisted owner's grace survives a long heartbeat-only period; no saved lease is trusted as live.
    f.now += 21
    XCTAssertFalse(try f.inspect(workspace.id).ownerActive)
  }

  @MainActor
  func testHeartbeatRetryDoesNotExtendLeaseOrReviveOldEpoch() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let heartbeat = ReviewControlOperation.heartbeat(interactive: true, cwd: f.directory.path)
    try f.send(heartbeat, requestID: "heartbeat")
    let workspace = try XCTUnwrap(f.send(.claim()).workspaces.first)
    f.now += 19
    try f.send(heartbeat, requestID: "heartbeat")
    XCTAssertThrowsError(
      try f.send(.heartbeat(interactive: true, cwd: "/tmp"), requestID: "heartbeat"))
    XCTAssertThrowsError(try f.send(.claim(), requestID: "heartbeat"))
    f.now += 2
    XCTAssertFalse(try f.inspect(workspace.id).ownerActive)
    try f.send(heartbeat, requestID: "heartbeat")
    XCTAssertFalse(try f.inspect(workspace.id).ownerActive)
    XCTAssertThrowsError(
      try f.send(
        .stage(
          workspaceID: workspace.id, epoch: workspace.epoch!,
          checkpoint: ReviewCheckpoint(id: "stale"))))
    let next = try f.claim(id: workspace.id)
    XCTAssertNotEqual(next.epoch, workspace.epoch)
  }

  @MainActor
  func testLeaseScopedReplayRecordsRetireOnlyAfterEpochChanges() throws {
    var limits = AgentReviewLimits()
    limits.requests = 4
    let f = try AgentReviewFixture(limits: limits)
    defer { f.remove() }
    let workspace = try f.claim()
    let old = ReviewControlOperation.stage(
      workspaceID: workspace.id, epoch: workspace.epoch!, checkpoint: ReviewCheckpoint(id: "one"))
    try f.send(old, requestID: "old")
    try f.send(
      .stage(
        workspaceID: workspace.id, epoch: workspace.epoch!, checkpoint: ReviewCheckpoint(id: "two"))
    )
    try f.send(
      .stage(
        workspaceID: workspace.id, epoch: workspace.epoch!,
        checkpoint: ReviewCheckpoint(id: "three")))
    try f.send(old, requestID: "old")
    XCTAssertEqual(try f.inspect(workspace.id).pendingCheckpointID, "three")
    f.now += 21
    let next = try f.claim(id: workspace.id)
    let persisted = try AgentReviewStore(fileURL: f.file).load(profile: "preview-tests", now: f.now)
    XCTAssertEqual(persisted.requests.count, 2)  // Only unscoped claims remain.
    XCTAssertTrue(persisted.workspaces[workspace.id]!.checkpointDigests.isEmpty)
    XCTAssertThrowsError(try f.send(old, requestID: "old"))
    XCTAssertEqual(try f.inspect(workspace.id).pendingCheckpointID, "three")
    // An old checkpoint ID is reusable under the new epoch, not mistaken for an applied old checkpoint.
    try f.send(
      .stage(workspaceID: workspace.id, epoch: next.epoch!, checkpoint: ReviewCheckpoint(id: "one"))
    )
    try f.send(.publish(workspaceID: workspace.id, epoch: next.epoch!, checkpointID: "one"))
    XCTAssertNotNil(try f.controller.readyApplication(workspaceID: workspace.id))
    f.reload()
    XCTAssertThrowsError(try f.send(old, requestID: "old"))
  }

  @MainActor
  func testReusedDisplayedCheckpointIDRequiresNewEpochApplication() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let workspace = try f.claim()
    try f.ready(workspace)
    let old = try XCTUnwrap(f.controller.readyApplication(workspaceID: workspace.id))
    try f.controller.markApplied(old)
    try f.controller.observeWorkspace(
      workspaceID: workspace.id, drafts: try f.inspect(workspace.id).drafts, isOpen: false)
    f.now += 21
    let next = try f.claim(id: workspace.id)
    try f.ready(next)
    let new = try XCTUnwrap(f.controller.readyApplication(workspaceID: workspace.id))
    XCTAssertNotEqual(new.epoch, old.epoch)
    XCTAssertFalse(try f.controller.markApplied(old))
    XCTAssertTrue(try f.controller.markApplied(new))
    XCTAssertTrue(try f.inspect(workspace.id).isOpen)
  }

  @MainActor
  func testUnscopedWriteReplayCannotRestoreAnObsoleteDigest() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let workspace = try f.claim()
    let a = String(repeating: "a", count: 64)
    let b = String(repeating: "b", count: 64)
    let old = ReviewControlOperation.written(path: f.path(), revision: a)
    try f.send(old, requestID: "old-write")
    try f.send(.written(path: f.path(), revision: b))
    try f.send(old, requestID: "old-write")
    try f.controller.observeExternalFileChange(
      workspaceID: workspace.id, path: f.path(), revision: a)
    XCTAssertEqual(try f.inspect(workspace.id).changes.first?.revision, a)
    f.reload()
    try f.send(old, requestID: "old-write")
    XCTAssertEqual(try f.inspect(workspace.id).changes.first?.revision, a)
  }

  @MainActor
  func testObsoleteDocumentAcknowledgmentsAreCompactedWithoutLosingFeedback() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let workspace = try f.claim()
    let old = ReviewChangeReference(id: "doc", revision: "v1")
    try f.controller.observeDocument(
      workspaceID: workspace.id, resourceID: old.id, path: f.path(), revision: old.revision,
      saved: true)
    let batch = try f.controller.submitFeedback(
      workspaceID: workspace.id, expectedRecipient: "session", changes: [old],
      text: "saved document")
    try f.send(.acknowledge(workspaceID: workspace.id, epoch: workspace.epoch!, changes: [old]))
    for revision in ["v2", "v3", "v4"] {
      try f.controller.observeDocument(
        workspaceID: workspace.id, resourceID: old.id, path: f.path(), revision: revision,
        saved: true)
      try f.send(
        .acknowledge(
          workspaceID: workspace.id, epoch: workspace.epoch!,
          changes: [.init(id: "doc", revision: revision)]))
    }
    let persisted = try AgentReviewStore(fileURL: f.file).load(profile: "preview-tests", now: f.now)
    XCTAssertEqual(
      persisted.workspaces[workspace.id]!.acknowledged, [old, .init(id: "doc", revision: "v4")])
    XCTAssertEqual(persisted.batches, [batch])
    XCTAssertEqual(try f.send(.receive).batches, [batch])
  }
}
