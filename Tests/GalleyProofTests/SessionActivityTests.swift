import Foundation
import XCTest

@testable import GalleyProof

@MainActor
final class SessionActivityTests: XCTestCase {
  func testRegistrationRecoversMissingEdgesAndIdleIsTerminalWithinGeneration() throws {
    let f = try SessionActivityFixture()
    defer { f.close() }
    XCTAssertTrue(f.register(active: false, generation: 0).ok)
    f.tab.associate(withSessionID: "session", activityActive: false)

    XCTAssertTrue(f.register(active: true, generation: 1).ok)
    XCTAssertTrue(f.tab.isSessionActivityActive)
    try "Changed".write(to: f.file, atomically: true, encoding: .utf8)
    f.tab.forceRefresh()
    XCTAssertEqual(f.tab.versions.map(\.number), [1])
    _ = f.register(active: true, generation: 1)
    XCTAssertEqual(f.tab.versions.map(\.number), [1])

    // The edge was lost; the next repeated state report settles it exactly once.
    _ = f.register(active: false, generation: 1)
    _ = f.register(active: false, generation: 1)
    _ = f.register(active: true, generation: 1)
    _ = f.activity(.sessionActivityStart, generation: 1)
    XCTAssertFalse(f.tab.isSessionActivityActive)
    XCTAssertEqual(f.tab.versions.map(\.number), [1, 2])

    // An idle report can arrive before its start, including when an older run is active.
    _ = f.register(active: true, generation: 2)
    _ = f.activity(.sessionActivitySettled, generation: 3)
    _ = f.activity(.sessionActivityStart, generation: 3)
    _ = f.register(active: true, generation: 3)
    XCTAssertFalse(f.tab.isSessionActivityActive)
    _ = f.register(active: true, generation: 4)
    _ = f.register(active: false, generation: 3)
    _ = f.activity(.sessionActivitySettled, generation: 2)
    XCTAssertTrue(f.tab.isSessionActivityActive)
    XCTAssertEqual(f.workspace.registeredSessions["session"]?.activeGeneration, 4)
  }

  func testRegistrationValidatesPairedStateBeforeReplacingClient() throws {
    let f = try SessionActivityFixture()
    defer { f.close() }
    _ = f.register(active: true, generation: 1)
    for (active, generation) in [(true, nil), (nil, 2), (false, -1)] as [(Bool?, Int?)] {
      let result = f.workspace.handleControlRequest(
        ControlRequest(
          command: .sessionRegister, sessionID: "session", protocolVersion: 3,
          clientID: "replacement", activityGeneration: generation, activityActive: active))
      XCTAssertFalse(result.ok)
      XCTAssertEqual(f.workspace.registeredSessions["session"]?.clientID, "client")
      XCTAssertEqual(f.workspace.registeredSessions["session"]?.activeGeneration, 1)
    }
    let data = Data(
      #"{"command":"sessionRegister","sessionID":"s","clientID":"c","protocolVersion":3,"activityActive":false,"activityGeneration":2}"#
        .utf8)
    let decoded = try JSONDecoder().decode(ControlRequest.self, from: data)
    XCTAssertEqual(decoded.activityActive, false)
    XCTAssertEqual(decoded.activityGeneration, 2)
  }

  func testReplacedClientCannotStartSettleOrShutDownCurrentActivity() throws {
    let f = try SessionActivityFixture()
    defer { f.close() }
    _ = f.register(active: true, generation: 7)
    f.tab.associate(withSessionID: "session", activityActive: true)
    _ = f.register(client: "replacement", active: false, generation: 0)
    XCTAssertFalse(f.tab.isSessionActivityActive)
    XCTAssertTrue(f.tab.canBeginEditing)
    _ = f.register(client: "replacement", active: true, generation: 1)
    for command in [ControlCommand.sessionActivityStart, .sessionActivitySettled, .sessionShutdown]
    {
      _ = f.activity(command, generation: 9)
      XCTAssertTrue(f.tab.isSessionActivityActive)
      XCTAssertEqual(f.workspace.registeredSessions["session"]?.clientID, "replacement")
      XCTAssertEqual(f.workspace.registeredSessions["session"]?.activeGeneration, 1)
    }
  }

  func testDelayedRegistrationCannotReplaceAHealthyClientsState() throws {
    let f = try SessionActivityFixture()
    defer { f.close() }
    try f.heartbeat()
    _ = f.register(active: true, generation: 8)
    f.tab.associate(withSessionID: "session", activityActive: true)
    _ = try f.send(.disconnect)
    try f.heartbeat(client: "replacement")
    _ = f.register(client: "replacement", active: false, generation: 0)
    XCTAssertFalse(f.register(active: true, generation: 8).ok)
    XCTAssertEqual(f.workspace.registeredSessions["session"]?.clientID, "replacement")
    XCTAssertFalse(f.tab.isSessionActivityActive)
    _ = f.register(client: "replacement", active: true, generation: 1)
    XCTAssertFalse(f.register(active: false, generation: 9).ok)
    XCTAssertTrue(f.tab.isSessionActivityActive)
  }

