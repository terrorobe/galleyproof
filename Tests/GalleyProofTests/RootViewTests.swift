import AppKit
import Foundation
import SwiftUI
import XCTest

@testable import GalleyProof

@MainActor
final class RootViewTests: XCTestCase {
  func testDocumentChromeResizesWithoutReplacingTheLiveEditorOrHistory() async throws {
    let fixture = try WindowFixture(names: ["owner--repo--issue-1--body.md"])
    defer { fixture.remove() }
    let url = fixture.url(fixture.names[0])
    let tab = DocumentTab(fileURL: url)
    defer { tab.prepareForClose() }
    try "Saved title\n\nSaved body".write(to: url, atomically: true, encoding: .utf8)
    tab.forceRefresh()
    let versions = tab.versions.map(\.id)
    let webView = tab.webView
    let container = tab.findContainer
    let host = NSHostingView(rootView: DocumentView(tab: tab))
    host.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)
    host.layoutSubtreeIfNeeded()
    try await waitForDocument(tab, "typeof window.renderSource === 'function'")
    tab.setDisplayMode(.edit)
    try await waitForDocument(tab, "!document.getElementById('raw-source').readOnly")
    _ = try await webView.evaluateJavaScript(
      """
      (() => {
        const source = document.getElementById('raw-source');
        window.retainedEditor = source;
        source.value = 'Private title\\n\\n' + 'Keep this text\\n'.repeat(150);
        source.setSelectionRange(3, 9);
        source.scrollTop = 100;
        return true;
      })()
      """)
    _ = try await tab.liveDirtyState()

    for size in [
      NSSize(width: 620, height: 420), NSSize(width: 380, height: 520),
      NSSize(width: 1000, height: 700),
    ] {
      host.setFrameSize(size)
      host.layoutSubtreeIfNeeded()
      try await Task.sleep(for: .milliseconds(40))
      host.layoutSubtreeIfNeeded()
      XCTAssertNil(host.window)  // No test window, focus change, or synthetic OS input.
      XCTAssertNotNil(container.superview)
      XCTAssertTrue(tab.webView === webView)
      XCTAssertTrue(tab.findContainer === container)
      XCTAssertEqual(tab.versions.map(\.id), versions)
      XCTAssertGreaterThan(container.bounds.height, 80, "Reading surface at \(size)")
      XCTAssertLessThanOrEqual(container.bounds.width, size.width)
      let contentRect = container.convert(container.bounds, to: host)
      XCTAssertGreaterThanOrEqual(contentRect.minY, host.bounds.minY)
      XCTAssertLessThanOrEqual(contentRect.maxY, host.bounds.maxY)
      let retained = try await webView.evaluateJavaScript(
        "window.retainedEditor === document.getElementById('raw-source') && window.retainedEditor.value.startsWith('Private title') && window.retainedEditor.selectionStart === 3 && window.retainedEditor.selectionEnd === 9 && window.retainedEditor.scrollTop > 0"
      )
      XCTAssertEqual(retained as? Bool, true)
    }

