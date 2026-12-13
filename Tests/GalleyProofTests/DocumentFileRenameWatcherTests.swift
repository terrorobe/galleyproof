import Combine
import CryptoKit
import Foundation
import XCTest

@testable import GalleyProof

@MainActor
final class DocumentFileRenameWatcherTests: XCTestCase {
  func testUnobservedReplacementRenameKeepsEditorAndHistoryAtOriginalPath() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent(
        "galley-atomic-rename-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let oldURL = root.appendingPathComponent("owner--repo--issue-new-test--body.md")
    let newURL = root.appendingPathComponent("owner--repo--issue-42--body.md")
    try "Title\n\nInitial\n".write(to: oldURL, atomically: true, encoding: .utf8)
    let history = DocumentHistoryStore(directoryURL: root.appendingPathComponent("History"))
    let tab = DocumentTab(fileURL: oldURL, historyStore: history)
    defer { tab.prepareForClose() }
    var moves: [URL] = []
    tab.onMoveDocument = { _, destination in moves.append(destination) }
    try await waitForJavaScript(tab.webView, "typeof window.renderSource === 'function'")
    tab.setDisplayMode(.edit)
    try await waitForJavaScript(tab.webView, "!document.getElementById('raw-source').readOnly")
    _ = try await tab.webView.evaluateJavaScript(
      "document.getElementById('raw-source').value = 'Unreported private text'")

    // Without yielding to the watcher, replace its inode and move the replacement. Its name,
    // timestamp, and even byte-identical saved content aren't evidence of a move.
    let saved = try Data(contentsOf: oldURL)
    try saved.write(to: oldURL, options: .atomic)
    try FileManager.default.moveItem(at: oldURL, to: newURL)
    try await waitUntil { tab.readError?.contains("open its new path manually") == true }
    tab.retryFileMove()
    XCTAssertTrue(moves.isEmpty)
    XCTAssertEqual(tab.fileURL, oldURL.canonicalFileURL)
    XCTAssertEqual(history.load(for: oldURL)?.map(\.data), [saved])
    XCTAssertNil(history.load(for: newURL))
    let dirty = try await tab.liveDirtyState()
    XCTAssertTrue(dirty)
    XCTAssertTrue(tab.hasUnsavedEdits)
    let didSave = await tab.saveEdits()
    XCTAssertFalse(didSave)
    XCTAssertEqual(try Data(contentsOf: newURL), saved)
    try await waitForJavaScript(
      tab.webView, "document.getElementById('raw-source').value === 'Unreported private text'")

    // Once the original path returns and is watched, an observable rename can be followed.
    try saved.write(to: oldURL)
    try await waitUntil { tab.readError == nil }
    let observed = root.appendingPathComponent("observed.md")
    try FileManager.default.moveItem(at: oldURL, to: observed)
    try await waitUntil { tab.fileURL == observed.canonicalFileURL && !tab.isTransitioning }
    XCTAssertEqual(moves, [observed.canonicalFileURL])
    XCTAssertTrue(tab.editConflict)
    XCTAssertNil(history.load(for: newURL))
  }

  func testDestinationReplacedDuringMoveCheckCannotInheritTheTab() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let old = root.appendingPathComponent("owner--repo--issue-new-draft--body.md")
    let numbered = root.appendingPathComponent("owner--repo--issue-42--body.md")
    try Data("Original".utf8).write(to: old)
    let tab = DocumentTab(fileURL: old)
    defer { tab.prepareForClose() }
    var checked = false
    tab.canMoveDocument = { destination in
      checked = true
      // F_GETPATH identified a move, but its path no longer names that descriptor.
      do { try Data("Unrelated".utf8).write(to: destination, options: .atomic) } catch {
        XCTFail("\(error)")
      }
      return true
    }
    try FileManager.default.moveItem(at: old, to: numbered)
    try await waitUntil { checked && tab.readError != nil }
    XCTAssertEqual(tab.fileURL, old.canonicalFileURL)
    XCTAssertEqual(try Data(contentsOf: numbered), Data("Unrelated".utf8))
  }

  func testDocumentTabRetriesFailedHistoryMigrationAfterRename() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent(
        "galley-rename-history-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let oldURL = root.appendingPathComponent("owner--repo--issue-new-test--body.md")
    let newURL = root.appendingPathComponent("owner--repo--issue-42--body.md")
    let historyDirectory = root.appendingPathComponent("History", isDirectory: true)
    try "Title\n\nBody\n".write(to: oldURL, atomically: true, encoding: .utf8)
    let historyStore = DocumentHistoryStore(directoryURL: historyDirectory)
    let tab = DocumentTab(fileURL: oldURL, historyStore: historyStore)
    defer { tab.prepareForClose() }
    let digest = SHA256.hash(data: Data(newURL.canonicalFileURL.path.utf8))
      .map { String(format: "%02x", $0) }
      .joined()
    let conflict = historyDirectory.appendingPathComponent("\(digest).plist", isDirectory: true)
    try FileManager.default.createDirectory(at: conflict, withIntermediateDirectories: false)

    try FileManager.default.moveItem(at: oldURL, to: newURL)
    try await waitUntil {
      tab.fileURL == newURL.canonicalFileURL && tab.historyMigrationWarning != nil
    }
    tab.prepareForClose()
    let restoredStore = DocumentHistoryStore(directoryURL: historyDirectory)
    try FileManager.default.removeItem(at: conflict)
    restoredStore.retryPendingMoves()

    XCTAssertNil(restoredStore.load(for: oldURL))
    XCTAssertEqual(try XCTUnwrap(restoredStore.load(for: newURL)).map(\.number), [1])
  }

  func testDocumentTabFollowsSameDirectoryRenameAndMovesHistory() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("galley-rename-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let oldURL = root.appendingPathComponent("owner--repo--issue-new-test--body.md")
    let newURL = root.appendingPathComponent("owner--repo--issue-42--body.md")
    try "Title\n\nBody\n".write(to: oldURL, atomically: true, encoding: .utf8)
    let historyStore = DocumentHistoryStore(
      directoryURL: root.appendingPathComponent("History", isDirectory: true))
    let tab = DocumentTab(fileURL: oldURL, historyStore: historyStore)
    defer { tab.prepareForClose() }
    var observedMove: (URL, URL)?
    tab.onMoveDocument = { observedMove = ($0, $1) }
    var publishedPaths: [String] = []
    let observation = tab.$fileURL.dropFirst().sink { publishedPaths.append($0.path) }
    defer { observation.cancel() }

    try FileManager.default.moveItem(at: oldURL, to: newURL)

    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(3))
    while tab.fileURL != newURL.canonicalFileURL, clock.now < deadline {
      try await Task.sleep(for: .milliseconds(20))
    }

    XCTAssertEqual(tab.fileURL, newURL.canonicalFileURL)
    XCTAssertEqual(observedMove?.0, oldURL.canonicalFileURL)
    XCTAssertEqual(observedMove?.1, newURL.canonicalFileURL)
    XCTAssertEqual(publishedPaths, [newURL.canonicalFileURL.path])
    XCTAssertNil(historyStore.load(for: oldURL))
    XCTAssertEqual(try XCTUnwrap(historyStore.load(for: newURL)).map(\.number), [1])
  }

  private func waitUntil(
    timeout: Duration = .seconds(3),
    condition: @escaping @MainActor () -> Bool
  ) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while clock.now < deadline {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTFail("Timed out waiting for file watcher")
  }
}
