import CryptoKit
import Foundation
import XCTest

@testable import GalleyProof

@MainActor
final class DocumentHistoryMoveTests: XCTestCase {
  func testCleanupRetryPreservesNewerDestinationAfterRestart() throws {
    let fixture = try HistoryMoveFixture()
    defer { fixture.remove() }
    let store = fixture.store(maximumVersionCount: 2)
    let original = [fixture.version(4, synthetic: true), fixture.version(5)]
    XCTAssertTrue(store.save(original, for: fixture.source))
    fixture.manager.blockedRemoval = fixture.historyURL(for: fixture.source)

    XCTAssertFalse(store.moveHistory(from: fixture.source, to: fixture.destination))
    fixture.assertHistory(original, in: store, at: fixture.destination)
    let newer = [original[1], fixture.version(6)]
    XCTAssertTrue(store.save(original + [newer[1]], for: fixture.destination))
    XCTAssertFalse(store.moveHistory(from: fixture.source, to: fixture.destination))
    fixture.assertHistory(newer, in: store, at: fixture.destination)

    fixture.manager.blockedRemoval = nil
    let restarted = fixture.store()
    restarted.retryPendingMoves()
    restarted.retryPendingMoves()
    XCTAssertTrue(restarted.moveHistory(from: fixture.source, to: fixture.destination))
    fixture.assertHistory(newer, in: restarted, at: fixture.destination)
    XCTAssertNil(restarted.load(for: fixture.source))
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.journalURL.path))
  }

  func testRenamedTabKeepsNewVersionsAcrossCleanupFailureAndRestart() async throws {
    let fixture = try HistoryMoveFixture()
    defer { fixture.remove() }
    let store = fixture.store()
    try "Version one".write(to: fixture.source, atomically: true, encoding: .utf8)
    let tab = DocumentTab(fileURL: fixture.source, historyStore: store)
    defer { tab.prepareForClose() }
    fixture.manager.blockedRemoval = fixture.historyURL(for: fixture.source)
    try FileManager.default.moveItem(at: fixture.source, to: fixture.destination)
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: .seconds(3))
    while tab.fileURL != fixture.destination.canonicalFileURL, clock.now < deadline {
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTAssertEqual(tab.fileURL, fixture.destination.canonicalFileURL)
    XCTAssertNotNil(tab.historyMigrationWarning)
    try "Version two".write(to: fixture.destination, atomically: true, encoding: .utf8)
    tab.forceRefresh()
    let captured = tab.versions
    XCTAssertEqual(captured.map(\.number), [1, 2])
    tab.prepareForClose()
    fixture.assertHistory(captured, in: store, at: fixture.destination)

    fixture.manager.blockedRemoval = nil
    let restarted = fixture.store()
    restarted.retryPendingMoves()
    let restoredTab = DocumentTab(fileURL: fixture.destination, historyStore: restarted)
    defer { restoredTab.prepareForClose() }
    XCTAssertEqual(restoredTab.versions.map(\.number), [1, 2])
    fixture.assertHistory(captured, in: restarted, at: fixture.destination)
    XCTAssertNil(restarted.load(for: fixture.source))
  }

  func testCleanupDoesNotResurrectClearedOrExpiredDestination() throws {
    for prune in [false, true] {
      let fixture = try HistoryMoveFixture()
      defer { fixture.remove() }
      let store = fixture.store()
      let original = [fixture.version(1)]
      XCTAssertTrue(store.save(original, for: fixture.source))
      fixture.manager.blockedRemoval = fixture.historyURL(for: fixture.source)
      XCTAssertFalse(store.moveHistory(from: fixture.source, to: fixture.destination))
      if prune {
        store.pruneExpiredHistory(
          referenceDate: original[0].capturedAt.addingTimeInterval(store.retentionInterval + 1))
      } else {
        XCTAssertTrue(store.save([], for: fixture.destination))
      }
      fixture.assertHistory(original, in: store, at: fixture.source)
      XCTAssertNil(store.load(for: fixture.destination))

      fixture.manager.blockedRemoval = nil
      let restarted = fixture.store()
      restarted.retryPendingMoves()
      XCTAssertNil(restarted.load(for: fixture.source))
      XCTAssertNil(restarted.load(for: fixture.destination))
    }
  }

  func testCleanupDoesNotDeleteReusedSource() throws {
    let fixture = try HistoryMoveFixture()
    defer { fixture.remove() }
    let store = fixture.store()
    let original = [fixture.version(1)]
    XCTAssertTrue(store.save(original, for: fixture.source))
    fixture.manager.blockedRemoval = fixture.historyURL(for: fixture.source)
    XCTAssertFalse(store.moveHistory(from: fixture.source, to: fixture.destination))
    let reused = [fixture.version(1, text: "Another document")]
    XCTAssertTrue(store.save(reused, for: fixture.source))

    fixture.manager.blockedRemoval = nil
    let restarted = fixture.store()
    restarted.retryPendingMoves()
    XCTAssertFalse(restarted.moveHistory(from: fixture.source, to: fixture.destination))
    fixture.assertHistory(reused, in: restarted, at: fixture.source)
    fixture.assertHistory(original, in: restarted, at: fixture.destination)
  }

  func testCommittedDestinationCanMoveAgainBeforeSourceCleanup() throws {
    let fixture = try HistoryMoveFixture()
    defer { fixture.remove() }
    let store = fixture.store()
    let original = [fixture.version(1)]
    let finalURL = fixture.root.appendingPathComponent("final.md")
    XCTAssertTrue(store.save(original, for: fixture.source))
    fixture.manager.blockedRemoval = fixture.historyURL(for: fixture.source)
    XCTAssertFalse(store.moveHistory(from: fixture.source, to: fixture.destination))
    XCTAssertTrue(store.moveHistory(from: fixture.destination, to: finalURL))
    let newer = original + [fixture.version(2)]
    XCTAssertTrue(store.save(newer, for: finalURL))

    fixture.manager.blockedRemoval = nil
    let restarted = fixture.store()
    restarted.retryPendingMoves()
    fixture.assertHistory(newer, in: restarted, at: finalURL)
    XCTAssertNil(restarted.load(for: fixture.source))
    XCTAssertNil(restarted.load(for: fixture.destination))
  }

  func testUncertainCopyCanMoveAgainWithoutResurrectingIntermediateDestination() throws {
    let fixture = try HistoryMoveFixture()
    defer { fixture.remove() }
    let destination = fixture.historyURL(for: fixture.destination)
    let store = fixture.store { data, url in
      try data.write(to: url, options: .atomic)
      if url == destination { throw CocoaError(.fileWriteNoPermission) }
    }
    let original = [fixture.version(1)]
    let finalURL = fixture.root.appendingPathComponent("final.md")
    XCTAssertTrue(store.save(original, for: fixture.source))
    XCTAssertFalse(store.moveHistory(from: fixture.source, to: fixture.destination))
    XCTAssertTrue(store.moveHistory(from: fixture.destination, to: finalURL))

    let restarted = fixture.store()
    restarted.retryPendingMoves()
    fixture.assertHistory(original, in: restarted, at: finalURL)
    XCTAssertNil(restarted.load(for: fixture.source))
    XCTAssertNil(restarted.load(for: fixture.destination))
  }

  func testCopyFailureRetriesAfterRestart() throws {
    let fixture = try HistoryMoveFixture()
    defer { fixture.remove() }
    let destination = fixture.historyURL(for: fixture.destination)
    let store = fixture.store { data, url in
      if url == destination { throw CocoaError(.fileWriteNoPermission) }
      try data.write(to: url, options: .atomic)
    }
    let original = [fixture.version(1)]
    XCTAssertTrue(store.save(original, for: fixture.source))
    XCTAssertFalse(store.moveHistory(from: fixture.source, to: fixture.destination))
    XCTAssertFalse(store.save(original + [fixture.version(2)], for: fixture.destination))
    fixture.assertHistory(original, in: store, at: fixture.source)
    XCTAssertNil(store.load(for: fixture.destination))

    let restarted = fixture.store()
    restarted.retryPendingMoves()
    fixture.assertHistory(original, in: restarted, at: fixture.destination)
    XCTAssertNil(restarted.load(for: fixture.source))
  }

  func testExistingDestinationIsNotOverwrittenOrMerged() throws {
    let fixture = try HistoryMoveFixture()
    defer { fixture.remove() }
    let store = fixture.store()
    let original = [fixture.version(1)]
    let independent = [fixture.version(1, text: "Unrelated history"), fixture.version(2)]
    XCTAssertTrue(store.save(original, for: fixture.source))
    XCTAssertTrue(store.save(independent, for: fixture.destination))

    XCTAssertFalse(store.moveHistory(from: fixture.source, to: fixture.destination))
    let restarted = fixture.store()
    restarted.retryPendingMoves()
    XCTAssertFalse(restarted.save(original, for: fixture.destination))
    let finalURL = fixture.root.appendingPathComponent("final.md")
    XCTAssertFalse(restarted.moveHistory(from: fixture.destination, to: finalURL))
    XCTAssertNil(restarted.load(for: finalURL))
    fixture.assertHistory(original, in: restarted, at: fixture.source)
    fixture.assertHistory(independent, in: restarted, at: fixture.destination)
  }

  func testLegacyIntentRetriesOnlyWhenDestinationIsAbsent() throws {
    for hasDestination in [false, true] {
      let fixture = try HistoryMoveFixture()
      defer { fixture.remove() }
      let store = fixture.store()
      let original = [fixture.version(1)]
      let newer = original + [fixture.version(2)]
      XCTAssertTrue(store.save(original, for: fixture.source))
      if hasDestination { XCTAssertTrue(store.save(newer, for: fixture.destination)) }
      let legacy = [fixture.source.canonicalFileURL.path: fixture.destination.canonicalFileURL.path]
      try PropertyListEncoder().encode(legacy).write(to: fixture.journalURL)

      let restarted = fixture.store()
      restarted.retryPendingMoves()
      fixture.assertHistory(
        hasDestination ? newer : original, in: restarted, at: fixture.destination)
      if hasDestination {
        fixture.assertHistory(original, in: restarted, at: fixture.source)
        XCTAssertFalse(restarted.moveHistory(from: fixture.source, to: fixture.destination))
      } else {
        XCTAssertNil(restarted.load(for: fixture.source))
      }
    }
  }

  func testIntentAndCopyJournalFailuresNeverCopyWithoutDurableIntent() throws {
    for failedWrite in [1, 2] {
      let fixture = try HistoryMoveFixture()
      defer { fixture.remove() }
      var journalWrites = 0
      let store = fixture.store { data, url in
        if url == fixture.journalURL {
          journalWrites += 1
          if journalWrites >= failedWrite { throw CocoaError(.fileWriteNoPermission) }
        }
        try data.write(to: url, options: .atomic)
      }
      let original = [fixture.version(1)]
      XCTAssertTrue(store.save(original, for: fixture.source))
      XCTAssertFalse(store.moveHistory(from: fixture.source, to: fixture.destination))
      XCTAssertFalse(store.save(original + [fixture.version(2)], for: fixture.destination))
      fixture.assertHistory(original, in: store, at: fixture.source)
      XCTAssertNil(store.load(for: fixture.destination))

      let restarted = fixture.store()
      restarted.retryPendingMoves()
      // A failure to record even the initial intent cannot be recovered without the caller's retry.
      XCTAssertTrue(restarted.moveHistory(from: fixture.source, to: fixture.destination))
      fixture.assertHistory(original, in: restarted, at: fixture.destination)
      XCTAssertNil(restarted.load(for: fixture.source))
    }
  }

  func testCleanupJournalFailureGatesWritesAndRecoversAcrossRestart() throws {
    for commitBeforeError in [false, true] {
      let fixture = try HistoryMoveFixture()
      defer { fixture.remove() }
      let store = fixture.store { data, url in
        if url == fixture.journalURL, try fixture.isCleanupJournal(data) {
          if commitBeforeError { try data.write(to: url, options: .atomic) }
          throw CocoaError(.fileWriteNoPermission)
        }
        try data.write(to: url, options: .atomic)
      }
      let original = [fixture.version(1, synthetic: true), fixture.version(2)]
      XCTAssertTrue(store.save(original, for: fixture.source))
      XCTAssertFalse(store.moveHistory(from: fixture.source, to: fixture.destination))
      fixture.assertHistory(original, in: store, at: fixture.destination)
      XCTAssertFalse(store.save(original + [fixture.version(3)], for: fixture.destination))
      XCTAssertFalse(store.save([], for: fixture.destination))
      store.pruneExpiredHistory(
        referenceDate: original[1].capturedAt.addingTimeInterval(store.retentionInterval + 1))
      fixture.assertHistory(original, in: store, at: fixture.source)
      fixture.assertHistory(original, in: store, at: fixture.destination)

      let restarted = fixture.store()
      restarted.retryPendingMoves()
      XCTAssertNil(restarted.load(for: fixture.source))
      fixture.assertHistory(original, in: restarted, at: fixture.destination)
      let newer = original + [fixture.version(3)]
      XCTAssertTrue(restarted.save(newer, for: fixture.destination))
      let again = fixture.store()
      again.retryPendingMoves()
      fixture.assertHistory(newer, in: again, at: fixture.destination)
    }
  }

  func testFailedCleanupJournalCanBeRetriedInSameProcessBeforeSaving() throws {
    let fixture = try HistoryMoveFixture()
    defer { fixture.remove() }
    var fail = true
    let store = fixture.store { data, url in
      if fail, url == fixture.journalURL, try fixture.isCleanupJournal(data) {
        throw CocoaError(.fileWriteNoPermission)
      }
      try data.write(to: url, options: .atomic)
    }
    let original = [fixture.version(1)]
    XCTAssertTrue(store.save(original, for: fixture.source))
    XCTAssertFalse(store.moveHistory(from: fixture.source, to: fixture.destination))
    fail = false
    let newer = original + [fixture.version(2)]
    XCTAssertTrue(store.save(newer, for: fixture.destination))

    let restarted = fixture.store()
    restarted.retryPendingMoves()
    fixture.assertHistory(newer, in: restarted, at: fixture.destination)
    XCTAssertNil(restarted.load(for: fixture.source))
  }

  func testWriteThenErrorRecoversExactCopyButNotChangedDestination() throws {
    for changeDestination in [false, true] {
      let fixture = try HistoryMoveFixture()
      defer { fixture.remove() }
      let destination = fixture.historyURL(for: fixture.destination)
      let store = fixture.store { data, url in
        try data.write(to: url, options: .atomic)
        if url == destination { throw CocoaError(.fileWriteNoPermission) }
      }
      let original = [fixture.version(1)]
      XCTAssertTrue(store.save(original, for: fixture.source))
      XCTAssertFalse(store.moveHistory(from: fixture.source, to: fixture.destination))
      fixture.assertHistory(original, in: store, at: fixture.destination)
      if changeDestination {
        // Simulate an older process changing the file while the copy's commit was uncertain.
        var plist = try XCTUnwrap(
          PropertyListSerialization.propertyList(from: Data(contentsOf: destination), format: nil)
            as? [String: Any])
        var versions = try XCTUnwrap(plist["versions"] as? [[String: Any]])
        versions[0]["capturedAt"] = original[0].capturedAt.addingTimeInterval(1)
        plist["versions"] = versions
        try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
          .write(to: destination)
      }
      let beforeRetry = try Data(contentsOf: destination)

      let restarted = fixture.store()
      restarted.retryPendingMoves()
      XCTAssertEqual(try Data(contentsOf: destination), beforeRetry)
      if changeDestination {
        fixture.assertHistory(original, in: restarted, at: fixture.source)
        XCTAssertFalse(restarted.moveHistory(from: fixture.source, to: fixture.destination))
        XCTAssertFalse(restarted.save(original, for: fixture.destination))
      } else {
        XCTAssertNil(restarted.load(for: fixture.source))
        fixture.assertHistory(original, in: restarted, at: fixture.destination)
      }
    }
  }

  func testFailedJournalRemovalDoesNotReplayCopyAfterRestart() throws {
    let fixture = try HistoryMoveFixture()
    defer { fixture.remove() }
    let store = fixture.store()
    let original = [fixture.version(1)]
    XCTAssertTrue(store.save(original, for: fixture.source))
    fixture.manager.blockedRemoval = fixture.journalURL
    XCTAssertFalse(store.moveHistory(from: fixture.source, to: fixture.destination))
    XCTAssertNil(store.load(for: fixture.source))
    fixture.assertHistory(original, in: store, at: fixture.destination)
    fixture.manager.blockedRemoval = nil
    let newer = original + [fixture.version(2)]
    let restarted = fixture.store()
    XCTAssertTrue(restarted.save(newer, for: fixture.destination))
    restarted.retryPendingMoves()
    fixture.assertHistory(newer, in: restarted, at: fixture.destination)
  }

  func testUnreadableJournalPreservesHistoryAndEvidence() throws {
    let fixture = try HistoryMoveFixture()
    defer { fixture.remove() }
    let store = fixture.store()
    let original = [fixture.version(1)]
    XCTAssertTrue(store.save(original, for: fixture.source))
    let invalid = Data("not a move journal".utf8)
    try invalid.write(to: fixture.journalURL)
    let restarted = fixture.store()
    restarted.retryPendingMoves()
    XCTAssertFalse(restarted.moveHistory(from: fixture.source, to: fixture.destination))
    XCTAssertFalse(restarted.save([], for: fixture.source))
    restarted.pruneExpiredHistory(referenceDate: .distantFuture)
    fixture.assertHistory(original, in: restarted, at: fixture.source)
    XCTAssertNil(restarted.load(for: fixture.destination))
    XCTAssertEqual(try Data(contentsOf: fixture.journalURL), invalid)
  }

  func testSamePathAndMissingSourceAreNoOps() throws {
    let fixture = try HistoryMoveFixture()
    defer { fixture.remove() }
    let store = fixture.store()
    XCTAssertTrue(store.moveHistory(from: fixture.source, to: fixture.destination))
    let original = [fixture.version(1)]
    XCTAssertTrue(store.save(original, for: fixture.source))
    XCTAssertTrue(store.moveHistory(from: fixture.source, to: fixture.source))
    fixture.assertHistory(original, in: store, at: fixture.source)
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.journalURL.path))
  }
}

