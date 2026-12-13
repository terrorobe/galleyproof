import Foundation
import XCTest

@testable import GalleyProof

final class DocumentEditorTests: XCTestCase {
  func testTextareaEditingPreservesUniformLineEndingsAndRejectsMixedInput() {
    let crlf = Data("Title\r\n\r\nBody\r\n".utf8)
    XCTAssertEqual(DocumentEditor.source(for: crlf), "Title\n\nBody\n")
    XCTAssertEqual(
      DocumentEditor.data(for: "Title\n\nEdited\n", matching: crlf),
      Data("Title\r\n\r\nEdited\r\n".utf8))
    XCTAssertEqual(DocumentEditor.source(for: Data("One\rTwo\r".utf8)), "One\nTwo\n")
    XCTAssertNil(DocumentEditor.source(for: Data("One\r\nTwo\n".utf8)))
    XCTAssertNil(DocumentEditor.source(for: Data([0xff, 0xfe])))
  }

  func testExistingUTF8BOMRoundTripsWithoutAddingOneToPlainFiles() {
    let bom = Data([0xEF, 0xBB, 0xBF])
    let original = bom + Data("Title\r\nBody\r\n".utf8)
    XCTAssertEqual(DocumentEditor.source(for: original), "Title\nBody\n")
    XCTAssertEqual(DocumentEditor.data(for: "Title\nBody\n", matching: original), original)
    XCTAssertEqual(
      DocumentEditor.data(for: "Title\nRevised\n", matching: original),
      bom + Data("Title\r\nRevised\r\n".utf8))
    let plain = Data("Title\nBody\n".utf8)
    XCTAssertEqual(
      DocumentEditor.data(for: "Title\nRevised\n", matching: plain),
      Data("Title\nRevised\n".utf8))
  }

  func testSavePreservesPermissionsAndRejectsAStaleBaseline() throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("galley-editor-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let fileURL = directory.appendingPathComponent("draft.md")
    let baseline = Data("First\r\nSecond\r\n".utf8)
    try baseline.write(to: fileURL, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)

    let changed = Data("First\r\nRevised\r\n".utf8)
    try DocumentEditor.save(changed, to: fileURL, ifUnchangedFrom: baseline)
    XCTAssertEqual(try Data(contentsOf: fileURL), changed)
    let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
    XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)

    XCTAssertThrowsError(try DocumentEditor.save(baseline, to: fileURL, ifUnchangedFrom: baseline))
    {
      error in
      XCTAssertEqual(error as? DocumentEditError, .changed)
    }
    XCTAssertEqual(try Data(contentsOf: fileURL), changed)
  }
}
