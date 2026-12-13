import Foundation
import XCTest

@testable import GalleyProof

final class AgentReviewProtocolTests: XCTestCase {
  func testV3TaggedOperationsMatchPiWireShape() throws {
    let operations = [
      #"{"action":"heartbeat","interactive":true,"cwd":"/tmp"}"#,
      #"{"action":"claim","title":"Docs"}"#,
      #"{"action":"claim","checkout":"/tmp/repo"}"#,
      #"{"action":"claim","workspaceID":"docs"}"#,
      #"{"action":"state"}"#,
      #"{"action":"reveal","workspaceID":"w"}"#,
      #"{"action":"stage","workspaceID":"w","epoch":"e","checkpoint":{"id":"linked","targetURL":"https://github.com/o/r/pull/42"}}"#,
      #"{"action":"stage","workspaceID":"w","epoch":"e","checkpoint":{"id":"c","comparison":{"scope":"branchAndLocal"},"drafts":[{"path":"/tmp/a.md","role":"body"}],"remove":["/tmp/b.md"],"detach":["/tmp/c.md"],"order":["/tmp/a.md"],"selected":"code","focus":false}}"#,
      #"{"action":"publish","workspaceID":"w","epoch":"e","checkpointID":"c"}"#,
      #"{"action":"acknowledge","workspaceID":"w","epoch":"e","changes":[{"id":"r","revision":"v"}]}"#,
      #"{"action":"written","path":"/tmp/a.md","revision":"hash"}"#,
      #"{"action":"receive"}"#,
      #"{"action":"receipt","batchID":"b"}"#,
      #"{"action":"close","workspaceID":"w","epoch":"e"}"#,
      #"{"action":"release","workspaceID":"w","epoch":"e"}"#,
      #"{"action":"disconnect"}"#,
    ]
    for json in operations {
      let data = Data(json.utf8)
      let value = try JSONDecoder().decode(ReviewControlOperation.self, from: data)
      XCTAssertEqual(
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? NSDictionary,
        try JSONSerialization.jsonObject(with: data) as? NSDictionary)
    }
    let request = try JSONDecoder().decode(
      ControlRequest.self,
      from: Data(
        #"{"command":"review","protocolVersion":3,"sessionID":"s","clientID":"c","requestID":"r","review":{"action":"state"}}"#
          .utf8))
    XCTAssertEqual(request.review, .state())
    // The Pi transport probes the response profile, not an envelope field.
    XCTAssertNil(request.profile)
    XCTAssertEqual(
      try JSONDecoder().decode(ReviewControlResult.self, from: Data("{}".utf8)),
      ReviewControlResult())
    XCTAssertThrowsError(
      try JSONDecoder().decode(
        ReviewControlOperation.self, from: Data(#"{"action":"invented"}"#.utf8)))
    XCTAssertThrowsError(
      try JSONDecoder().decode(
        ReviewControlOperation.self,
        from: Data(#"{"action":"receive","checkpointID":"unrelated"}"#.utf8)))
    XCTAssertThrowsError(
      try JSONDecoder().decode(
        ReviewControlOperation.self, from: Data(#"{"action":"receive","unknown":"field"}"#.utf8)))
    for invalid in [
      #"{"action":"reveal"}"#, #"{"action":"reveal","workspaceID":"w","checkout":"/tmp"}"#,
      #"{"action":"close"}"#, #"{"action":"close","epoch":"e"}"#,
      #"{"action":"close","workspaceID":"w"}"#,
      #"{"action":"close","workspaceID":"w","epoch":"e","focus":true}"#,
    ] {
      XCTAssertThrowsError(
        try JSONDecoder().decode(ReviewControlOperation.self, from: Data(invalid.utf8)))
    }
    let minimalChange = try JSONDecoder().decode(
      ReviewChange.self,
      from: Data(
        #"{"id":"note","revision":"v1","kind":"annotation","saved":true}"#.utf8))
    XCTAssertFalse(minimalChange.submitted)
    XCTAssertFalse(minimalChange.acknowledged)
    XCTAssertEqual(ReviewComparison(scope: .custom).selection, GitReviewSelection(scope: .custom))
    XCTAssertEqual(ControlEndpoint.protocolVersion, 3)
    // Production/preview saved sessions and the inexpensive file-tool envelope still decode.
    let fileTool = try JSONDecoder().decode(
      ControlRequest.self,
      from: Data(#"{"command":"checkDirty","path":"/tmp/a.md","protocolVersion":3}"#.utf8))
    XCTAssertNil(fileTool.review)
    let saved = try JSONDecoder().decode(
      ViewerSession.self, from: Data(#"{"windows":[],"frontmostFilePath":null}"#.utf8))
    XCTAssertEqual(saved.reviews, [])
  }

  @MainActor
  func testEncodedNativeStateAcceptedByActualPiParser() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    let workspace = try f.claim()
    try f.controller.observeFeedbackDraft(
      workspaceID: workspace.id, resourceID: "note", revision: "v1", kind: .annotation,
      text: "private")
    let batch = try f.controller.submitFeedback(
      workspaceID: workspace.id, expectedRecipient: "session",
      changes: [.init(id: "note", revision: "v1")], text: "Submitted with exact anchor")
    let response = ControlResponse(
      ok: true, running: true, tabs: [], closedPaths: [], error: nil,
      profile: "preview-tests",
      review: ReviewControlResult(workspaces: [try f.inspect(workspace.id)], batches: [batch]))
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    let parser = root.appendingPathComponent("PiExtension/protocol.ts")
    guard FileManager.default.fileExists(atPath: parser.path) else {
      throw XCTSkip("Cross-language parser source unavailable in this source snapshot.")
    }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = [
      "node", "--input-type=module", "-e",
      """
      import { readFileSync } from 'node:fs';
      import { parseReviewState, protocolVersion } from \(String(data: try JSONEncoder().encode(parser.absoluteString), encoding: .utf8)!);
      const response = JSON.parse(readFileSync(0, 'utf8'));
      if (response.protocolVersion !== protocolVersion || response.profile !== 'preview-tests') throw Error('envelope mismatch');
      process.stdout.write(JSON.stringify(parseReviewState(response.review)));
      """,
    ]
    let input = Pipe()
    let output = Pipe()
    process.standardInput = input
    process.standardOutput = output
    try process.run()
    try input.fileHandleForWriting.write(contentsOf: JSONEncoder().encode(response))
    try input.fileHandleForWriting.close()
    let result = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    XCTAssertEqual(process.terminationStatus, 0)
    XCTAssertEqual(
      try JSONDecoder().decode(ReviewControlResult.self, from: result), response.review)
  }

  @MainActor
  func testProfileProtocolAndIdentityChecksPrecedeMutation() throws {
    let f = try AgentReviewFixture()
    defer { f.remove() }
    for request in [
      ControlRequest(
        command: .review, sessionID: "s", protocolVersion: 2, clientID: "c", requestID: "r",
        review: .heartbeat(interactive: true, cwd: "/tmp")),
      ControlRequest(
        command: .review, sessionID: "s", protocolVersion: 3, clientID: "c", requestID: "r",
        profile: "default", review: .heartbeat(interactive: true, cwd: "/tmp")),
      ControlRequest(
        command: .review, sessionID: "", protocolVersion: 3, clientID: "c", requestID: "r",
        review: .heartbeat(interactive: true, cwd: "/tmp")),
    ] {
      XCTAssertThrowsError(try f.controller.perform(request))
    }
    XCTAssertTrue(f.controller.inspect().isEmpty)
    XCTAssertEqual(f.writes, 0)
    XCTAssertTrue(try f.persisted().requests.isEmpty)
  }
}