private final class HistoryMoveFileManager: FileManager, @unchecked Sendable {
  var blockedRemoval: URL?

  override func removeItem(at URL: URL) throws {
    if URL == blockedRemoval { throw CocoaError(.fileWriteNoPermission) }
    try super.removeItem(at: URL)
  }
}

@MainActor
private struct HistoryMoveFixture {
  let root: URL
  let directory: URL
  let source: URL
  let destination: URL
  let manager = HistoryMoveFileManager()

  var journalURL: URL { directory.appendingPathComponent("PendingMoves.plist") }

  init() throws {
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("galley-history-move-tests-\(UUID().uuidString)")
    directory = root.appendingPathComponent("History", isDirectory: true)
    source = root.appendingPathComponent("old.md")
    destination = root.appendingPathComponent("new.md")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  }

  func store(
    maximumVersionCount: Int = DocumentHistoryStore.defaultMaximumVersionCount,
    writeData: @escaping (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }
  ) -> DocumentHistoryStore {
    DocumentHistoryStore(
      directoryURL: directory, maximumVersionCount: maximumVersionCount,
      fileManager: manager, writeData: writeData)
  }

  func version(_ number: Int, text: String? = nil, synthetic: Bool = false) -> DocumentVersion {
    DocumentVersion(
      number: number, capturedAt: Date(timeIntervalSince1970: 2_000_000_000 + Double(number)),
      data: Data((text ?? "Version \(number)").utf8), isSyntheticBaseline: synthetic)
  }

