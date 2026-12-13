import Darwin
import Foundation
import XCTest

@testable import GalleyProof

@MainActor
final class ControlTests: XCTestCase {
  func testWorkspaceListsAndSelectivelyClosesTabs() throws {
    let fixture = try ControlFixture(names: ["first.md", "second.md"])
    defer { fixture.remove() }
    let workspace = WorkspaceController(suppressWindowPresentation: true)
    defer { workspace.closeAll() }
    workspace.open(fixture.url("first.md"), focus: false)
    workspace.open(fixture.url("second.md"), focus: false)

    let listing = workspace.handleControlRequest(ControlRequest(command: .list, path: nil))
    XCTAssertEqual(
      listing.tabs,
      [
        ControlTab(
          index: 1,
          window: 1,
          path: fixture.url("first.md").path,
          selected: false,
          title: "first",
          contentAttached: true,
          versionCount: 1,
          working: false,
          dirty: false,
          editing: false
        ),
        ControlTab(
          index: 2,
          window: 1,
          path: fixture.url("second.md").path,
          selected: true,
          title: "second",
          contentAttached: true,
          versionCount: 1,
          working: false,
          dirty: false,
          editing: false
        ),
      ]
    )

    let closed = workspace.handleControlRequest(
      ControlRequest(command: .close, path: fixture.url("first.md").path)
    )
    XCTAssertTrue(closed.ok)
    XCTAssertEqual(closed.closedPaths, [fixture.url("first.md").path])
    XCTAssertEqual(closed.tabs.map(\.path), [fixture.url("second.md").path])
  }

