import Foundation
import SwiftUI
import XCTest

@testable import GalleyProof

@MainActor
final class DocumentHistoryPersistenceTests: XCTestCase {
  func testFailedHistorySaveRetriesCurrentVersionsWithoutChangingFileOrHumanState() throws {
    let f = try HistoryPersistenceFixture()
    defer { f.close() }
    f.failHistory = true
    var human: [DocumentHumanEdit] = []
    f.tab.onHumanEdit = { human.append($0) }
    try f.write("Second")
    try f.write("Third")
    XCTAssertNotNil(f.tab.historyPersistenceWarning)
    XCTAssertNil(f.tab.historyMigrationWarning)
    XCTAssertEqual(f.store.load(for: f.file)?.map(\.number), [1])
    XCTAssertEqual(f.tab.versions.map(\.number), [1, 2, 3])
    f.tab.retryHistoryPersistence()
    XCTAssertNotNil(f.tab.historyPersistenceWarning)
    f.failHistory = false
    f.tab.retryHistoryPersistence()
    f.tab.retryHistoryPersistence()
    XCTAssertNil(f.tab.historyPersistenceWarning)
    XCTAssertEqual(f.store.load(for: f.file)?.map(\.number), [1, 2, 3])
    XCTAssertEqual(try String(contentsOf: f.file, encoding: .utf8), "Third")
    XCTAssertFalse(f.tab.hasUnsavedEdits)
    XCTAssertNil(f.tab.editError)
    XCTAssertTrue(human.isEmpty)
  }

  func testBackgroundRetrySavesHistoryWithoutAnotherContentChange() async throws {
    let f = try HistoryPersistenceFixture()
    defer { f.close() }
    f.failHistory = true
    try f.write("Second")
    XCTAssertNotNil(f.tab.historyPersistenceWarning)
    f.failHistory = false
    try await waitUntil { f.tab.historyPersistenceWarning == nil }
    XCTAssertEqual(f.store.load(for: f.file)?.map(\.number), [1, 2])
    XCTAssertEqual(f.tab.versions.map(\.number), [1, 2])
  }

  func testPersistentFailureBacksOffAndExplicitRetrySavesAccumulatedVersions() async throws {
    let f = try HistoryPersistenceFixture()
    defer { f.close() }
    f.failHistory = true
    try f.write("Failed save")
    let attempts = f.failedWrites
    XCTAssertGreaterThan(attempts, 0)
    try f.write("Accumulated version")
    XCTAssertEqual(f.failedWrites, attempts)
    try await waitUntil { f.failedWrites > attempts }
    let afterRetry = f.failedWrites
    try await Task.sleep(for: .milliseconds(700))
    XCTAssertEqual(f.failedWrites, afterRetry)
    f.failHistory = false
    f.tab.retryHistoryPersistence()
    XCTAssertNil(f.tab.historyPersistenceWarning)
    XCTAssertEqual(f.store.load(for: f.file)?.map(\.data), f.tab.versions.map(\.data))
  }

  func testFailedMoveRetriesWithoutAnotherDocumentEvent() async throws {
    let f = try HistoryPersistenceFixture()
    defer { f.close() }
    let moved = f.root.appendingPathComponent("renamed.md")
    f.failJournal = true
    try FileManager.default.moveItem(at: f.file, to: moved)
    try await waitUntil { f.tab.historyMigrationWarning != nil }
    let attempts = f.failedWrites
    try await waitUntil { f.failedWrites > attempts }
    let afterRetry = f.failedWrites
    try await Task.sleep(for: .milliseconds(700))
    XCTAssertEqual(f.failedWrites, afterRetry)
    f.failJournal = false
    try await waitUntil { f.tab.historyMigrationWarning == nil }
    XCTAssertNil(f.store.load(for: f.file))
    XCTAssertEqual(f.store.load(for: moved)?.map(\.data), f.tab.versions.map(\.data))
  }

  func testMoveJournalRecoveryPersistsVersionsCapturedWhileWritesWereGated() async throws {
    let f = try HistoryPersistenceFixture()
    defer { f.close() }
    let moved = f.root.appendingPathComponent("renamed.md")
    f.failJournal = true
    try FileManager.default.moveItem(at: f.file, to: moved)
    try await waitUntil { f.tab.fileURL == moved.canonicalFileURL }
    XCTAssertNotNil(f.tab.historyMigrationWarning)
    try f.write("Second", to: moved)
    try f.write("Third", to: moved)
    XCTAssertNotNil(f.tab.historyPersistenceWarning)
    XCTAssertEqual(f.tab.versions.map(\.number), [1, 2, 3])
    XCTAssertNil(f.store.load(for: moved))

    f.failJournal = false
    f.tab.retryHistoryPersistence()
    XCTAssertNil(f.tab.historyMigrationWarning)
    XCTAssertNil(f.tab.historyPersistenceWarning)
    XCTAssertNil(f.store.load(for: f.file))
    let restarted = DocumentHistoryStore(directoryURL: f.historyDirectory)
    restarted.retryPendingMoves()
    XCTAssertEqual(restarted.load(for: moved)?.map(\.number), [1, 2, 3])
    XCTAssertEqual(restarted.load(for: moved)?.last?.data, Data("Third".utf8))
    XCTAssertEqual(try String(contentsOf: moved, encoding: .utf8), "Third")
  }

