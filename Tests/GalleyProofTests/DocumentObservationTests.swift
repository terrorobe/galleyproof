import Foundation
import XCTest
import os.lock

@testable import GalleyProof

@MainActor
final class DocumentObservationTests: XCTestCase {
  func testAtomicReplacementRearmsForUncoordinatedSameMtimeWrites() async throws {
    let root = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("draft.md")
    try Data("initial".utf8).write(to: file)
    let tab = DocumentTab(fileURL: file)
    defer { tab.prepareForClose() }
    try Data("replace".utf8).write(to: file, options: .atomic)
    try await waitUntil { tab.versions.last?.data == Data("replace".utf8) }
    let date = try XCTUnwrap(tab.fileModificationDate)
    try Data("partial".utf8).write(to: file)
    try await Task.sleep(for: .milliseconds(160))
    try Data("settled".utf8).write(to: file)
    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
    try await waitUntil { tab.versions.last?.data == Data("settled".utf8) }
    XCTAssertEqual(
      tab.versions.map(\.data), ["initial", "replace", "settled"].map { Data($0.utf8) })
  }

  func testPostingDraftRendersFirstReadWithoutPublishingItAsARevision() async throws {
    let root = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let original = Data("Original title\n\nOriginal text".utf8)
    let transient = Data("Draft title\n\nFirst read".utf8)
    for (filename, mode, revert) in [
      ("org--repo--issue-new-example--body.md", DocumentDisplayMode.preview, false),
      ("org--repo--pr-42--body.md", .raw, true),
      ("org--repo--pr-42--reply-reviewcomment-10.md", .preview, false),
    ] {
      let file = root.appendingPathComponent(filename)
      try original.write(to: file)
      let final = revert ? original : Data("Final title\n\nFinal text".utf8)
      let reads = OSAllocatedUnfairLock(initialState: 0)
      let confirm = DispatchSemaphore(value: 0)
      // Drive observations through the fallback without relying on notification ordering or
      // a wall-clock assertion. Hold the confirmation read while inspecting the actual DOM.
      let tab = DocumentTab(fileURL: file, documentSafetyInterval: 0.1) { _ in
        let read = reads.withLock { n in
          n += 1
          return n
        }
        if read == 1 { return transient }
        if read == 2, confirm.wait(timeout: .now() + 10) != .success {
          throw CocoaError(.fileReadUnknown)
        }
        return final
      }
      defer {
        confirm.signal()
        tab.prepareForClose()
      }
      tab.managedPresentation = true
      tab.setDisplayMode(mode)
      tab.setPostingStatus(.checking)
      var revisions: [String] = []
      tab.onExternalContentChange = { revisions.append($0) }
      let text =
        mode == .raw
        ? "document.getElementById('raw-source').value"
        : "document.getElementById('content').textContent"
      try await waitForJavaScript(tab.webView, "\(text).includes('First read')")
      XCTAssertEqual(tab.versions.map(\.data), [original])
      XCTAssertTrue(revisions.isEmpty)
      XCTAssertNil(tab.visiblePostingStatus)
      confirm.signal()
      let expected = revert ? "Original text" : "Final text"
      try await waitForJavaScript(tab.webView, "\(text).includes('\(expected)')")
      try await waitUntil { tab.visiblePostingStatus != nil }
      XCTAssertFalse(tab.hasPendingPresentation)
      XCTAssertEqual(tab.versions.map(\.data), revert ? [original] : [original, final])
      XCTAssertEqual(revisions.count, revert ? 0 : 1)
    }
  }