    tab.managedPresentation = true
    try "External title\n\nChanged on disk".write(to: url, atomically: true, encoding: .utf8)
    tab.forceRefresh()
    host.setFrameSize(NSSize(width: 620, height: 420))
    host.layoutSubtreeIfNeeded()
    try await Task.sleep(for: .milliseconds(40))
    host.layoutSubtreeIfNeeded()
    XCTAssertTrue(tab.editConflict)
    XCTAssertFalse(tab.hasPendingPresentation)
    XCTAssertGreaterThan(
      container.bounds.height, 40, "Recovery keeps a reading surface at minimum size")
    try FileManager.default.removeItem(at: url)
    tab.forceRefresh()
    host.layoutSubtreeIfNeeded()
    try await Task.sleep(for: .milliseconds(40))
    host.layoutSubtreeIfNeeded()
    XCTAssertNotNil(tab.readError)
    XCTAssertGreaterThan(container.bounds.height, 40, "Read errors keep the editor reachable")
    let contentRect = container.convert(container.bounds, to: host)
    XCTAssertGreaterThanOrEqual(contentRect.minY, host.bounds.minY)
    XCTAssertLessThanOrEqual(contentRect.maxY, host.bounds.maxY)
    XCTAssertNil(host.window)
  }

  private func waitForDocument(_ tab: DocumentTab, _ script: String) async throws {
    for _ in 0..<200 {
      if (try? await tab.webView.evaluateJavaScript(script)) as? Bool == true { return }
      try await Task.sleep(for: .milliseconds(25))
    }
    XCTFail("Document WebKit condition timed out: \(script)")
    throw DocumentEditError.unavailable
  }

  func testOpeningDocumentsCreatesOneNativeTabGroupAndDeduplicatesPaths() async throws {
    let fixture = try WindowFixture(names: ["first.md", "second.md"])
    defer { fixture.remove() }
    let workspace = WorkspaceController(suppressWindowPresentation: true)
    defer { workspace.closeAll() }

    let first = workspace.open(fixture.url("first.md"), focus: false)
    let second = workspace.open(fixture.url("second.md"), focus: false)
    let duplicate = workspace.open(fixture.url("first.md"), focus: false)

    XCTAssertTrue(first === duplicate)
    XCTAssertEqual(workspace.controllers.count, 2)
    XCTAssertEqual(first.window?.tabGroup?.windows.count, 2)
    XCTAssertTrue(first.window?.tabGroup?.selectedWindow === second.window)
    XCTAssertTrue(workspace.controllers.allSatisfy(\.containsOwnWebView))
    for _ in 0..<50
    where workspace.controllers.contains(where: { $0.tab.webView.title != $0.fileURL.path }) {
      try await Task.sleep(for: .milliseconds(20))
    }
    let listing = workspace.handleControlRequest(ControlRequest(command: .list, path: nil))
    XCTAssertTrue(listing.tabs.allSatisfy { $0.contentAttached == true })
    XCTAssertTrue(listing.tabs.allSatisfy { $0.renderedPath == $0.path })
    XCTAssertEqual(listing.tabs.first(where: \.selected)?.path, second.fileURL.path)
  }

  func testPreferredSingletonWindowShowsANativeTabBar() async throws {
    let originalAutomaticTabbing = NSWindow.allowsAutomaticWindowTabbing
    defer { NSWindow.allowsAutomaticWindowTabbing = originalAutomaticTabbing }
    NSWindow.allowsAutomaticWindowTabbing = true
    let fixture = try WindowFixture(names: ["single.md"])
    defer { fixture.remove() }
    let workspace = WorkspaceController(suppressWindowPresentation: true)
    defer { workspace.closeAll() }

    let controller = workspace.open(fixture.url("single.md"))
    for _ in 0..<20 where controller.window?.tabGroup?.isTabBarVisible != true {
      try await Task.sleep(for: .milliseconds(20))
    }

    XCTAssertEqual(controller.window?.tabGroup?.isTabBarVisible, true)
    XCTAssertEqual(controller.window?.alphaValue, 0)
    XCTAssertEqual(controller.window?.isKeyWindow, false)
  }

  func testUpdatedBodyTitleRefreshesTheNativeWindowTitle() async throws {
    let fixture = try WindowFixture(names: ["owner--repo--issue-1--body.md"])
    defer { fixture.remove() }
    let fileURL = fixture.url("owner--repo--issue-1--body.md")
    try "First title\n\nBody".write(to: fileURL, atomically: true, encoding: .utf8)
    let workspace = WorkspaceController(suppressWindowPresentation: true)
    defer { workspace.closeAll() }
    let controller = workspace.open(fileURL, focus: false)

    try "Second title\n\nBody".write(to: fileURL, atomically: true, encoding: .utf8)
    controller.tab.forceRefresh()
    for _ in 0..<20 where controller.window?.title != "Second title" {
      try await Task.sleep(for: .milliseconds(20))
    }

    XCTAssertEqual(controller.window?.title, "Second title")
    XCTAssertEqual(controller.window?.tab.title, "Second title")
  }

  func testDuplicateBaseTitlesIncludeDistinctParentDirectories() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("galley-duplicate-titles-\(UUID().uuidString)", isDirectory: true)
    let firstDirectory = root.appendingPathComponent("drafts", isDirectory: true)
    let secondDirectory = root.appendingPathComponent("investigations", isDirectory: true)
    try FileManager.default.createDirectory(at: firstDirectory, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: secondDirectory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let firstURL = firstDirectory.appendingPathComponent("same-name.md")
    let secondURL = secondDirectory.appendingPathComponent("same-name.md")
    try "First content".write(to: firstURL, atomically: true, encoding: .utf8)
    try "Second content".write(to: secondURL, atomically: true, encoding: .utf8)
    let workspace = WorkspaceController(suppressWindowPresentation: true)
    defer { workspace.closeAll() }

    let first = workspace.open(firstURL, focus: false)
    let second = workspace.open(secondURL, focus: false)

    XCTAssertEqual(first.window?.title, "same-name — drafts")
    XCTAssertEqual(first.window?.tab.title, "same-name — drafts")
    XCTAssertEqual(second.window?.title, "same-name — investigations")
    XCTAssertEqual(second.window?.tab.title, "same-name — investigations")
  }

  func testReopenClosedTabsRestoresGroupOrderInLastClosedFirstOrder() throws {
    let fixture = try WindowFixture(names: ["first.md", "second.md", "third.md"])
    defer { fixture.remove() }
    let workspace = WorkspaceController(suppressWindowPresentation: true)
    defer { workspace.closeAll() }
    let first = workspace.open(fixture.url("first.md"), focus: false)
    let second = workspace.open(fixture.url("second.md"), focus: false)
    let third = workspace.open(fixture.url("third.md"), focus: false)

    second.window?.performClose(nil)
    first.window?.performClose(nil)
    XCTAssertEqual(workspace.controllers.count, 1)
    XCTAssertTrue(workspace.reopenClosedTab())
    XCTAssertEqual(
      third.window?.tabGroup?.windows.compactMap(\.representedURL?.path),
      [fixture.url("first.md").path, fixture.url("third.md").path]
    )
    XCTAssertTrue(workspace.reopenClosedTab())
    XCTAssertEqual(
      third.window?.tabGroup?.windows.compactMap(\.representedURL?.path),
      [
        fixture.url("first.md").path, fixture.url("second.md").path,
        fixture.url("third.md").path,
      ]
    )
    XCTAssertEqual(workspace.session().windows[0].selectedFilePath, fixture.url("second.md").path)
    XCTAssertFalse(workspace.reopenClosedTab())
  }

  func testReopenFinalWindowAndSkipMissingOrAlreadyOpenFiles() throws {
    let fixture = try WindowFixture(names: ["first.md", "second.md", "third.md"])
    defer { fixture.remove() }
    let workspace = WorkspaceController(suppressWindowPresentation: true)
    defer { workspace.closeAll() }
    let first = workspace.open(fixture.url("first.md"), focus: false)
    first.window?.performClose(nil)
    XCTAssertTrue(workspace.isEmpty)
    XCTAssertTrue(workspace.reopenClosedTab())
    XCTAssertEqual(workspace.session().openFilePaths, [fixture.url("first.md").path])

    let missing = workspace.open(fixture.url("second.md"), focus: false)
    missing.window?.performClose(nil)
    try FileManager.default.removeItem(at: fixture.url("second.md"))
    let duplicate = workspace.open(fixture.url("third.md"), focus: false)
    duplicate.window?.performClose(nil)
    workspace.open(fixture.url("third.md"), focus: false)
    XCTAssertFalse(workspace.canReopenClosedTab)
    XCTAssertFalse(workspace.reopenClosedTab())
    XCTAssertEqual(
      Set(workspace.session().openFilePaths),
      [fixture.url("first.md").path, fixture.url("third.md").path])
  }

  func testReopenSkipsInvalidRecentTabsAndUsesOlderClosure() throws {
    let fixture = try WindowFixture(names: ["first.md", "second.md", "third.md"])
    defer { fixture.remove() }
    let workspace = WorkspaceController(suppressWindowPresentation: true)
    defer { workspace.closeAll() }
    workspace.open(fixture.url("first.md"), focus: false).window?.performClose(nil)
    workspace.open(fixture.url("second.md"), focus: false).window?.performClose(nil)
    try FileManager.default.removeItem(at: fixture.url("second.md"))
    workspace.open(fixture.url("third.md"), focus: false).window?.performClose(nil)
    workspace.open(fixture.url("third.md"), focus: false)

    XCTAssertTrue(workspace.canReopenClosedTab)
    XCTAssertTrue(workspace.reopenClosedTab())
    XCTAssertTrue(workspace.controllers.contains { $0.fileURL == fixture.url("first.md") })
    XCTAssertFalse(workspace.canReopenClosedTab)
  }

  func testReopeningDetachedSingletonRestoresSeparateWindow() throws {
    let fixture = try WindowFixture(names: ["first.md", "second.md"])
    defer { fixture.remove() }
    let workspace = WorkspaceController(suppressWindowPresentation: true)
    defer { workspace.closeAll() }
    workspace.open(fixture.url("first.md"), focus: false)
    let second = workspace.open(fixture.url("second.md"), focus: false)
    second.window?.moveTabToNewWindow(nil)
    XCTAssertEqual(workspace.session().windows.count, 2)
    let frame = second.window?.frame
    second.window?.performClose(nil)
    XCTAssertTrue(workspace.reopenClosedTab())
    XCTAssertEqual(workspace.session().windows.count, 2)
    XCTAssertEqual(
      workspace.controllers.first { $0.fileURL == fixture.url("second.md") }?.window?.frame,
      frame
    )
  }

  func testNativeMergeAllWindowsRecombinesDetachedGroups() async throws {
    let originalAutomaticTabbing = NSWindow.allowsAutomaticWindowTabbing
    defer { NSWindow.allowsAutomaticWindowTabbing = originalAutomaticTabbing }
    NSWindow.allowsAutomaticWindowTabbing = true

    let fixture = try WindowFixture(names: ["first.md", "second.md"])
    defer { fixture.remove() }
    let workspace = WorkspaceController(suppressWindowPresentation: true)
    defer { workspace.closeAll() }

    workspace.open(fixture.url("first.md"), focus: false)
    let second = workspace.open(fixture.url("second.md"))
    second.window?.moveTabToNewWindow(nil)
    for _ in 0..<20 where workspace.session().windows.count != 2 {
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTAssertEqual(workspace.session().windows.count, 2)

    second.window?.mergeAllWindows(nil)
    for _ in 0..<20 where workspace.session().windows.count != 1 {
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTAssertEqual(workspace.session().windows.count, 1)
  }

  func testNativeMoveTabToNewWindowCreatesASecondSessionGroup() async throws {
    let originalAutomaticTabbing = NSWindow.allowsAutomaticWindowTabbing
    defer { NSWindow.allowsAutomaticWindowTabbing = originalAutomaticTabbing }
    NSWindow.allowsAutomaticWindowTabbing = true

    let fixture = try WindowFixture(names: ["first.md", "second.md", "third.md"])
    defer { fixture.remove() }
    let workspace = WorkspaceController(suppressWindowPresentation: true)
    defer { workspace.closeAll() }

    workspace.open(fixture.url("first.md"), focus: false)
    let second = workspace.open(fixture.url("second.md"), focus: false)
    workspace.open(fixture.url("second.md"))
    second.window?.moveTabToNewWindow(nil)

    for _ in 0..<20 where workspace.session().windows.count != 2 {
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTAssertEqual(workspace.session().windows.count, 2)
    for _ in 0..<20 where second.window?.tabGroup?.isTabBarVisible != true {
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTAssertEqual(second.window?.tabGroup?.isTabBarVisible, true)

    let listing = workspace.handleControlRequest(ControlRequest(command: .list, path: nil))
    XCTAssertEqual(Set(listing.tabs.map(\.window)), [1, 2])
    XCTAssertTrue(listing.tabs.allSatisfy { $0.contentAttached == true })

    workspace.open(fixture.url("third.md"), focus: false)
    let groups = workspace.session().windows.map(\.openFilePaths)
    XCTAssertTrue(groups.contains([fixture.url("second.md").path, fixture.url("third.md").path]))
  }
}

private struct WindowFixture: Sendable {
  let root: URL
  let names: [String]

  init(names: [String]) throws {
    self.names = names
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("galley-windows-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    for name in names {
      try "# \(name)".write(
        to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }
  }

  func url(_ name: String) -> URL {
    root.appendingPathComponent(name).canonicalFileURL
  }

  func remove() {
    try? FileManager.default.removeItem(at: root)
  }
}
