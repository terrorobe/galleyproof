import Foundation
import XCTest

@testable import GalleyProof

@MainActor
final class AgentReviewFixture {
  let directory: URL
  let file: URL
  var database: ReviewDatabaseFixture { .init(url: file) }
  func persisted() throws -> AgentReviewPersistedState {
    try AgentReviewStore(fileURL: file).load(profile: "preview-tests", now: now)
  }
  var now = Date(timeIntervalSince1970: 1_800_000_000)
  var failWrites = false
  var writes = 0
  var controller: AgentReviewController!
  var limits: AgentReviewLimits

  init(limits: AgentReviewLimits = AgentReviewLimits()) throws {
    self.limits = limits
    directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    file = directory.appendingPathComponent("state.sqlite")
    reload()
  }

  func reload(profile: String = "preview-tests") {
    let store = AgentReviewStore(fileURL: file) { [unowned self] _ in
      if self.failWrites { throw AgentReviewError(message: "Injected persistence failure") }
      self.writes += 1
    }
    controller = AgentReviewController(
      store: store, profile: profile, clock: { [unowned self] in self.now }, limits: limits)
  }

  func remove() { try? FileManager.default.removeItem(at: directory) }
  func path(_ name: String = "draft.md") -> String { directory.appendingPathComponent(name).path }

  @discardableResult
  func send(
    _ operation: ReviewControlOperation, session: String = "session", client: String = "client",
    requestID: String = UUID().uuidString,
    prepareClose: (String) throws -> ReviewWorkspaceSession? = { _ in nil }
  ) throws -> ReviewControlResult {
    var root: String?
    var comparison: AgentReviewResolvedComparison?
    if case .claim(_, let checkout?, _) = operation {
      root = try GitReviewRepository.discover(at: URL(fileURLWithPath: checkout)).root.path
    }
    if case .stage(let id, _, let checkpoint) = operation,
      let checkout = controller.inspect(id)?.root,
      let selection = try controller.comparisonToResolve(workspaceID: id, checkpoint: checkpoint)
    {
      comparison = try AgentReviewResolvedComparison.resolve(root: checkout, comparison: selection)
    }
    return try controller.perform(
      ControlRequest(
        command: .review, sessionID: session, protocolVersion: 3, clientID: client,
        requestID: requestID, review: operation),
      resolvedCheckout: root, resolvedComparison: comparison, prepareClose: prepareClose)
  }

  func heartbeat(session: String = "session", client: String = "client") throws {
    try send(.heartbeat(interactive: true, cwd: directory.path), session: session, client: client)
  }

  func claim(session: String = "session", client: String = "client", id: String? = nil) throws
    -> ReviewWorkspacePublicState
  {
    try heartbeat(session: session, client: client)
    return try XCTUnwrap(
      send(.claim(workspaceID: id, title: "Review"), session: session, client: client).workspaces
        .first)
  }

  func ready(_ workspace: ReviewWorkspacePublicState, checkpointID: String = "checkpoint") throws {
    let epoch = try XCTUnwrap(workspace.epoch)
    try send(
      .stage(
        workspaceID: workspace.id, epoch: epoch, checkpoint: ReviewCheckpoint(id: checkpointID)))
    try send(.publish(workspaceID: workspace.id, epoch: epoch, checkpointID: checkpointID))
  }

  func inspect(_ id: String) throws -> ReviewWorkspacePublicState {
    try XCTUnwrap(controller.inspect(id))
  }
}

