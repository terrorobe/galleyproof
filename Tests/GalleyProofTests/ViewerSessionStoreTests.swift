import Foundation
import XCTest

@testable import GalleyProof

@MainActor
final class ViewerSessionStoreTests: XCTestCase {
  func testRoundTripsWindowGroupsFramesAndSelection() throws {
    let suite = "GalleyProofTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = ViewerSessionStore(defaults: defaults)
    let session = ViewerSession(
      windows: [
        ViewerWindowSession(
          openFilePaths: ["/tmp/first.md", "/tmp/second.md"],
          selectedFilePath: "/tmp/first.md",
          frame: "10 20 900 700 0 0 1920 1080"
        ),
        ViewerWindowSession(
          openFilePaths: ["/tmp/third.md"],
          selectedFilePath: "/tmp/third.md",
          frame: "30 40 800 600 0 0 1920 1080"
        ),
      ],
      frontmostFilePath: "/tmp/third.md"
    )

    store.save(session)

    XCTAssertEqual(store.load(), session)
  }

  func testRemovingSavedTabsPreservesRemainingWindowGroupsAndFrames() {
    let session = ViewerSession(
      windows: [
        ViewerWindowSession(
          openFilePaths: ["/tmp/first.md", "/tmp/second.md"],
          selectedFilePath: "/tmp/first.md",
          frame: "first-frame"
        ),
        ViewerWindowSession(
          openFilePaths: ["/tmp/third.md"],
          selectedFilePath: "/tmp/third.md",
          frame: "second-frame"
        ),
      ],
      frontmostFilePath: "/tmp/first.md"
    )

    let remaining = session.removingStandaloneTabs(at: ["/tmp/first.md"])

    XCTAssertEqual(remaining.windows[0].openFilePaths, ["/tmp/second.md"])
    XCTAssertEqual(remaining.windows[0].selectedFilePath, "/tmp/second.md")
    XCTAssertEqual(remaining.windows[0].frame, "first-frame")
    XCTAssertEqual(remaining.windows[1], session.windows[1])
    XCTAssertEqual(remaining.frontmostFilePath, "/tmp/second.md")
  }

  func testLoadsMarkdownWindowGroupsWithoutReviewWorkspaces() throws {
    let suite = "GalleyProofTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = ViewerSessionStore(defaults: defaults)
    defaults.set(
      Data(
        #"{"windows":[{"openFilePaths":["/tmp/first.md","/tmp/second.md"],"selectedFilePath":"/tmp/first.md"}],"frontmostFilePath":"/tmp/first.md"}"#
          .utf8
      ),
      forKey: "ViewerSession"
    )

    let session = store.load()

    XCTAssertTrue(session.reviews.isEmpty)
    XCTAssertEqual(session.windows.count, 1)
    XCTAssertEqual(session.windows[0].openFilePaths, ["/tmp/first.md", "/tmp/second.md"])
    XCTAssertEqual(session.windows[0].selectedFilePath, "/tmp/first.md")
    XCTAssertEqual(session.frontmostFilePath, "/tmp/first.md")
  }