  func historyURL(for url: URL) -> URL {
    let key = SHA256.hash(data: Data(url.canonicalFileURL.path.utf8))
      .map { String(format: "%02x", $0) }.joined()
    return directory.appendingPathComponent(key + ".plist")
  }

  func isCleanupJournal(_ data: Data) throws -> Bool {
    let moves = try XCTUnwrap(
      PropertyListSerialization.propertyList(from: data, format: nil) as? [String: [String: Any]])
    return moves.values.contains { $0["destinationCommitted"] as? Bool == true }
  }

  func assertHistory(
    _ expected: [DocumentVersion], in store: DocumentHistoryStore, at url: URL,
    file: StaticString = #filePath, line: UInt = #line
  ) {
    let actual = store.load(for: url)
    XCTAssertEqual(actual?.map(\.number), expected.map(\.number), file: file, line: line)
    XCTAssertEqual(actual?.map(\.capturedAt), expected.map(\.capturedAt), file: file, line: line)
    XCTAssertEqual(actual?.map(\.data), expected.map(\.data), file: file, line: line)
    XCTAssertEqual(
      actual?.map(\.isSyntheticBaseline), expected.map(\.isSyntheticBaseline), file: file,
      line: line)
  }

  func remove() {
    try? FileManager.default.removeItem(at: root)
  }
}
