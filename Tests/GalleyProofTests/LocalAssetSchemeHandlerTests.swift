import Foundation
import XCTest

@testable import GalleyProof

@MainActor
final class LocalAssetSchemeHandlerTests: XCTestCase {
  func testResolvesAFileBelowTheDocumentDirectory() throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let nested = root.appendingPathComponent("images", isDirectory: true)
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
    let image = nested.appendingPathComponent("example image.png")
    try Data([0, 1, 2]).write(to: image)
    let handler = LocalAssetSchemeHandler(rootDirectory: root, shell: "")
    let request = try XCTUnwrap(URL(string: "galley://document/images/example%20image.png"))

    XCTAssertEqual(try handler.resolve(request), image.canonicalFileURL)
  }

  func testRejectsEncodedParentTraversal() throws {
    let parent = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: parent) }
    let root = parent.appendingPathComponent("draft", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let secret = parent.appendingPathComponent("secret.png")
    try Data([0, 1, 2]).write(to: secret)
    let handler = LocalAssetSchemeHandler(rootDirectory: root, shell: "")
    let request = try XCTUnwrap(URL(string: "galley://document/%2E%2E/secret.png"))

    XCTAssertThrowsError(try handler.resolve(request))
  }

  func testRejectsExecutableAndTextAssets() throws {
    let root = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let html = root.appendingPathComponent("payload.html")
    try "<script>unsafe()</script>".write(to: html, atomically: true, encoding: .utf8)
    let handler = LocalAssetSchemeHandler(rootDirectory: root, shell: "")
    let request = try XCTUnwrap(URL(string: "galley://document/payload.html"))

    XCTAssertThrowsError(try handler.resolve(request))
  }

  func testRejectsASymlinkOutsideTheDocumentDirectory() throws {
    let parent = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: parent) }
    let root = parent.appendingPathComponent("draft", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let secret = parent.appendingPathComponent("secret.png")
    try Data([0, 1, 2]).write(to: secret)
    let link = root.appendingPathComponent("linked.png")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: secret)
    let handler = LocalAssetSchemeHandler(rootDirectory: root, shell: "")
    let request = try XCTUnwrap(URL(string: "galley://document/linked.png"))

    XCTAssertThrowsError(try handler.resolve(request))
  }

  private func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("galley-assets-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }
}