  func testWorkspaceRestoresMultipleNativeWindowGroups() async throws {
    let originalAutomaticTabbing = NSWindow.allowsAutomaticWindowTabbing
    defer { NSWindow.allowsAutomaticWindowTabbing = originalAutomaticTabbing }
    NSWindow.allowsAutomaticWindowTabbing = true

    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("galley-groups-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let paths = ["first.md", "second.md", "third.md"].map { directory.appendingPathComponent($0) }
    for path in paths {
      try "# \(path.lastPathComponent)".write(to: path, atomically: true, encoding: .utf8)
    }
    let workspace = WorkspaceController(suppressWindowPresentation: true)
    defer { workspace.closeAll() }
    let saved = ViewerSession(
      windows: [
        ViewerWindowSession(
          openFilePaths: [paths[0].path, paths[1].path],
          selectedFilePath: paths[0].path,
          frame: nil
        ),
        ViewerWindowSession(
          openFilePaths: [paths[2].path],
          selectedFilePath: paths[2].path,
          frame: nil
        ),
      ],
      frontmostFilePath: paths[2].path
    )

    workspace.restore(saved)
    try await Task.sleep(for: .milliseconds(200))
    let restored = workspace.session()

    XCTAssertEqual(restored.windows.map(\.openFilePaths), saved.windows.map(\.openFilePaths))
    XCTAssertEqual(restored.windows.map(\.selectedFilePath), saved.windows.map(\.selectedFilePath))
    XCTAssertEqual(restored.frontmostFilePath, paths[2].path)
    let firstGroupWindows = workspace.controllers[0].window?.tabGroup?.windows ?? []
    XCTAssertEqual(
      firstGroupWindows.compactMap(\.representedURL?.path), [paths[0].path, paths[1].path])
    XCTAssertTrue(firstGroupWindows.allSatisfy { $0.tab.title == $0.title })
    XCTAssertTrue(firstGroupWindows[0].tabGroup?.selectedWindow === firstGroupWindows[0])
    let singleWindow = workspace.controllers.first { $0.fileURL == paths[2].canonicalFileURL }
    XCTAssertEqual(singleWindow?.window?.tabGroup?.isTabBarVisible, true)
  }

  func testAppDelegateRestoresExistingFilesAndSavedSelection() throws {
    let suite = "GalleyProofTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("galley-session-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let first = directory.appendingPathComponent("first.md")
    let second = directory.appendingPathComponent("second.md")
    let missing = directory.appendingPathComponent("missing.md")
    try "# First".write(to: first, atomically: true, encoding: .utf8)
    try "# Second".write(to: second, atomically: true, encoding: .utf8)
    let store = ViewerSessionStore(defaults: defaults)
    store.save(
      ViewerSession(
        windows: [
          ViewerWindowSession(
            openFilePaths: [first.path, missing.path, second.path],
            selectedFilePath: first.path,
            frame: nil
          )
        ],
        frontmostFilePath: first.path
      )
    )
    let workspace = WorkspaceController(suppressWindowPresentation: true)
    defer { workspace.closeAll() }
    let delegate = AppDelegate(sessionStore: store, workspace: workspace)

    delegate.restoreSessionIfNeeded()

    XCTAssertEqual(
      workspace.controllers.map(\.fileURL), [first.canonicalFileURL, second.canonicalFileURL])
    XCTAssertTrue(
      workspace.controllers[0].window?.tabGroup?.selectedWindow === workspace.controllers[0].window)
  }

  func testTerminationSnapshotSurvivesNativeWindowClosure() throws {
    let suite = "GalleyProofTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("galley-termination-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let paths = ["first.md", "second.md"].map { directory.appendingPathComponent($0) }
    for path in paths {
      try "# \(path.lastPathComponent)".write(to: path, atomically: true, encoding: .utf8)
    }
    let store = ViewerSessionStore(defaults: defaults)
    let workspace = WorkspaceController(suppressWindowPresentation: true)
    workspace.open(paths[0], focus: false)
    workspace.open(paths[1], focus: false)
    workspace.onStateChange = {
      store.save(workspace.session())
    }
    let delegate = AppDelegate(sessionStore: store, workspace: workspace)

    delegate.prepareSessionForTermination()
    workspace.closeAll()

    XCTAssertEqual(store.load().openFilePaths, paths.map(\.canonicalFileURL.path))
  }

  func testSessionSavesAreCoalescedAndTerminationFlushesTheLatestState() async throws {
    let suite = "GalleyProofTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let first = directory.appendingPathComponent("first.md")
    let second = directory.appendingPathComponent("second.md")
    for url in [first, second] { try "Draft".write(to: url, atomically: true, encoding: .utf8) }
    let store = ViewerSessionStore(defaults: defaults)
    let workspace = WorkspaceController(suppressWindowPresentation: true)
    defer { workspace.closeAll() }
    let delegate = AppDelegate(sessionStore: store, workspace: workspace)
    delegate.startObservingSession()
    workspace.open(first, focus: false)
    for _ in 0..<20 { workspace.onStateChange?() }
    XCTAssertNil(defaults.data(forKey: "ViewerSession"))
    for _ in 0..<100 {
      if !store.load().openFilePaths.isEmpty { break }
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTAssertEqual(store.load().openFilePaths, [first.canonicalFileURL.path])
    workspace.open(second, focus: false)
    XCTAssertEqual(store.load().openFilePaths, [first.canonicalFileURL.path])
    delegate.prepareSessionForTermination()
    let final = store.load()
    XCTAssertEqual(Set(final.openFilePaths), Set([first, second].map(\.canonicalFileURL.path)))
    workspace.closeAll()
    try await Task.sleep(for: .milliseconds(250))
    XCTAssertEqual(store.load(), final)
  }

  func testMissingOrCorruptStateLoadsAsEmpty() throws {
    let suite = "GalleyProofTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = ViewerSessionStore(defaults: defaults)

    XCTAssertEqual(store.load(), .empty)
    defaults.set(Data("not-json".utf8), forKey: "ViewerSession")
    XCTAssertEqual(store.load(), .empty)
  }
}