  func testExpirySettlesWithoutAcknowledgingOrApplyingAndHealthyStateCanResume() throws {
    let f = try SessionActivityFixture()
    defer { f.close() }
    try f.heartbeat()
    let owner = try XCTUnwrap(try f.send(.claim(title: "Activity")).workspaces.first)
    try f.domain.observeDocument(
      workspaceID: owner.id, resourceID: "human", path: f.file.path,
      revision: "human-revision", saved: true)
    _ = try f.send(
      .stage(
        workspaceID: owner.id, epoch: owner.epoch!,
        checkpoint: ReviewCheckpoint(id: "pending", focus: false)))
    _ = f.register(active: true, generation: 1)
    f.tab.associate(withSessionID: "session", activityActive: true)
    f.tab.managedPresentation = true
    var humanEvents: [DocumentHumanEdit] = []
    f.tab.onHumanEdit = { humanEvents.append($0) }
    try "Captured but not presented".write(to: f.file, atomically: true, encoding: .utf8)
    f.tab.forceRefresh()
    f.reconcile()
    XCTAssertTrue(f.tab.isSessionActivityActive)

    f.now += AgentReviewController.leaseDuration + 1
    f.reconcile()
    f.reconcile()
    XCTAssertFalse(f.tab.isSessionActivityActive)
    XCTAssertNil(f.workspace.registeredSessions["session"]?.activeGeneration)
    XCTAssertTrue(f.tab.hasPendingPresentation)
    XCTAssertEqual(f.tab.versions.map(\.number), [1, 2])
    XCTAssertTrue(humanEvents.isEmpty)
    let state = try XCTUnwrap(f.domain.inspect().first)
    XCTAssertEqual(state.pendingCheckpointID, "pending")
    XCTAssertFalse(state.pendingReady)
    XCTAssertNil(state.displayedCheckpointID)
    XCTAssertEqual(state.changes.first?.revision, "human-revision")
    XCTAssertEqual(state.changes.first?.acknowledged, false)
    XCTAssertTrue(f.workspace.reviews.isEmpty)

    try f.heartbeat()
    _ = f.register(active: true, generation: 1)
    f.reconcile()
    XCTAssertTrue(f.tab.isSessionActivityActive)
    _ = f.register(active: false, generation: 1)
    _ = f.register(active: true, generation: 1)
    XCTAssertFalse(f.tab.isSessionActivityActive)
  }

  func testDisconnectedAndReplacedConnectionsSettleWithoutWaitingForExpiry() throws {
    let f = try SessionActivityFixture()
    defer { f.close() }
    try f.heartbeat()
    _ = f.register(active: true, generation: 1)
    f.tab.associate(withSessionID: "session", activityActive: true)
    _ = try f.send(.disconnect)
    f.reconcile()
    XCTAssertFalse(f.tab.isSessionActivityActive)

    // A different healthy client must not sustain this registration's old activity.
    try f.heartbeat(client: "replacement")
    _ = f.register(active: true, generation: 1)
    XCTAssertTrue(f.tab.isSessionActivityActive)
    f.reconcile()
    XCTAssertFalse(f.tab.isSessionActivityActive)
    _ = f.register(client: "replacement", active: true, generation: 1)
    f.reconcile()
    XCTAssertTrue(f.tab.isSessionActivityActive)
  }

  func testKnownIdleAssociationSettlesSameOrDifferentOwnerAndGroupsTakeoverRuns() throws {
    let f = try SessionActivityFixture()
    defer { f.close() }
    f.tab.associate(withSessionID: "previous", activityActive: true)
    try "Previous run".write(to: f.file, atomically: true, encoding: .utf8)
    f.tab.associate(withSessionID: "replacement", activityActive: true)
    XCTAssertEqual(f.tab.versions.map(\.number), [1, 2])
    XCTAssertTrue(f.tab.isSessionActivityActive)
    f.tab.associate(withSessionID: "replacement", activityActive: false)
    XCTAssertFalse(f.tab.isSessionActivityActive)
    XCTAssertTrue(f.tab.canBeginEditing)
    f.tab.beginSessionActivity()
    f.tab.associate(withSessionID: "idle", activityActive: false)
    XCTAssertFalse(f.tab.isSessionActivityActive)
    XCTAssertEqual(f.tab.associatedSessionID, "idle")
    XCTAssertEqual(f.tab.versions.map(\.number), [1, 2])
  }
}

@MainActor
private final class SessionActivityFixture {
  let root: URL
  let file: URL
  let workspace: WorkspaceController
  var now = Date()
  var tab: DocumentTab { workspace.controllers[0].tab }
  var domain: AgentReviewController { workspace.reviewBridge.controller }

  init() throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    file = root.appendingPathComponent("draft.md")
    try "Initial".write(to: file, atomically: true, encoding: .utf8)
    // The closure reads this fixture only after initialization.
    var clock: () -> Date = Date.init
    workspace = WorkspaceController(
      suppressWindowPresentation: true,
      reviewStore: ReviewMetadataStore(directory: root.appendingPathComponent("reviews")),
      agentStore: AgentReviewStore(fileURL: root.appendingPathComponent("state.sqlite")),
      reviewClock: { clock() })
    clock = { [weak self] in self?.now ?? Date() }
    _ = workspace.open(file, focus: false)
  }

  func close() {
    workspace.closeAllForShutdown()
    try? FileManager.default.removeItem(at: root)
  }

  func register(client: String = "client", active: Bool, generation: Int) -> ControlResponse {
    workspace.handleControlRequest(
      ControlRequest(
        command: .sessionRegister, sessionID: "session", protocolVersion: 3,
        clientID: client, activityGeneration: generation, activityActive: active))
  }

  func activity(_ command: ControlCommand, generation: Int) -> ControlResponse {
    workspace.handleControlRequest(
      ControlRequest(
        command: command, sessionID: "session", protocolVersion: 3,
        clientID: "client", activityGeneration: generation))
  }

  func send(_ operation: ReviewControlOperation, client: String = "client") throws
    -> ReviewControlResult
  {
    try domain.perform(
      ControlRequest(
        command: .review, sessionID: "session", protocolVersion: 3,
        clientID: client, requestID: UUID().uuidString, review: operation))
  }

  func heartbeat(client: String = "client") throws {
    _ = try send(.heartbeat(interactive: true, cwd: root.path), client: client)
  }

  func reconcile() { workspace.reconcileSessionActivity(using: domain) }
}