  func testCompactPiResponsesPreserveExplicitAndLegacyInventory() async throws {
    let fixture = try ControlFixture(names: ["draft.md"])
    defer { fixture.remove() }
    let workspace = WorkspaceController(suppressWindowPresentation: true)
    defer { workspace.closeAll() }
    let document = workspace.open(fixture.url("draft.md"), focus: false)
    func decode(_ json: String) throws -> ControlRequest {
      try JSONDecoder().decode(ControlRequest.self, from: Data(json.utf8))
    }
    let legacy = workspace.handleControlRequest(
      try decode(#"{"command":"list","protocolVersion":3}"#))
    XCTAssertEqual(legacy.tabs.first?.dirty, false)
    XCTAssertEqual(legacy.tabs.first?.title, document.displayTitle)
    XCTAssertEqual(legacy.reviewBusy, false)
    let paths = workspace.handleControlRequest(
      try decode(#"{"command":"list","listDetail":"paths"}"#))
    XCTAssertEqual(paths.tabs.map(\.path), [document.fileURL.path])
    XCTAssertNil(paths.tabs.first?.versionCount)
    XCTAssertNil(paths.tabs.first?.dirty)
    XCTAssertNil(paths.reviews)
    XCTAssertNil(paths.reviewBusy)
    XCTAssertThrowsError(try decode(#"{"command":"list","listDetail":"typo"}"#))

    let probe = workspace.handleControlRequest(
      try decode(#"{"command":"list","listDetail":"probe"}"#))
    let check = await workspace.handleDirtyCheck(
      ControlRequest(
        command: .checkDirty, path: document.fileURL.path, protocolVersion: 3))
    XCTAssertEqual(check.dirty, false)
    for path in [nil, "", "draft.md", "/bad\0path"] as [String?] {
      let invalid = await workspace.handleDirtyCheck(
        ControlRequest(
          command: .checkDirty, path: path, protocolVersion: 3))
      XCTAssertFalse(invalid.ok)
      XCTAssertNil(invalid.dirty)
    }
    let registration = register(workspace, sessionID: "session", clientID: "client")
    let started = activity(
      workspace, command: .sessionActivityStart, sessionID: "session", clientID: "client",
      generation: 1)
    let settled = activity(
      workspace, command: .sessionActivitySettled, sessionID: "session", clientID: "client",
      generation: 1)
    for reply in [probe, check, registration, started, settled] {
      XCTAssertTrue(reply.ok, reply.error ?? "")
      XCTAssertTrue(reply.tabs.isEmpty)
      XCTAssertNil(reply.reviews)
      XCTAssertNil(reply.reviewBusy)
    }
  }

  func testOldViewerReviewInventoryDoesNotImplyIdleOnCLIReencoding() throws {
    // The staged CLI decodes the installed viewer's reply and re-encodes it for the installer.
    let data = Data(
      """
      {"protocolVersion":3,"ok":true,"running":true,"tabs":[],"closedPaths":[],
       "reviews":[{"root":"/checkout","drafts":[],"isOpen":true}]}
      """.utf8)
    let reply = try JSONDecoder().decode(ControlResponse.self, from: data)
    let json = try XCTUnwrap(
      JSONSerialization.jsonObject(with: JSONEncoder().encode(reply)) as? [String: Any])
    XCTAssertNil(json["reviewBusy"])
    XCTAssertEqual((json["reviews"] as? [[String: Any]])?.first?["root"] as? String, "/checkout")
  }

  func testForwardedOpenDoesNotSelectOrFocusAwayFromExistingTab() throws {
    let fixture = try ControlFixture(names: ["first.md", "second.md"])
    defer { fixture.remove() }
    let workspace = WorkspaceController(suppressWindowPresentation: true)
    defer { workspace.closeAll() }
    let first = workspace.open(fixture.url("first.md"), focus: false)
    let response = workspace.handleControlRequest(
      ControlRequest(command: .open, path: fixture.url("second.md").path))
    XCTAssertTrue(response.ok)
    XCTAssertEqual(workspace.controllers.count, 2)
    XCTAssertEqual(response.tabs.first(where: \.selected)?.path, first.fileURL.path)
    XCTAssertTrue(first.window?.tabGroup?.selectedWindow === first.window)
  }

  func testWorkspaceCloseAllClearsDocuments() throws {
    let fixture = try ControlFixture(names: ["first.md", "second.md"])
    defer { fixture.remove() }
    let workspace = WorkspaceController(suppressWindowPresentation: true)
    workspace.open(fixture.url("first.md"), focus: false)
    workspace.open(fixture.url("second.md"), focus: false)

    let response = workspace.handleControlRequest(ControlRequest(command: .closeAll, path: nil))

    XCTAssertTrue(response.ok)
    XCTAssertEqual(response.closedPaths.count, 2)
    XCTAssertTrue(workspace.isEmpty)
  }

  func testSessionControlGroupsDocumentChangesAtSettlement() async throws {
    let fixture = try ControlFixture(names: ["session.md"])
    defer { fixture.remove() }
    let workspace = WorkspaceController(
      suppressWindowPresentation: true,
      reviewStore: ReviewMetadataStore(directory: fixture.url("review-metadata")))
    defer { workspace.closeAll() }
    let sessionID = "pi-session"
    let clientID = "client-1"

    XCTAssertTrue(register(workspace, sessionID: sessionID, clientID: clientID).ok)
    let tab = workspace.open(fixture.url("session.md"), focus: false).tab
    try await attributeWrite(workspace, tab: tab, sessionID: sessionID, clientID: clientID)
    XCTAssertTrue(
      activity(
        workspace,
        command: .sessionActivityStart,
        sessionID: sessionID,
        clientID: clientID,
        generation: 1
      ).ok
    )
    try "First settled revision".write(
      to: fixture.url("session.md"), atomically: true, encoding: .utf8)
    tab.forceRefresh()
    XCTAssertEqual(tab.associatedSessionID, sessionID)
    XCTAssertEqual(tab.selectedDiffDescription, "Version 1 → Working")
    let workingListing = workspace.handleControlRequest(ControlRequest(command: .list))
    XCTAssertEqual(workingListing.tabs.first?.sessionID, sessionID)
    XCTAssertEqual(workingListing.tabs.first?.versionCount, 1)
    XCTAssertEqual(workingListing.tabs.first?.working, true)

    XCTAssertTrue(
      activity(
        workspace,
        command: .sessionActivitySettled,
        sessionID: sessionID,
        clientID: clientID,
        generation: 1
      ).ok
    )
    XCTAssertEqual(tab.selectedDiffDescription, "Version 1 → 2")

    _ = activity(
      workspace,
      command: .sessionActivityStart,
      sessionID: sessionID,
      clientID: clientID,
      generation: 2
    )
    try "Settled revision".write(
      to: fixture.url("session.md"), atomically: true, encoding: .utf8)
    tab.forceRefresh()
    XCTAssertEqual(tab.selectedDiffDescription, "Version 2 → Working")
    _ = activity(
      workspace,
      command: .sessionActivitySettled,
      sessionID: sessionID,
      clientID: clientID,
      generation: 2
    )
    XCTAssertEqual(tab.versions.map(\.number), [1, 2, 3])
    XCTAssertEqual(tab.selectedDiffDescription, "Version 2 → 3")
  }

  func testActivityIgnoresDuplicateAndStaleLifecycleEvents() async throws {
    let fixture = try ControlFixture(names: ["session.md"])
    defer { fixture.remove() }
    let workspace = WorkspaceController(
      suppressWindowPresentation: true,
      reviewStore: ReviewMetadataStore(directory: fixture.url("review-metadata")))
    defer { workspace.closeAll() }
    let sessionID = "pi-session"
    let clientID = "client-1"
    XCTAssertTrue(register(workspace, sessionID: sessionID, clientID: clientID).ok)
    let tab = workspace.open(fixture.url("session.md"), focus: false).tab
    try await attributeWrite(workspace, tab: tab, sessionID: sessionID, clientID: clientID)
    _ = activity(
      workspace,
      command: .sessionActivityStart,
      sessionID: sessionID,
      clientID: clientID,
      generation: 1
    )
    _ = activity(
      workspace, command: .sessionActivityStart, sessionID: sessionID,
      clientID: clientID, generation: 1)
    XCTAssertEqual(workspace.controllers.count, 1)
    XCTAssertEqual(tab.versions.map(\.number), [1])

    _ = activity(
      workspace,
      command: .sessionActivitySettled,
      sessionID: sessionID,
      clientID: clientID,
      generation: 1
    )
    _ = activity(
      workspace,
      command: .sessionActivityStart,
      sessionID: sessionID,
      clientID: clientID,
      generation: 2
    )
    _ = activity(
      workspace,
      command: .sessionActivitySettled,
      sessionID: sessionID,
      clientID: clientID,
      generation: 1
    )
    XCTAssertTrue(tab.isSessionActivityActive)

    _ = workspace.handleControlRequest(
      ControlRequest(
        command: .sessionShutdown,
        sessionID: sessionID,
        protocolVersion: ControlEndpoint.protocolVersion,
        clientID: "stale-client",
        activityGeneration: 1
      ))
    XCTAssertTrue(tab.isSessionActivityActive)

    _ = activity(
      workspace,
      command: .sessionActivitySettled,
      sessionID: sessionID,
      clientID: clientID,
      generation: 2
    )
    XCTAssertFalse(tab.isSessionActivityActive)
    XCTAssertEqual(tab.versions.map(\.number), [1])
  }

  func testSessionRegistrationRequiresCurrentProtocol() {
    let workspace = WorkspaceController(suppressWindowPresentation: true)
    let response = workspace.handleControlRequest(
      ControlRequest(
        command: .sessionRegister,
        sessionID: "session",
        protocolVersion: ControlEndpoint.protocolVersion - 1,
        clientID: "client"
      ))
    XCTAssertFalse(response.ok)
    XCTAssertEqual(response.protocolVersion, ControlEndpoint.protocolVersion)
  }

  private func attributeWrite(
    _ workspace: WorkspaceController, tab: DocumentTab,
    sessionID: String, clientID: String
  ) async throws {
    for operation in [
      ReviewControlOperation.heartbeat(
        interactive: true, cwd: tab.fileURL.deletingLastPathComponent().path),
      .receive,
      .written(path: tab.fileURL.path, revision: try XCTUnwrap(tab.currentSavedRevision)),
    ] {
      let response = await workspace.reviewBridge.handle(
        ControlRequest(
          command: .review,
          sessionID: sessionID, protocolVersion: ControlEndpoint.protocolVersion,
          clientID: clientID,
          requestID: UUID().uuidString, review: operation))
      XCTAssertTrue(response.ok, response.error ?? "")
      XCTAssertNotNil(response.review)
      XCTAssertTrue(response.tabs.isEmpty)
      XCTAssertNil(response.reviews)
    }
  }

  private func register(
    _ workspace: WorkspaceController,
    sessionID: String,
    clientID: String
  ) -> ControlResponse {
    workspace.handleControlRequest(
      ControlRequest(
        command: .sessionRegister,
        sessionID: sessionID,
        protocolVersion: ControlEndpoint.protocolVersion,
        clientID: clientID
      ))
  }

  private func activity(
    _ workspace: WorkspaceController,
    command: ControlCommand,
    sessionID: String,
    clientID: String,
    generation: Int
  ) -> ControlResponse {
    workspace.handleControlRequest(
      ControlRequest(
        command: command,
        sessionID: sessionID,
        protocolVersion: ControlEndpoint.protocolVersion,
        clientID: clientID,
        activityGeneration: generation
      ))
  }

  func testSecondViewerCannotReplaceLiveSocketOrOwnerState() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("galley-\(UUID().uuidString.prefix(8))", isDirectory: true)
    let socketURL = directory.appendingPathComponent("control.sock")
    let firstLock = try XCTUnwrap(
      ViewerInstanceLock.acquire(
        at: directory.appendingPathComponent("instance.lock")))
    XCTAssertNil(
      try ViewerInstanceLock.acquire(
        at: directory.appendingPathComponent("instance.lock")))
    let first = ControlServer(socketURL: socketURL, instanceLock: firstLock) { _ in
      ControlResponse(ok: true, running: true, tabs: [], closedPaths: [], error: nil)
    }
    try await first.start()
    let second = ControlServer(socketURL: socketURL) { _ in
      ControlResponse(ok: true, running: true, tabs: [], closedPaths: [], error: nil)
    }
    do {
      try await second.start()
      XCTFail("Second server displaced first")
    } catch ControlSocketError.alreadyRunning {
      // The first server still owns the socket.
    }
    let response = try await Task.detached {
      try ControlClient(socketURL: socketURL).send(ControlRequest(command: .list))
    }.value
    XCTAssertEqual(response?.running, true)
    await first.stop()
    try? FileManager.default.removeItem(at: directory)
  }

  func testStoppingViewerDoesNotRemoveAReplacementSocketPath() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("galley-\(UUID().uuidString.prefix(8))", isDirectory: true)
    let socketURL = directory.appendingPathComponent("control.sock")
    let server = ControlServer(socketURL: socketURL) { _ in
      ControlResponse(ok: true, running: true, tabs: [], closedPaths: [], error: nil)
    }
    try await server.start()
    XCTAssertEqual(unlink(socketURL.path), 0)
    try Data("replacement".utf8).write(to: socketURL)
    await server.stop()
    XCTAssertEqual(try String(contentsOf: socketURL, encoding: .utf8), "replacement")
    try FileManager.default.removeItem(at: directory)
  }

  func testUnixSocketAwaitsDirtyCheckResponse() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("galley-dirty-socket-\(UUID().uuidString.prefix(8))", isDirectory: true)
    let socketURL = directory.appendingPathComponent("control.sock")
    let server = ControlServer(socketURL: socketURL) { request in
      try? await Task.sleep(for: .milliseconds(20))
      return ControlResponse(
        ok: true, running: true, tabs: [], closedPaths: [], error: nil,
        dirty: request.command == .checkDirty
      )
    }
    try await server.start()
    defer { try? FileManager.default.removeItem(at: directory) }
    let response = try await Task.detached {
      try ControlClient(socketURL: socketURL).send(
        ControlRequest(
          command: .checkDirty, path: "/tmp/draft.md",
          protocolVersion: ControlEndpoint.protocolVersion
        ))
    }.value
    XCTAssertEqual(response?.dirty, true)
    await server.stop()
  }

  func testUnixSocketReturnsRunningState() async throws {
    let fixture = try ControlFixture(names: ["socket.md"])
    defer { fixture.remove() }
    let socketURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("galley-\(UUID().uuidString.prefix(8))", isDirectory: true)
      .appendingPathComponent("control.sock")
    let expectedTab = ControlTab(
      index: 1,
      window: 1,
      path: fixture.url("socket.md").path,
      selected: true
    )
    let server = ControlServer(socketURL: socketURL) { _ in
      ControlResponse(
        ok: true,
        running: true,
        tabs: [expectedTab],
        closedPaths: [],
        error: nil
      )
    }
    try await server.start()

    let response: ControlResponse?
    do {
      response = try await Task.detached {
        try ControlClient(socketURL: socketURL).send(ControlRequest(command: .list, path: nil))
      }.value
    } catch {
      await server.stop()
      XCTFail("Control client failed with \(type(of: error)): \(String(reflecting: error))")
      return
    }

    XCTAssertNil(response?.error, String(describing: response))
    XCTAssertEqual(response?.protocolVersion, ControlEndpoint.protocolVersion)
    XCTAssertEqual(response?.tabs.map(\.path), [fixture.url("socket.md").path])
    XCTAssertEqual(response?.running, true)
    let attributes = try FileManager.default.attributesOfItem(atPath: socketURL.path)
    let permissions = try XCTUnwrap(attributes[.posixPermissions] as? NSNumber)
    XCTAssertEqual(permissions.intValue & 0o777, 0o600)
    await server.stop()
    try FileManager.default.removeItem(at: socketURL.deletingLastPathComponent())
  }
}

private struct ControlFixture: Sendable {
  let root: URL
  let names: [String]

  init(names: [String]) throws {
    self.names = names
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("galley-control-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    for name in names {
      try "# \(name)".write(
        to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }
  }

  func url(_ name: String) -> URL {
    root.appendingPathComponent(name).canonicalFileURL
  }

  func remove() {
    try? FileManager.default.removeItem(at: root)
  }
}