final class AgentReviewControllerTests: XCTestCase {
  @MainActor
  func testHealthyOwnerLeasesAndReclaimEpochs() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let first = try f.claim()
    XCTAssertTrue(first.id.hasPrefix("document-"))
    XCTAssertNil(first.root)
    XCTAssertFalse(first.isOpen)
    try f.heartbeat(session: "other", client: "other-client")
    XCTAssertThrowsError(
      try f.send(.claim(workspaceID: first.id), session: "other", client: "other-client"))
    for _ in 0..<8 {
      f.now += 5
      try f.heartbeat()
      XCTAssertTrue(try f.inspect(first.id).ownerActive)
    }
    XCTAssertThrowsError(try f.heartbeat(client: "replacement"))
    f.now += 20
    XCTAssertFalse(try f.inspect(first.id).ownerActive)
    try f.heartbeat()
    XCTAssertThrowsError(
      try f.send(
        .stage(
          workspaceID: first.id, epoch: first.epoch!, checkpoint: ReviewCheckpoint(id: "stale"))))
    let renewed = try f.claim(id: first.id)
    XCTAssertNotEqual(first.epoch, renewed.epoch)
    try f.send(.disconnect)
    let next = try f.claim(session: "other", client: "other-client", id: first.id)
    XCTAssertEqual(next.ownerSessionID, "other")
    XCTAssertNil(try f.send(.state(workspaceID: first.id)).workspaces.first?.epoch)
  }

  @MainActor
  func testStartupGraceRequiresExplicitReclaimAndExpires() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let first = try f.claim()
    try f.ready(first)
    f.now += 500
    f.reload()
    XCTAssertTrue(try f.inspect(first.id).ownerActive)
    XCTAssertNil(try f.controller.readyApplication(workspaceID: first.id))
    try f.heartbeat(session: "other", client: "other")
    XCTAssertThrowsError(
      try f.send(.claim(workspaceID: first.id), session: "other", client: "other"))
    let reconnected = try f.claim(client: "reconnected", id: first.id)
    XCTAssertNotEqual(first.epoch, reconnected.epoch)
    XCTAssertThrowsError(
      try f.send(
        .publish(workspaceID: first.id, epoch: first.epoch!, checkpointID: "checkpoint"),
        client: "reconnected"))
    f.reload()
    f.now += 21
    let next = try f.claim(session: "other", client: "other", id: first.id)
    XCTAssertEqual(next.ownerSessionID, "other")
  }

  @MainActor
  func testInvalidTargetDoesNotSupersedeAStagedCheckpoint() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let owner = try f.claim()
    XCTAssertEqual(
      try f.send(.heartbeat(interactive: true, cwd: f.directory.path)).supportsTargetURL, true)
    let epoch = try XCTUnwrap(owner.epoch)
    let target = "https://hub.example/Org/Repo/issues/42/"
    func stage(_ id: String, _ url: String) throws {
      try f.send(
        .stage(workspaceID: owner.id, epoch: epoch, checkpoint: .init(id: id, targetURL: url)))
    }
    try stage("first", target)
    for input in [
      "http://hub.example/o/r/issues/3", "https://me@hub.example/o/r/issues/3",
      "https://hub.example:443/o/r/issues/3", "https://hub.example:/o/r/issues/3",
      "https://hub.example/o/../issues/3", "https://hub.example/o/r/issues/2147483648",
      "https://hub.example/o/r/pull/0", "https://hub.example/o/r/pull/3/files",
      target + "?all", target + "#comment", target + "\n",
    ] {
      XCTAssertThrowsError(try stage("bad", input), input)
    }
    XCTAssertThrowsError(try stage("first", "https://hub.example/Org/Repo/pull/42"))
    XCTAssertEqual(
      f.controller.pendingApplication(workspaceID: owner.id)?.checkpoint.targetURL, target)
    XCTAssertNil(f.controller.committedTargetChange(workspaceID: owner.id))
  }

  @MainActor
  func testStableRequestIDsForClaimStagePublishAcknowledgeAndRelease() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    try f.heartbeat()
    let claim = ReviewControlOperation.claim(title: "Docs")
    let first = try XCTUnwrap(f.send(claim, requestID: "claim").workspaces.first)
    XCTAssertEqual(try f.send(claim, requestID: "claim").workspaces.first?.id, first.id)
    XCTAssertThrowsError(try f.send(.claim(title: "Other"), requestID: "claim"))
    let stage = ReviewControlOperation.stage(
      workspaceID: first.id, epoch: first.epoch!, checkpoint: ReviewCheckpoint(id: "one"))
    try f.send(stage, requestID: "stage")
    try f.send(stage, requestID: "stage")
    try f.send(
      .stage(workspaceID: first.id, epoch: first.epoch!, checkpoint: ReviewCheckpoint(id: "two")))
    try f.send(stage, requestID: "stage")
    XCTAssertEqual(try f.inspect(first.id).pendingCheckpointID, "two")
    XCTAssertThrowsError(
      try f.send(.publish(workspaceID: first.id, epoch: first.epoch!, checkpointID: "one")))
    let publish = ReviewControlOperation.publish(
      workspaceID: first.id, epoch: first.epoch!, checkpointID: "two")
    try f.send(publish, requestID: "publish")
    let application = try XCTUnwrap(f.controller.readyApplication(workspaceID: first.id))
    XCTAssertTrue(try f.controller.markApplied(application))
    try f.controller.observeWorkspace(
      workspaceID: first.id, drafts: try f.inspect(first.id).drafts, isOpen: false)
    try f.send(publish, requestID: "publish")
    XCTAssertFalse(try f.controller.markApplied(application))
    XCTAssertFalse(try f.inspect(first.id).isOpen)
    try f.controller.observeDocument(
      workspaceID: first.id, resourceID: "doc", path: f.path(), revision: "saved", saved: true)
    let ack = ReviewControlOperation.acknowledge(
      workspaceID: first.id, epoch: first.epoch!, changes: [.init(id: "doc", revision: "saved")])
    try f.send(ack, requestID: "ack")
    try f.controller.observeDocument(
      workspaceID: first.id, resourceID: "doc", path: f.path(), revision: "newer", saved: true)
    try f.send(ack, requestID: "ack")
    XCTAssertFalse(try f.inspect(first.id).changes.first!.acknowledged)
    let release = ReviewControlOperation.release(workspaceID: first.id, epoch: first.epoch!)
    try f.send(release, requestID: "release")
    let next = try f.claim(session: "next", client: "next", id: first.id)
    XCTAssertThrowsError(try f.send(release, requestID: "release"))
    XCTAssertEqual(try f.inspect(first.id).ownerSessionID, next.ownerSessionID)
    f.reload()
    XCTAssertThrowsError(try f.send(release, requestID: "release"))
    XCTAssertEqual(try f.inspect(first.id).ownerSessionID, "next")
  }

  @MainActor
  func testOwnerCloseRequiresAuthorityAndCommitsBeforeAbandoningPendingWork() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let owner = try f.claim()
    let id = owner.id
    let epoch = try XCTUnwrap(owner.epoch)
    let close = ReviewControlOperation.close(workspaceID: id, epoch: epoch)
    try f.ready(owner)
    let inFlight = try XCTUnwrap(f.controller.readyApplication(workspaceID: id))
    try f.heartbeat(session: "other", client: "other")
    let neverPrepare: (String) -> ReviewWorkspaceSession? = { _ in
      XCTFail("Unauthorized close")
      return nil
    }
    XCTAssertThrowsError(
      try f.send(close, session: "other", client: "other", prepareClose: neverPrepare))
    XCTAssertThrowsError(try f.send(close, client: "wrong", prepareClose: neverPrepare))
    XCTAssertThrowsError(
      try f.send(.close(workspaceID: id, epoch: "wrong"), prepareClose: neverPrepare))
    XCTAssertTrue(try f.inspect(id).pendingReady)

    f.failWrites = true
    XCTAssertThrowsError(try f.send(close, requestID: "close"))
    XCTAssertTrue(try f.inspect(id).pendingReady)
    XCTAssertEqual(f.controller.ownedWorkspaceIDs(session: "session"), [id])
    f.failWrites = false
    XCTAssertThrowsError(try f.send(close, prepareClose: neverPrepare))
    try f.controller.retryPersistence()
    let closed = try XCTUnwrap(f.send(close, requestID: "close").workspaces.first)
    XCTAssertFalse(closed.isOpen)
    XCTAssertNil(closed.ownerSessionID)
    XCTAssertNil(closed.pendingCheckpointID)
    XCTAssertFalse(closed.pendingReady)
    XCTAssertTrue(f.controller.ownedWorkspaceIDs(session: "session").isEmpty)
    XCTAssertThrowsError(try f.controller.markApplied(inFlight))
    f.reload()
    XCTAssertFalse(try f.inspect(id).pendingReady)
    XCTAssertNil(f.controller.pendingApplication(workspaceID: id))
    let next = try f.claim(id: id)
    try f.ready(next, checkpointID: "next")
    XCTAssertThrowsError(try f.send(close, requestID: "close", prepareClose: neverPrepare))
    XCTAssertEqual(try f.inspect(id).pendingCheckpointID, "next")
  }

  @MainActor
  func testCloseCannotAcknowledgeSavedEditsOrPrivateOrSubmittedFeedback() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let owner = try f.claim()
    let epoch = try XCTUnwrap(owner.epoch)
    let id = owner.id
    let close = ReviewControlOperation.close(workspaceID: id, epoch: epoch)
    try f.controller.observeDocument(
      workspaceID: id, resourceID: "body", path: f.path(), revision: "saved", saved: true)
    XCTAssertThrowsError(try f.send(close, requestID: "blocked"))
    try f.send(
      .acknowledge(workspaceID: id, epoch: epoch, changes: [.init(id: "body", revision: "saved")]))
    try f.controller.observeFeedbackDraft(
      workspaceID: id, resourceID: "note", revision: "draft", kind: .feedback, text: "Private")
    XCTAssertThrowsError(try f.send(close))
    XCTAssertEqual(
      f.controller.privateFeedbackDraft(workspaceID: id, resourceID: "note"), "Private")
    let batch = try f.controller.submitFeedback(
      workspaceID: id, expectedRecipient: "session",
      changes: [.init(id: "note", revision: "draft")],
      text: "Human submitted", submissionID: "submit")
    XCTAssertThrowsError(try f.send(close))
    try f.send(.receipt(batchID: batch.id))
    XCTAssertThrowsError(try f.send(close))
    try f.send(.acknowledge(workspaceID: id, epoch: epoch, changes: batch.changes.map(\.reference)))
    XCTAssertThrowsError(try f.send(close, requestID: "blocked"))
    try f.send(close)
    XCTAssertFalse(f.controller.isRetired(workspaceID: id))
    XCTAssertEqual(f.controller.submittedBatches(workspaceID: id).map(\.id), [batch.id])
  }

  @MainActor
  func testDraftPrivacyImmutableSubmissionReceiptsAndExactRevisions() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let workspace = try f.claim()
    let id = workspace.id
    let epoch = workspace.epoch!
    try f.ready(workspace)
    try f.controller.observeFeedbackDraft(
      workspaceID: id, resourceID: "note", revision: "v1", kind: .annotation,
      path: "src/file.swift", text: "PRIVATE ANCHOR")
    XCTAssertNil(try f.controller.readyApplication(workspaceID: id))
    let safe = String(decoding: try JSONEncoder().encode(f.send(.state())), as: UTF8.self)
    XCTAssertFalse(safe.contains("PRIVATE ANCHOR"))
    XCTAssertEqual(try f.persisted().privateDrafts[id]?["note"], "PRIVATE ANCHOR")
    XCTAssertTrue(try f.send(.receive).batches.isEmpty)
    let reference = ReviewChangeReference(id: "note", revision: "v1")
    let ack = ReviewControlOperation.acknowledge(
      workspaceID: id, epoch: epoch, changes: [reference])
    XCTAssertThrowsError(try f.send(ack))
    let batch = try f.controller.submitFeedback(
      workspaceID: id, expectedRecipient: "session", changes: [reference], text: "PUBLIC ANCHOR",
      submissionID: "submit")
    XCTAssertEqual(batch.changes.map(\.reference), [reference])
    XCTAssertEqual(
      try f.controller.submitFeedback(
        workspaceID: id, expectedRecipient: "session", changes: [reference], text: "PUBLIC ANCHOR",
        submissionID: "submit"), batch)
    XCTAssertThrowsError(
      try f.controller.submitFeedback(
        workspaceID: id, expectedRecipient: "session", changes: [reference], text: "changed",
        submissionID: "submit"))
    try f.controller.observeFeedbackDraft(
      workspaceID: id, resourceID: "note", revision: "v2", kind: .annotation, text: "NEW PRIVATE")
    XCTAssertEqual(try f.send(.receive).batches, [batch])
    XCTAssertThrowsError(try f.send(ack))
    try f.send(.receipt(batchID: batch.id), requestID: "receipt")
    try f.send(.receipt(batchID: batch.id), requestID: "receipt")
    XCTAssertNil(try f.controller.readyApplication(workspaceID: id))
    try f.send(ack)
    XCTAssertNil(try f.controller.readyApplication(workspaceID: id))
    XCTAssertFalse(try f.inspect(id).changes.first { $0.revision == "v2" }!.acknowledged)
    XCTAssertThrowsError(
      try f.send(
        .acknowledge(workspaceID: id, epoch: epoch, changes: [.init(id: "note", revision: "v2")])))
    try f.controller.discardFeedbackDraft(workspaceID: id, resourceID: "note")
    XCTAssertNotNil(try f.controller.readyApplication(workspaceID: id))
    f.reload()
    _ = try f.claim(id: id)
    XCTAssertTrue(try f.send(.receive).batches.isEmpty)
    XCTAssertNil(f.controller.privateFeedbackDraft(workspaceID: id, resourceID: "note"))
  }

  @MainActor
  func testUnsavedDocumentAndDiscardPreserveSavedHumanGate() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let workspace = try f.claim()
    let id = workspace.id
    try f.ready(workspace)
    try f.controller.observeDocument(
      workspaceID: id, resourceID: "doc", path: f.path(), revision: "saved", saved: true)
    try f.controller.observeDocument(
      workspaceID: id, resourceID: "doc", path: f.path(), revision: "buffer", saved: false)
    XCTAssertThrowsError(
      try f.send(
        .acknowledge(
          workspaceID: id, epoch: workspace.epoch!, changes: [.init(id: "doc", revision: "buffer")])
      ))
    XCTAssertThrowsError(
      try f.controller.submitFeedback(
        workspaceID: id, expectedRecipient: "session",
        changes: [.init(id: "doc", revision: "buffer")], text: "unsaved"))
    try f.controller.discardDocumentBuffer(workspaceID: id, resourceID: "doc")
    XCTAssertEqual(try f.inspect(id).changes.first?.revision, "saved")
    XCTAssertNil(try f.controller.readyApplication(workspaceID: id))
    try f.send(
      .acknowledge(
        workspaceID: id, epoch: workspace.epoch!, changes: [.init(id: "doc", revision: "saved")]))
    f.controller.presentationBlocker = { _ in ReviewUpdateBlocker(.human, "A live editor is active")
    }
    XCTAssertNil(try f.controller.readyApplication(workspaceID: id))
    XCTAssertEqual(f.controller.updateBlocker(workspaceID: id)?.kind, .human)
    f.controller.presentationBlocker = { _ in
      ReviewUpdateBlocker(.interaction, "Recent human interaction")
    }
    XCTAssertNil(try f.controller.readyApplication(workspaceID: id))
    f.controller.presentationBlocker = { _ in nil }
    XCTAssertNotNil(try f.controller.readyApplication(workspaceID: id))
  }

  @MainActor
  func testWrittenReceiptsNeverClearViewerHumanEdits() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let workspace = try f.claim()
    let hash = String(repeating: "a", count: 64)
    try f.controller.observeDocument(
      workspaceID: workspace.id, resourceID: "human", path: f.path(), revision: hash, saved: true)
    try f.controller.observeExternalFileChange(
      workspaceID: workspace.id, path: f.path(), revision: hash)
    XCTAssertEqual(try f.inspect(workspace.id).changes.count, 2)
    try f.send(.written(path: f.path(), revision: hash))
    XCTAssertEqual(try f.inspect(workspace.id).changes.map(\.id), ["human"])
    try f.controller.observeExternalFileChange(
      workspaceID: workspace.id, path: f.path(), revision: hash)
    XCTAssertEqual(try f.inspect(workspace.id).changes.map(\.id), ["human"])
    try f.controller.observeExternalFileChange(
      workspaceID: workspace.id, path: f.path(), revision: "other")
    try f.send(.written(path: f.path(), revision: hash))
    XCTAssertEqual(try f.inspect(workspace.id).changes.count, 2)
    XCTAssertThrowsError(try f.send(.written(path: f.path(), revision: "not-a-hash")))
  }

  @MainActor
  func testTakeoverDoesNotRerouteFeedbackOrAllowStaleAcknowledgment() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let workspace = try f.claim()
    try f.ready(workspace)
    try f.controller.markApplied(
      XCTUnwrap(f.controller.readyApplication(workspaceID: workspace.id)))
    try f.controller.observeFeedbackDraft(
      workspaceID: workspace.id, resourceID: "note", revision: "v1", text: "feedback")
    let reference = ReviewChangeReference(id: "note", revision: "v1")
    let batch = try f.controller.submitFeedback(
      workspaceID: workspace.id, expectedRecipient: "session", changes: [reference],
      text: "feedback")
    try f.send(.release(workspaceID: workspace.id, epoch: workspace.epoch!))
    let next = try f.claim(session: "next", client: "next", id: workspace.id)
    XCTAssertEqual(f.controller.feedbackRecipient(workspaceID: workspace.id), "session")
    XCTAssertTrue(try f.send(.receive, session: "next", client: "next").batches.isEmpty)
    XCTAssertEqual(try f.send(.receive).batches.map(\.id), [batch.id])
    XCTAssertThrowsError(try f.send(.receipt(batchID: batch.id), session: "next", client: "next"))
    try f.send(.receipt(batchID: batch.id))
    XCTAssertThrowsError(
      try f.send(
        .acknowledge(workspaceID: workspace.id, epoch: workspace.epoch!, changes: [reference])))
    XCTAssertThrowsError(
      try f.send(
        .acknowledge(workspaceID: workspace.id, epoch: next.epoch!, changes: [reference]),
        session: "next", client: "next"))
  }

  @MainActor
  func testPersistenceFailurePreservesPreviousOutboxAndBlocksApplication() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let workspace = try f.claim()
    try f.ready(workspace)
    let application = try XCTUnwrap(f.controller.readyApplication(workspaceID: workspace.id))
    let before = try f.database.rows()
    f.failWrites = true
    XCTAssertThrowsError(try f.controller.markApplied(application))
    XCTAssertEqual(try f.database.rows(), before)
    XCTAssertNil(try f.controller.readyApplication(workspaceID: workspace.id))
    XCTAssertThrowsError(
      try f.controller.observeDocument(
        workspaceID: workspace.id, resourceID: "doc", path: f.path(), revision: "unsaved",
        saved: false))
    XCTAssertFalse(try f.inspect(workspace.id).changes.first!.saved)
    f.failWrites = false
    try f.controller.retryPersistence()
    XCTAssertNil(try f.controller.readyApplication(workspaceID: workspace.id))
    try f.controller.discardDocumentBuffer(workspaceID: workspace.id, resourceID: "doc")
    XCTAssertNotNil(try f.controller.readyApplication(workspaceID: workspace.id))
    f.controller = nil  // Close the SQLite connection before replacing the fixture on disk.
    try "corrupt".write(to: f.file, atomically: true, encoding: .utf8)
    f.reload()
    XCTAssertNotNil(f.controller.persistenceError)
    XCTAssertThrowsError(try f.heartbeat())
    XCTAssertThrowsError(try f.controller.retryPersistence())
    XCTAssertEqual(try String(contentsOf: f.file, encoding: .utf8), "corrupt")
  }

  @MainActor
  func testLimitsRejectNewDataWithoutTrimmingSubmittedFeedback() throws {
    var limits = AgentReviewLimits()
    limits.batches = 1
    let f = try AgentReviewFixture(limits: limits)
    defer { f.remove() }
    let workspace = try f.claim()
    let reference = ReviewChangeReference(id: "note", revision: "v1")
    try f.controller.observeFeedbackDraft(
      workspaceID: workspace.id, resourceID: "note", revision: "v1", text: "first")
    let first = try f.controller.submitFeedback(
      workspaceID: workspace.id, expectedRecipient: "session", changes: [reference], text: "first")
    XCTAssertThrowsError(
      try f.controller.submitFeedback(
        workspaceID: workspace.id, expectedRecipient: "session", changes: [reference],
        text: "second"))
    XCTAssertEqual(try f.send(.receive).batches, [first])
    f.reload(profile: "wrong-profile")
    XCTAssertNotNil(f.controller.persistenceError)
    XCTAssertThrowsError(try f.heartbeat())
  }

  @MainActor
  func testAttachmentValidationOwnershipOrderingAndRenameKeepsSubmittedPaths() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let first = try f.claim()
    let path = f.path()
    var checkpoint = ReviewCheckpoint(
      id: "attachments",
      drafts: [.init(path: path, role: .body), .init(path: f.path("reply.md"), role: .draft)],
      selected: path)
    f.controller.validateApplication = { _ in
      throw AgentReviewError(message: "Live ownership collision")
    }
    XCTAssertThrowsError(
      try f.send(.stage(workspaceID: first.id, epoch: first.epoch!, checkpoint: checkpoint)))
    XCTAssertNil(try f.inspect(first.id).pendingCheckpointID)
    f.controller.validateApplication = { _ in }
    try f.send(.stage(workspaceID: first.id, epoch: first.epoch!, checkpoint: checkpoint))
    let second = try f.claim()
    XCTAssertThrowsError(
      try f.send(.stage(workspaceID: second.id, epoch: second.epoch!, checkpoint: checkpoint)))
    try f.send(.publish(workspaceID: first.id, epoch: first.epoch!, checkpointID: checkpoint.id))
    try f.controller.markApplied(XCTUnwrap(f.controller.readyApplication(workspaceID: first.id)))
    checkpoint = ReviewCheckpoint(id: "reorder", order: [f.path("reply.md")])
    try f.send(.stage(workspaceID: first.id, epoch: first.epoch!, checkpoint: checkpoint))
    try f.send(.publish(workspaceID: first.id, epoch: first.epoch!, checkpointID: checkpoint.id))
    let application = try XCTUnwrap(f.controller.readyApplication(workspaceID: first.id))
    XCTAssertEqual(application.drafts.map(\.path), [f.path("reply.md"), path])
    try f.controller.markApplied(application)
    try f.controller.observeDocument(
      workspaceID: first.id, resourceID: "doc", path: path, revision: "saved", saved: true)
    let batch = try f.controller.submitFeedback(
      workspaceID: first.id, expectedRecipient: "session",
      changes: [.init(id: "doc", revision: "saved")], text: "Read the body")
    try f.controller.renameResourcePaths(from: path, to: f.path("renamed.md"))
    XCTAssertEqual(try f.inspect(first.id).drafts.last?.path, f.path("renamed.md"))
    XCTAssertEqual(try f.send(.receive).batches.first?.changes, batch.changes)
    XCTAssertEqual(batch.changes.first?.path, path)
    XCTAssertThrowsError(
      try f.send(
        .stage(
          workspaceID: first.id, epoch: first.epoch!,
          checkpoint: ReviewCheckpoint(id: "no-code", selected: "code"))))
    XCTAssertThrowsError(
      try f.send(
        .stage(
          workspaceID: first.id, epoch: first.epoch!,
          checkpoint: ReviewCheckpoint(
            id: "no-git", comparison: ReviewComparison(scope: .uncommitted)))))
  }
}