  func testCurrentFileSaveSucceedsWhenHistoryPersistenceFails() async throws {
    let f = try HistoryPersistenceFixture()
    defer { f.close() }
    try await waitForJavaScript(f.tab, "typeof window.renderSource === 'function'")
    f.tab.setDisplayMode(.edit)
    try await waitForJavaScript(f.tab, "!document.getElementById('raw-source').readOnly")
    _ = try await f.tab.webView.evaluateJavaScript(
      "document.getElementById('raw-source').value = 'Human saved content'; true")
    _ = try await f.tab.liveDirtyState()
    XCTAssertTrue(f.tab.hasUnsavedEdits)
    f.failHistory = true
    let saved = await f.tab.saveEdits()
    XCTAssertTrue(saved)
    XCTAssertFalse(f.tab.hasUnsavedEdits)
    XCTAssertNil(f.tab.editError)
    XCTAssertNotNil(f.tab.historyPersistenceWarning)
    XCTAssertEqual(try String(contentsOf: f.file, encoding: .utf8), "Human saved content")
    XCTAssertEqual(f.store.load(for: f.file)?.map(\.number), [1])
    f.failHistory = false
    f.tab.retryHistoryPersistence()
    XCTAssertNil(f.tab.historyPersistenceWarning)
    XCTAssertEqual(f.store.load(for: f.file)?.last?.data, Data("Human saved content".utf8))
  }

  func testHistoryWarningAndRetryLeaveHostedEditorAndFileUntouched() async throws {
    let f = try HistoryPersistenceFixture()
    defer { f.close() }
    let host = NSHostingView(rootView: DocumentView(tab: f.tab))
    host.frame = CGRect(x: 0, y: 0, width: 620, height: 700)
    host.layoutSubtreeIfNeeded()
    try await waitForJavaScript(f.tab, "typeof window.renderSource === 'function'")
    f.tab.setDisplayMode(.edit)
    try await waitForJavaScript(f.tab, "!document.getElementById('raw-source').readOnly")
    _ = try await f.tab.webView.evaluateJavaScript(
      "window.keptEditor = document.getElementById('raw-source'); window.keptEditor.value = 'Private buffer'; true"
    )
    _ = try await f.tab.liveDirtyState()
    f.failHistory = true
    try f.write("New saved content")
    XCTAssertNotNil(f.tab.historyPersistenceWarning)
    XCTAssertTrue(f.tab.editConflict)
    host.layoutSubtreeIfNeeded()
    XCTAssertNil(host.window)
    XCTAssertNotNil(f.tab.findContainer.superview)
    f.failHistory = false
    f.tab.retryHistoryPersistence()
    host.layoutSubtreeIfNeeded()
    XCTAssertNil(f.tab.historyPersistenceWarning)
    XCTAssertTrue(f.tab.hasUnsavedEdits)
    XCTAssertTrue(f.tab.editConflict)
    XCTAssertEqual(try String(contentsOf: f.file, encoding: .utf8), "New saved content")
    try await waitForJavaScript(
      f.tab,
      "window.keptEditor === document.getElementById('raw-source') && window.keptEditor.value === 'Private buffer'"
    )
  }

  private func waitUntil(_ condition: () -> Bool) async throws {
    for _ in 0..<150 {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTFail("Timed out waiting for history recovery")
  }

  private func waitForJavaScript(_ tab: DocumentTab, _ source: String) async throws {
    for _ in 0..<150 {
      if (try? await tab.webView.evaluateJavaScript(source)) as? Bool == true { return }
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTFail("Timed out waiting for editor: \(source)")
  }
}

@MainActor
private final class HistoryPersistenceFixture {
  let root: URL
  let file: URL
  var historyDirectory: URL { root.appendingPathComponent("History") }
  var failedWrites = 0
  var failHistory = false
  var failJournal = false
  lazy var store = DocumentHistoryStore(directoryURL: historyDirectory) {
    [unowned self] data, url in
    if (failHistory && url.lastPathComponent != "PendingMoves.plist")
      || (failJournal && url.lastPathComponent == "PendingMoves.plist")
    {
      failedWrites += 1
      throw CocoaError(.fileWriteNoPermission)
    }
    try data.write(to: url, options: .atomic)
  }
  private(set) var tab: DocumentTab!

  init() throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    file = root.appendingPathComponent("draft.md")
    try "Initial".write(to: file, atomically: true, encoding: .utf8)
    tab = DocumentTab(fileURL: file, historyStore: store)
  }

  func write(_ content: String, to url: URL? = nil) throws {
    try content.write(to: url ?? file, atomically: true, encoding: .utf8)
    tab.forceRefresh()
  }

  func close() {
    tab.prepareForClose()
    try? FileManager.default.removeItem(at: root)
  }
}
