import CryptoKit
import Foundation
import XCTest

@testable import GalleyProof

@MainActor
final class DocumentHistoryStoreTests: XCTestCase {
  func testDefaultPolicyRetainsAMonthAndTwentyVersionsPerFile() {
    XCTAssertEqual(DocumentHistoryStore.defaultRetentionInterval, 30 * 24 * 60 * 60)
    XCTAssertEqual(DocumentHistoryStore.defaultMaximumVersionCount, 20)
  }

  func testSavePrunesOnlyTheOldestVersionsForThatFile() throws {
    let fixture = try HistoryFixture()
    defer { fixture.remove() }
    let store = fixture.store(maximumVersionCount: 3)
    let fileURL = fixture.fileURL("draft.md")
    let versions = (1...5).map {
      DocumentVersion(number: $0, data: Data("Version \($0)".utf8))
    }

    store.save(versions, for: fileURL)

    let restored = try XCTUnwrap(store.load(for: fileURL))
    XCTAssertEqual(restored.map(\.number), [3, 4, 5])
    XCTAssertEqual(
      restored.map { String(decoding: $0.data, as: UTF8.self) },
      ["Version 3", "Version 4", "Version 5"]
    )
  }

  func testFailedMoveKeepsOriginalHistory() throws {
    let fixture = try HistoryFixture()
    defer { fixture.remove() }
    let store = fixture.store()
    let oldURL = fixture.fileURL("old.md")
    let newURL = fixture.fileURL("new.md")
    XCTAssertTrue(
      store.save(
        [DocumentVersion(number: 1, data: Data("Original".utf8))],
        for: oldURL
      ))
    let digest = SHA256.hash(data: Data(newURL.canonicalFileURL.path.utf8))
      .map { String(format: "%02x", $0) }
      .joined()
    try FileManager.default.createDirectory(
      at: fixture.historyDirectory.appendingPathComponent("\(digest).plist"),
      withIntermediateDirectories: false
    )

    let moved = store.moveHistory(from: oldURL, to: newURL)

    XCTAssertFalse(moved)
    XCTAssertEqual(try XCTUnwrap(store.load(for: oldURL)).map(\.number), [1])
    XCTAssertNil(store.load(for: newURL))
  }

  func testStartupPruningDropsExpiredVersionsAndEmptyHistories() throws {
    let fixture = try HistoryFixture()
    defer { fixture.remove() }
    let store = fixture.store()
    let referenceDate = Date(timeIntervalSince1970: 2_000_000_000)
    let expiredDate = referenceDate.addingTimeInterval(
      -DocumentHistoryStore.defaultRetentionInterval - 1
    )
    let retainedDate = referenceDate.addingTimeInterval(-60)
    let mixedURL = fixture.fileURL("mixed.md")
    let expiredURL = fixture.fileURL("expired.md")

    store.save(
      [
        DocumentVersion(number: 1, capturedAt: expiredDate, data: Data("Old".utf8)),
        DocumentVersion(number: 2, capturedAt: retainedDate, data: Data("Recent".utf8)),
      ],
      for: mixedURL
    )
    store.save(
      [DocumentVersion(number: 1, capturedAt: expiredDate, data: Data("Expired".utf8))],
      for: expiredURL
    )

    store.pruneExpiredHistory(referenceDate: referenceDate)

    XCTAssertEqual(try XCTUnwrap(store.load(for: mixedURL)).map(\.number), [2])
    XCTAssertNil(store.load(for: expiredURL))

    let noWriteStore = DocumentHistoryStore(directoryURL: fixture.historyDirectory) { _, _ in
      XCTFail("Pruning should not rewrite a history that is already within both retention limits")
    }
    noWriteStore.pruneExpiredHistory(referenceDate: referenceDate)
    XCTAssertEqual(try XCTUnwrap(noWriteStore.load(for: mixedURL)).map(\.number), [2])
  }

  func testAppStartupPrunesExpiredHistory() throws {
    let fixture = try HistoryFixture()
    defer { fixture.remove() }
    let store = fixture.store()
    let fileURL = fixture.fileURL("expired.md")
    let expiredDate = Date().addingTimeInterval(
      -DocumentHistoryStore.defaultRetentionInterval - 1
    )
    store.save(
      [DocumentVersion(number: 1, capturedAt: expiredDate, data: Data("Expired".utf8))],
      for: fileURL
    )
    let suiteName = "GalleyProofHistoryTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let workspace = WorkspaceController(
      historyStore: store, suppressWindowPresentation: true,
      reviewStore: ReviewMetadataStore(directory: fixture.root.appendingPathComponent("reviews")))
    defer { workspace.closeAll() }
    let delegate = AppDelegate(
      sessionStore: ViewerSessionStore(defaults: defaults),
      historyStore: store,
      workspace: workspace
    )

    delegate.restoreSessionIfNeeded()

    XCTAssertNil(store.load(for: fileURL))
  }

  func testDocumentTabRestoresHistoryAndCapturesChangesMadeWhileClosed() throws {
    let fixture = try HistoryFixture()
    defer { fixture.remove() }
    let store = fixture.store()
    let fileURL = fixture.fileURL("draft.md")
    try "Version one".write(to: fileURL, atomically: true, encoding: .utf8)

    let originalTab = DocumentTab(fileURL: fileURL, historyStore: store)
    try "Version two".write(to: fileURL, atomically: true, encoding: .utf8)
    originalTab.forceRefresh()
    XCTAssertEqual(originalTab.versions.map(\.number), [1, 2])
    originalTab.prepareForClose()

    let restoredTab = DocumentTab(fileURL: fileURL, historyStore: store)
    XCTAssertEqual(restoredTab.versions.map(\.number), [1, 2])
    restoredTab.prepareForClose()

    try "Version three".write(to: fileURL, atomically: true, encoding: .utf8)
    let changedTab = DocumentTab(fileURL: fileURL, historyStore: store)
    defer { changedTab.prepareForClose() }

    XCTAssertEqual(changedTab.versions.map(\.number), [1, 2, 3])
    XCTAssertEqual(changedTab.selectedDiffDescription, "Version 2 → 3")
  }

  func testDocumentTabPrunesItsInMemoryVersionsWhenWritingHistory() throws {
    let fixture = try HistoryFixture()
    defer { fixture.remove() }
    let store = fixture.store(maximumVersionCount: 3)
    let fileURL = fixture.fileURL("draft.md")
    try "Version one".write(to: fileURL, atomically: true, encoding: .utf8)
    let tab = DocumentTab(fileURL: fileURL, historyStore: store)
    defer { tab.prepareForClose() }

    for number in 2...5 {
      try "Version \(number)".write(to: fileURL, atomically: true, encoding: .utf8)
      tab.forceRefresh()
    }

    XCTAssertEqual(tab.versions.map(\.number), [3, 4, 5])
    XCTAssertEqual(try XCTUnwrap(store.load(for: fileURL)).map(\.number), [3, 4, 5])
  }
}

private struct HistoryFixture {
  let root: URL
  let historyDirectory: URL

  init() throws {
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("galley-history-tests-\(UUID().uuidString)", isDirectory: true)
    historyDirectory = root.appendingPathComponent("History", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  }

  @MainActor
  func store(
    maximumVersionCount: Int = DocumentHistoryStore.defaultMaximumVersionCount
  ) -> DocumentHistoryStore {
    DocumentHistoryStore(
      directoryURL: historyDirectory,
      maximumVersionCount: maximumVersionCount
    )
  }

  func fileURL(_ name: String) -> URL {
    root.appendingPathComponent(name)
  }

  func remove() {
    try? FileManager.default.removeItem(at: root)
  }
}
