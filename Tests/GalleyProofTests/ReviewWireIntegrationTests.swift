import CryptoKit
import Foundation
import XCTest

@testable import GalleyProof

@MainActor
final class ReviewWireIntegrationTests: XCTestCase {
  func testTypeScriptTransportAgainstNativeServerWithoutPresentingWindows() async throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    let directory = URL(
      fileURLWithPath: "/tmp/galley-wire-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let draft = directory.appendingPathComponent("issue.md")
    try "Issue title\n\nDraft body".write(to: draft, atomically: true, encoding: .utf8)
    let workspace = WorkspaceController(
      suppressWindowPresentation: true,
      reviewStore: ReviewMetadataStore(directory: directory.appendingPathComponent("reviews")))
    defer { workspace.closeAllForShutdown() }
    let socket = directory.appendingPathComponent("control.sock")
    let server = ControlServer(socketURL: socket) { request in
      if request.command == .review { return await workspace.reviewBridge.handle(request) }
      return workspace.controlResponse()
    }
    try await server.start()
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = [
      "node", "--no-warnings", "--experimental-strip-types",
      root.appendingPathComponent("scripts/test-native-review-bridge.mjs").path,
      socket.path, draft.path, directory.path,
    ]
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    try process.run()
    defer { if process.isRunning { process.terminate() } }
    let finished = Task.detached { () -> (Int32, String) in
      let data = output.fileHandleForReading.readDataToEndOfFile()
      process.waitUntilExit()
      return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
    var submittedDocument = false
    var submittedQuestion = false
    for _ in 0..<600 {
      await workspace.reviewBridge.processReadyReviews()
      if !submittedQuestion, let review = workspace.orderedReviews.first,
        review.presentationModel.connection?.displayedCheckpointID == "wire-first"
      {
        let controller = workspace.reviewBridge.controller
        if !submittedDocument {
          let revision = SHA256.hash(data: try Data(contentsOf: draft))
            .map { String(format: "%02x", $0) }.joined()
          let document = ReviewChangeReference(id: "document", revision: revision)
          try controller.observeDocument(
            workspaceID: review.id, resourceID: document.id, path: draft.path, revision: revision,
            saved: true)
          try controller.submitFeedback(
            workspaceID: review.id,
            expectedRecipient: try XCTUnwrap(review.presentationModel.recipient),
            changes: [document], text: "Read the saved draft")
          submittedDocument = true
        } else if controller.submittedBatches(workspaceID: review.id).isEmpty {
          // Queue the later question only after the receipted document batch was pruned.
          review.presentationModel.draft.text = "Human question from the native fixture"
          review.presentationModel.draft.kind = "question"
          review.presentationModel.submit()
          submittedQuestion = true
        }
      }
      if !process.isRunning { break }
      try await Task.sleep(for: .milliseconds(25))
    }
    if process.isRunning { process.terminate() }
    let result = await finished.value
    await server.stop()
    XCTAssertEqual(result.0, 0, result.1)
    XCTAssertTrue(result.1.contains("native review wire OK"), result.1)
    XCTAssertTrue(submittedQuestion)
    let review = try XCTUnwrap(workspace.orderedReviews.first)
    XCTAssertEqual(review.workspaceTitle, "Wire acknowledged")
    XCTAssertFalse(review.window?.isKeyWindow == true)
    XCTAssertEqual(review.window?.alphaValue, 0)
    XCTAssertTrue(review.window?.ignoresMouseEvents == true)
  }
}