  func testManagedPRDraftFollowsWritesDuringPiActivityWithoutSplittingHistory() async throws {
    let root = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("org--repo--pr-42--body.md")
    let baseline = Data("First title\n\nOriginal text".utf8)
    let working = Data("Working title\n\nChanged during Pi activity".utf8)
    try baseline.write(to: file)
    let tab = DocumentTab(fileURL: file)
    defer { tab.prepareForClose() }
    tab.managedPresentation = true
    try await waitUntil { tab.versions.map(\.data) == [baseline] }
    tab.beginSessionActivity()
    try working.write(to: file, options: .atomic)
    try await waitForJavaScript(
      tab.webView,
      "document.getElementById('content').textContent.includes('Changed during Pi activity')")
    XCTAssertEqual(tab.label, "Working title")
    XCTAssertFalse(tab.hasPendingPresentation)
    XCTAssertEqual(tab.versions.map(\.data), [baseline])
    tab.setDisplayMode(.changes)
    try await waitForJavaScript(
      tab.webView,
      "document.getElementById('diff-body').textContent.includes('Changed during Pi activity')")
    XCTAssertTrue(tab.isShowingWorkingDiff)
    tab.settleSessionActivity()
    XCTAssertEqual(tab.versions.map(\.data), [baseline, working])
    XCTAssertFalse(tab.isShowingWorkingDiff)
    XCTAssertFalse(tab.hasPendingPresentation)
  }

  func testSafetyReadRecoversAnInitiallyMissingPath() async throws {
    let root = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("missing.md")
    let tab = DocumentTab(fileURL: file, documentSafetyInterval: 0.45)
    defer { tab.prepareForClose() }
    XCTAssertNotNil(tab.readError)
    try Data("found".utf8).write(to: file)
    try await waitUntil { tab.readError == nil && tab.versions.last?.data == Data("found".utf8) }
  }

  func testSafetyReconciliationDoesNotRequireChangedMetadataOrAnEvent() async throws {
    let root = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("draft.md")
    try Data("initial".utf8).write(to: file)
    // Simulate storage returning different bytes at the same path without notifying macOS.
    let remoteBytes = OSAllocatedUnfairLock(initialState: Data("initial".utf8))
    let tab = DocumentTab(fileURL: file, documentSafetyInterval: 0.45) { _ in
      remoteBytes.withLock { $0 }
    }
    defer { tab.prepareForClose() }
    let date = tab.fileModificationDate
    remoteBytes.withLock { $0 = Data("updated".utf8) }
    try await waitUntil { tab.versions.last?.data == Data("updated".utf8) }
    XCTAssertEqual(tab.fileModificationDate, date)
  }

  func testExplicitRefreshAndCloseRejectBlockedReadResults() async throws {
    let root = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    for close in [false, true] {
      let file = root.appendingPathComponent("\(close).md")
      try Data("initial".utf8).write(to: file)
      let probe = ReadGate()
      let tab = DocumentTab(
        fileURL: file,
        observationReader: { url in
          try probe.read(url, failWhenReleased: true)
        })
      defer {
        tab.prepareForClose()
        probe.release()
      }
      try Data("new".utf8).write(to: file)
      try await waitUntil { probe.active > 0 }
      if close {
        tab.prepareForClose()
      } else {
        // Synchronous checkpoints must remain usable while a background IO is blocked.
        tab.beginSessionActivity()
        tab.settleSessionActivity()
      }
      probe.release()
      try await waitUntil { probe.active == 0 }
      try await Task.sleep(for: .milliseconds(100))
      XCTAssertNil(tab.readError)
      XCTAssertEqual(tab.versions.last?.data, Data((close ? "initial" : "new").utf8))
    }
  }

  func testRenameDuringBlockedReadDiscardsTheOldPathResult() async throws {
    let root = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("draft.md")
    let moved = root.appendingPathComponent("renamed.md")
    try Data("initial".utf8).write(to: file)
    let probe = ReadGate()
    let tab = DocumentTab(
      fileURL: file, observationReader: { try probe.read($0, failWhenReleased: true) })
    defer {
      tab.prepareForClose()
      probe.release()
    }
    var sawError = false
    let observer = tab.$readError.sink { if $0 != nil { sawError = true } }
    defer { observer.cancel() }
    try Data("old path".utf8).write(to: file)
    try await waitUntil { probe.active > 0 }
    try FileManager.default.moveItem(at: file, to: moved)
    try await waitUntil { tab.fileURL == moved.canonicalFileURL }
    try Data("new path".utf8).write(to: moved)
    probe.release()
    try await waitUntil { tab.versions.last?.data == Data("new path".utf8) }
    XCTAssertFalse(sawError)
    XCTAssertEqual(tab.versions.count, 2)
  }

