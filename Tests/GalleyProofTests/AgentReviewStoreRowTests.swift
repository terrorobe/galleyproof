import Foundation
import XCTest

@testable import GalleyProof

@MainActor
final class AgentReviewStoreRowTests: XCTestCase {
  func testObservationChangesOnlyItsRowsAndRetryAfterSQLiteRollback() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let store = AgentReviewStore(fileURL: f.file)
    var state = try f.persisted()
    var open = AgentReviewWorkspace(id: "open", title: "Open", root: nil)
    open.isOpen = true
    open.changes["note"] = ReviewChange(id: "note", revision: "1", kind: .feedback, saved: true)
    state.workspaces[open.id] = open
    state.privateDrafts[open.id] = ["note": "old"]
    let closed = AgentReviewWorkspace(id: "closed", title: "Closed", root: nil)
    state.workspaces[closed.id] = closed
    state.requests["request"] = AgentReviewRetirement.tombstone
    try store.save(state)
    try f.database.execute(
      """
      CREATE TRIGGER no_core BEFORE UPDATE OF core ON workspaces BEGIN SELECT raise(ABORT,'unchanged core'); END;
      CREATE TRIGGER no_replay BEFORE UPDATE ON requests BEGIN SELECT raise(ABORT,'unchanged request'); END;
      CREATE TRIGGER fail_draft BEFORE UPDATE ON workspace_entries WHEN NEW.kind='privateDraft'
        BEGIN SELECT raise(ABORT,'failed draft after revision'); END;
      """)
    let before = try f.database.rows()
    var patch = AgentReviewPersistedState(
      profile: state.profile, savedAt: f.now.addingTimeInterval(1))
    open.changes["note"]?.revision = "2"
    patch.workspaces[open.id] = open
    patch.privateDrafts[open.id] = ["note": "new\u{0}text"]
    func save() throws {
      try store.saveObservation(
        patch, workspaceID: open.id, writtenChanged: false, leaseExpirations: [:])
    }
    XCTAssertThrowsError(try save())
    XCTAssertEqual(try f.database.rows(), before)
    try f.database.execute("DROP TRIGGER fail_draft")
    try save()
    let read = try f.persisted()
    XCTAssertEqual(read.workspaces[open.id], open)
    XCTAssertEqual(read.privateDrafts[open.id], patch.privateDrafts[open.id])
    XCTAssertEqual(read.requests, state.requests)
    XCTAssertNil(read.workspaces[closed.id])
    XCTAssertEqual(try store.loadWorkspace(id: closed.id), closed)
  }

  func testOrderedHistoryAndMultipleRevisionsUseIndependentKeys() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let store = AgentReviewStore(fileURL: f.file)
    var state = try f.persisted()
    var workspace = AgentReviewWorkspace(id: "closed", title: "Retained", root: nil)
    let changes = ["B", "A"].map {
      ReviewChange(id: "same-id", revision: $0, kind: .document, saved: true)
    }
    let references = Set(changes.map(\.reference))
    workspace.acknowledged = references
    workspace.annotations = []
    state.workspaces[workspace.id] = workspace
    state.privateDrafts[workspace.id] = [:]
    for id in ["z", "m", "a"] {
      state.batches.append(
        .init(
          id: id, workspaceID: workspace.id, recipientSessionID: "pi", checkpointID: nil,
          createdAt: "", changes: changes, text: "", delivered: false))
      state.batchAcknowledgments[id] = references
    }
    state.written = ["c", "b", "a"].map { .init(sessionID: "pi", path: "/\($0)", revision: $0) }
    try store.save(state)
    state.batches.swapAt(0, 2)
    state.batchAcknowledgments["m"] = []
    state.written.remove(at: 1)
    try store.save(state)
    let restored = try f.persisted()
    XCTAssertEqual(restored.batches, state.batches)
    XCTAssertEqual(restored.batchAcknowledgments, state.batchAcknowledgments)
    XCTAssertEqual(restored.written, state.written)
    XCTAssertEqual(restored.privateDrafts, state.privateDrafts)
    XCTAssertEqual(try store.loadWorkspace(id: workspace.id), workspace)
  }

  func testDatabaseDirectoryAndSidecarsArePrivate() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let directory = f.directory.appendingPathComponent("private")
    let url = directory.appendingPathComponent("AgentReview.sqlite")
    let store = AgentReviewStore(fileURL: url)
    try store.save(.init(profile: "tests", savedAt: f.now))
    try withExtendedLifetime(store) {
      func mode(_ path: String) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
      }
      XCTAssertEqual(try mode(directory.path), 0o700)
      for suffix in ["", "-wal", "-shm"] { XCTAssertEqual(try mode(url.path + suffix), 0o600) }
      XCTAssertEqual(
        try ReviewDatabaseFixture(url: url).integer(
          "SELECT journal_mode='wal' FROM pragma_journal_mode"), 1)
    }
  }
}
