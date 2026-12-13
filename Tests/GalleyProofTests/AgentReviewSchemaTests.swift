import Foundation
import XCTest

@testable import GalleyProof

@MainActor
final class AgentReviewSchemaTests: XCTestCase {
  func testLegacyWholeLedgerAtDatabasePathFailsClosedWithoutRewritingIt() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let legacy = Data(
      """
      {"schemaVersion":3,"profile":"preview-tests","savedAt":0,"workspaces":{},"batches":[],
       "receipts":[],"requests":{},"written":[],"submissions":{},"privateDrafts":{}}
      """.utf8)
    try legacy.write(to: f.file, options: .atomic)
    f.reload()
    XCTAssertNotNil(f.controller.persistenceError)
    XCTAssertThrowsError(try f.claim())
    XCTAssertThrowsError(try f.controller.retryPersistence())
    XCTAssertEqual(try Data(contentsOf: f.file), legacy)
  }

  func testLegacyCleanupFencesDoNotProveReceipt() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let store = AgentReviewStore(fileURL: f.file)
    let receipt = ReviewControlOperation.receipt(batchID: "legacy-batch")
    try f.heartbeat()
    XCTAssertThrowsError(try f.send(receipt, requestID: "old-request"))
    var legacy = try store.load(profile: "preview-tests", now: f.now)
    legacy.submissions["legacy-batch"] = ""
    legacy.requests = legacy.requests.mapValues { _ in AgentReviewRetirement.tombstone }
    try store.save(legacy)
    f.reload()
    try f.heartbeat()
    XCTAssertThrowsError(try f.send(receipt, requestID: "old-request")) {
      XCTAssertEqual($0.localizedDescription, AgentReviewRetirement.rejection)
    }
    XCTAssertThrowsError(try f.send(receipt)) {
      XCTAssertEqual($0.localizedDescription, "No submitted batch is addressed to this session.")
    }
  }

  func testPresentationAuthorityRoundTripsAndFutureSchemasAreRetained() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let store = AgentReviewStore(fileURL: f.file)
    var state = try f.persisted()
    var review = AgentReviewWorkspace(id: "review", title: "Committed", root: nil)
    review.presentation = AgentReviewPresentation()
    review.isOpen = true
    state.workspaces[review.id] = review
    var unpresented = AgentReviewWorkspace(id: "other", title: "Not committed", root: nil)
    unpresented.drafts = [.init(path: f.path(), role: .body)]
    state.workspaces[unpresented.id] = unpresented
    try store.save(state)
    XCTAssertEqual(try f.persisted().workspaces[review.id], review)
    XCTAssertEqual(try store.loadWorkspace(id: unpresented.id), unpresented)
    let retained = try f.database.rows()
    XCTAssertThrowsError(try store.load(profile: "another-profile", now: f.now))
    try f.database.execute("PRAGMA user_version = 999")
    f.reload()
    XCTAssertNotNil(f.controller.persistenceError)
    XCTAssertThrowsError(try f.controller.retryPersistence())
    XCTAssertEqual(try f.database.integer("PRAGMA user_version"), 999)
    XCTAssertEqual(try f.database.rows(), retained)
  }
}