  func testIdleTabsDoNotPollAndBurstsUseBoundedSharedIO() async throws {
    let root = try makeDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let probe = ReadGate()
    var tabs: [DocumentTab] = []
    defer {
      for tab in tabs { tab.prepareForClose() }
      probe.release()
    }
    for index in 0..<8 {
      let file = root.appendingPathComponent("draft-\(index).md")
      try Data("initial".utf8).write(to: file)
      tabs.append(DocumentTab(fileURL: file, observationReader: { try probe.read($0) }))
    }
    try await Task.sleep(for: .milliseconds(900))
    XCTAssertEqual(probe.reads, 0, "Idle documents must not enqueue short-interval reads")
    for tab in tabs { try Data("intermediate".utf8).write(to: tab.fileURL) }
    try await waitUntil { probe.active == 4 }
    let workspace = WorkspaceController(suppressWindowPresentation: true)
    defer { workspace.closeAll() }
    let reply = await workspace.handleDirtyCheck(
      ControlRequest(
        command: .checkDirty, path: root.appendingPathComponent("unrelated.sh").path,
        protocolVersion: ControlEndpoint.protocolVersion))
    XCTAssertEqual(reply.dirty, false)
    XCTAssertEqual(
      probe.active, 4, "A control check should finish without waiting for blocked background reads")
    for tab in tabs { try Data("settled".utf8).write(to: tab.fileURL) }
    try await Task.sleep(for: .milliseconds(250))
    XCTAssertEqual(probe.reads, 4)
    probe.release()
    try await waitUntil { tabs.allSatisfy { $0.versions.last?.data == Data("settled".utf8) } }
    XCTAssertTrue(tabs.allSatisfy { $0.versions.count == 2 })
    XCTAssertFalse(probe.overlappedSameFile)
  }

  private func makeDirectory() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    return root
  }

  private func waitUntil(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !condition() {
      guard ContinuousClock.now < deadline else { throw CocoaError(.coderValueNotFound) }
      try await Task.sleep(for: .milliseconds(20))
    }
  }
}

private final class ReadGate: Sendable {
  private struct State {
    var reads = 0
    var active: [URL: Int] = [:]
    var released = false
    var overlappedSameFile = false
  }

  private let state = OSAllocatedUnfairLock(initialState: State())
  private let gate = DispatchSemaphore(value: 0)
  var reads: Int { state.withLock { $0.reads } }
  var active: Int { state.withLock { $0.active.values.reduce(0, +) } }
  var overlappedSameFile: Bool { state.withLock { $0.overlappedSameFile } }

  func read(_ url: URL, failWhenReleased: Bool = false) throws -> Data {
    let data = try Data(contentsOf: url)
    let wait = state.withLock {
      $0.reads += 1
      $0.active[url, default: 0] += 1
      if $0.active[url, default: 0] > 1 { $0.overlappedSameFile = true }
      return !$0.released
    }
    defer { state.withLock { $0.active[url, default: 0] -= 1 } }
    if wait {
      guard !Thread.isMainThread, gate.wait(timeout: .now() + 8) == .success else {
        XCTFail("Blocked document read timed out or ran on the main actor")
        throw CocoaError(.fileReadUnknown)
      }
      if failWhenReleased { throw CocoaError(.fileReadUnknown) }
    }
    return data
  }

  func release() {
    let waiting = state.withLock { state in
      state.released = true
      return state.active.values.reduce(0, +)
    }
    for _ in 0..<waiting { gate.signal() }
  }
}
