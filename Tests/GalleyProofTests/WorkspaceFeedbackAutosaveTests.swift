import AppKit
import SQLite3
import XCTest

@testable import GalleyProof

@MainActor
final class WorkspaceFeedbackAutosaveTests: XCTestCase {
  func testTypingUpdatesThePrivateGateImmediatelyButWritesOnlyAfterIdle() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let feedback = f.review.presentationModel
    let writes = f.writes
    feedback.draft.text = "Older bytes"
    let lastKey = ContinuousClock.now
    feedback.draft.text = "Last bytes: e\u{301}"
    let staged = try XCTUnwrap(feedback.eligibleChanges.first?.reference)
    XCTAssertEqual(f.writes, writes)
    XCTAssertNil(try f.persistedDraft())
    let state = try f.perform(.state(workspaceID: f.review.id))
    XCTAssertEqual(state.workspaces.first?.changes.first?.reference, staged)
    let wire = String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
    XCTAssertFalse(wire.contains("Last bytes"))
    XCTAssertTrue(feedback.submissionEnabled)
    try await waitUntil { (try? f.persistedDraft()) == feedback.draft }
    XCTAssertEqual(f.writes, writes + 1)
    XCTAssertGreaterThanOrEqual(try XCTUnwrap(f.lastWrite), lastKey + .milliseconds(500))
    XCTAssertEqual(
      try f.persisted().workspaces[f.review.id]?.changes[staged.id]?.revision, staged.revision)
  }

  func testEditingDuringBlockedIdleWritePreservesNewerRevision() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let feedback = f.review.presentationModel
    var lock: OpaquePointer?
    XCTAssertEqual(sqlite3_open_v2(f.ledger.path, &lock, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
    defer { sqlite3_close(lock) }
    XCTAssertEqual(sqlite3_exec(lock, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)
    let before = f.writes
    feedback.draft.text = "Snapshot already enqueued"
    try await waitUntil { f.writes > before }
    // The writer cannot commit until this actor releases the lock. Editing must still work.
    XCTAssertNil(feedback.error)
    feedback.draft.text = "Newer than the in-flight snapshot"
    XCTAssertEqual(sqlite3_exec(lock, "ROLLBACK", nil, nil, nil), SQLITE_OK)
    try await waitUntil { (try? f.persistedDraft()) == feedback.draft }
    XCTAssertNil(feedback.error)
  }

  func testContinuousEditsDoNotPostponeSavingIndefinitely() async throws {
    var savedAt: ContinuousClock.Instant?
    let timer = WorkspaceFeedbackAutosave { savedAt = .now }
    defer { timer.cancel() }
    let start = ContinuousClock.now
    // Never leave an idle interval. The first burst must still fire at its maximum age.
    repeat {
      timer.edited()
      try await Task.sleep(for: .milliseconds(100))
    } while savedAt == nil && ContinuousClock.now < start + .seconds(3)
    let elapsed = start.duration(to: try XCTUnwrap(savedAt))
    XCTAssertGreaterThanOrEqual(elapsed, .seconds(2))
    XCTAssertLessThan(elapsed, .seconds(3))
  }

  func testSendRejectsInputChangedDuringPreflightThenCommitsOnlyLatest() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let feedback = f.review.presentationModel
    feedback.beginGeneral()
    feedback.draft.text = "Not the final revision"
    feedback.submit()
    XCTAssertTrue(feedback.isSubmitting)
    feedback.draft.text = "Latest e\u{301}"
    let expected = try XCTUnwrap(feedback.eligibleChanges.first?.reference)
    try await waitUntil { !feedback.isSubmitting }
    XCTAssertTrue(feedback.batches.isEmpty)
    XCTAssertTrue(feedback.showingGeneralEditor)
    XCTAssertEqual(feedback.draft.text, "Latest e\u{301}")
    feedback.submit()
    try await waitUntil { !feedback.isSubmitting }
    let batch = try XCTUnwrap(feedback.batches.first)
    XCTAssertEqual(batch.changes.map(\.reference), [expected])
    XCTAssertEqual(Data(batch.text.utf8), Data("General note:\nLatest e\u{301}".utf8))
    try await Task.sleep(for: .milliseconds(550))
    XCTAssertNil(try f.persistedDraft())
    XCTAssertEqual(try f.persisted().batches.map(\.id), [batch.id])
  }

  func testScopeDetachAndCloseAreDurabilityBarriers() throws {
    let f = try Fixture()
    defer { f.dispose() }
    let path = f.root.appendingPathComponent("attached.md")
    try "Body".write(to: path, atomically: true, encoding: .utf8)
    let doc = try f.workspace.attachDraft(path, to: f.review, role: .body, focus: false)
    let feedback = f.review.presentationModel
    feedback.beginGeneral()
    feedback.draft.text = "Scoped comment"
    feedback.draft.path = doc.fileURL.path
    XCTAssertEqual(try f.persistedDraft(), feedback.draft)
    feedback.draft.text = "Before detach"
    f.failWrites = true
    f.workspace.detachDraft(doc, focus: false)
    XCTAssertTrue(doc.reviewWorkspace === f.review)
    let response = f.workspace.handleControlRequest(
      ControlRequest(command: .close, path: doc.fileURL.path))
    XCTAssertFalse(response.ok)
    XCTAssertTrue(response.closedPaths.isEmpty)
    XCTAssertFalse(doc.isClosed)
    XCTAssertEqual(feedback.draft.text, "Before detach")
    XCTAssertTrue(feedback.showingGeneralEditor)
    XCTAssertNotNil(feedback.error)
    f.failWrites = false
    feedback.onRetry?()
    feedback.draft.text = "Detach now"
    f.workspace.detachDraft(doc, focus: false)
    XCTAssertNil(doc.reviewWorkspace)
    XCTAssertEqual(try f.persistedDraft(), feedback.draft)
    feedback.draft.text = "Before close"
    f.review.close()
    XCTAssertTrue(f.review.isClosed)
    XCTAssertEqual(try f.persistedDraft(), feedback.draft)
  }

  func testFailedQuitFlushPreservesEditorUntilRetry() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let delegate = AppDelegate(
      sessionStore: ViewerSessionStore(defaults: defaults), workspace: f.workspace)
    let feedback = f.review.presentationModel
    feedback.beginGeneral()
    feedback.draft.text = "Quit must not lose me"
    let draft = feedback.draft
    f.failWrites = true
    var reply: Bool?
    XCTAssertEqual(delegate.requestTermination { reply = $0 }, .terminateLater)
    try await waitUntil { reply != nil }
    XCTAssertEqual(reply, false)
    XCTAssertFalse(f.review.isClosed)
    XCTAssertFalse(feedback.closePending)
    XCTAssertTrue(feedback.showingGeneralEditor)
    XCTAssertEqual(feedback.draft, draft)
    XCTAssertNil(try f.persistedDraft())
    f.failWrites = false
    feedback.onRetry?()
    feedback.draft.text += " (retry)"
    reply = nil
    XCTAssertEqual(delegate.requestTermination { reply = $0 }, .terminateLater)
    try await waitUntil { reply != nil }
    XCTAssertEqual(reply, true)
    XCTAssertEqual(try f.persistedDraft(), feedback.draft)
  }

  @MainActor
  private final class Fixture {
    let root = FileManager.default.temporaryDirectory.canonicalFileURL
      .appendingPathComponent(UUID().uuidString)
    var ledger: URL { root.appendingPathComponent("review.sqlite") }
    private(set) var writes = 0
    private(set) var lastWrite: ContinuousClock.Instant?
    var failWrites = false
    lazy var store = AgentReviewStore(fileURL: ledger) { [unowned self] _ in
      writes += 1
      lastWrite = .now
      if failWrites { throw GitReviewError(message: "Injected Feedback save failure") }
    }
    lazy var workspace = WorkspaceController(
      suppressWindowPresentation: true, reviewStore: ReviewMetadataStore(directory: root),
      agentStore: store)
    lazy var review = workspace.openWorkspace(
      ReviewWorkspaceSession(drafts: [], selectedDraftPath: nil, frame: nil, id: "private-review"))

    init() throws {
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      _ = try perform(.heartbeat(interactive: true, cwd: root.path))
      _ = try perform(.claim(workspaceID: review.id))
    }

    func perform(_ operation: ReviewControlOperation) throws -> ReviewControlResult {
      try workspace.reviewBridge.controller.perform(
        ControlRequest(
          command: .review, sessionID: "test", protocolVersion: ControlEndpoint.protocolVersion,
          clientID: "client", requestID: UUID().uuidString, review: operation))
    }

    func persisted() throws -> AgentReviewPersistedState {
      try AgentReviewStore(fileURL: ledger).load(profile: "default", now: Date())
    }

    func persistedDraft() throws -> WorkspaceFeedbackDraft? {
      guard let encoded = try persisted().privateDrafts[review.id]?["workspace-feedback"] else {
        return nil
      }
      return try JSONDecoder().decode(WorkspaceFeedbackDraft.self, from: Data(encoded.utf8))
    }

    func dispose() {
      if let active = workspace.closeCoordinator.active { workspace.closeCoordinator.end(active) }
      workspace.closeAllForShutdown()
      try? FileManager.default.removeItem(at: root)
    }
  }
}
