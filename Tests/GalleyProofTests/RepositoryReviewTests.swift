import AppKit
import Foundation
import WebKit
import XCTest

@testable import GalleyProof

@MainActor
final class RepositoryReviewTests: XCTestCase {
  func testLaunchRequestsKeepReviewsSeparateFromMarkdown() throws {
    let request = try XCTUnwrap(
      ViewerLaunch.requests(arguments: ["viewer", "--review", "/tmp"]).first)
    XCTAssertEqual(request.command, .reviewOpen)
    XCTAssertEqual(request.focus, true)
    XCTAssertThrowsError(try ViewerLaunch.requests(arguments: ["viewer", "--review"]))
    XCTAssertThrowsError(
      try ViewerLaunch.requests(arguments: ["viewer", "--review", "/tmp", "extra"]))
    XCTAssertEqual(
      try ViewerLaunch.requests(arguments: ["viewer", "/tmp/a.md"]).first?.command, .open)
  }

  func testMetadataContainsOnlyReviewStateAndHasStableAnchorIdentity() throws {
    let fixture = try GitReviewFixture()
    defer { fixture.remove() }
    let store = ReviewMetadataStore(directory: fixture.root.appendingPathComponent("state"))
    let endpoint = GitReviewEndpoint(
      kind: .commit, revision: String(repeating: "a", count: 40), label: "base")
    let location = ReviewLocation(
      file: GitReviewFile(path: "test.swift", oldPath: nil, status: "M"),
      oldEndpoint: endpoint, newEndpoint: endpoint, contentDigest: "digest-only")
    let note = ReviewNote(
      location: location, side: "additions", start: 1, end: 3, body: "Explain this")
    var metadata = ReviewMetadata()
    metadata.notes = [note]
    metadata.explicitMode = true
    try store.save(metadata, root: fixture.root.path)
    let restored = try store.load(root: fixture.root.path)
    XCTAssertEqual(restored.notes, [note])
    XCTAssertEqual(restored.notes.first?.location.id, location.id)
    XCTAssertEqual(restored.explicitMode, true)
    let alias = GitReviewEndpoint(
      kind: .commit, revision: endpoint.revision, label: "another branch name")
    let aliasedLocation = ReviewLocation(
      file: location.file, oldEndpoint: alias, newEndpoint: alias,
      contentDigest: location.contentDigest)
    XCTAssertEqual(aliasedLocation, location)
    XCTAssertEqual(aliasedLocation.id, location.id)
    let saved = try String(contentsOf: store.url(for: fixture.root.path), encoding: .utf8)
    XCTAssertFalse(saved.contains("oldContent"))
    XCTAssertFalse(saved.contains("newContent"))
  }

  func testWebKitRendersDiffSelectionAnnotationsAndFullFileSearch() async throws {
    let fixture = try GitReviewFixture()
    defer { fixture.remove() }
    try fixture.write("sample.swift", "let value = 1\n")
    try fixture.commit("base")
    try fixture.write(
      "sample.swift", "let value = 2\n// </script><script>window.compromised = true</script>\n")
    let repository = try GitReviewRepository.discover(at: fixture.root)
    let store = ReviewMetadataStore(
      directory: fixture.root.appendingPathComponent(".git/review-test-state"))
    let model = RepositoryReviewModel(repository: repository, store: store)
    _ = NSApplication.shared
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700),
      styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.suppressTestPresentation()
    window.contentView = model.webView
    window.orderBack(nil)
    defer {
      model.close()
      window.close()
    }
    model.refresh()
    try await waitUntil { model.location != nil && !model.isLoadingFile }
    try await waitForJavaScript(
      model.webView,
      "document.querySelector('diffs-container')?.shadowRoot?.textContent.includes('let value') === true"
    )
    XCTAssertNil(model.error)
    let compromised =
      try await model.webView.evaluateJavaScript("window.compromised === true") as? Bool
    XCTAssertEqual(compromised, false)
    try await selectReviewLine(model.webView, side: "additions", line: 1)
    try await waitUntil { model.selectedRange?.start == 1 }
    model.addNote()
    model.updateComposedText(try XCTUnwrap(model.notes.first?.id), "Why this value?")
    model.endComposing(try XCTUnwrap(model.notes.first?.id))
    try await waitForJavaScript(
      model.webView,
      "document.querySelector('.review-annotation')?.textContent.includes('Why this value?') === true"
    )
    model.mode = "new"
    model.findQuery = "window.compromised"
    model.find()
    try await waitUntil { model.searchResult == "1 matching lines" }
    try await waitForReviewHighlight(model.webView, line: 2, containing: "window.compromised")
    XCTAssertTrue(try store.load(root: fixture.root.path).notes.isEmpty)
    XCTAssertEqual(model.notes.first?.body, "Why this value?")
    XCTAssertEqual(
      try String(contentsOf: fixture.root.appendingPathComponent("sample.swift"), encoding: .utf8),
      "let value = 2\n// </script><script>window.compromised = true</script>\n")
  }

  func testLongLinesWrapAcrossModesAndResizesWithoutChangingSourceLines() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    let prose = String(repeating: "A long prose line with spaces. ", count: 16)
    let token = "https://example.test/" + String(repeating: "unbroken", count: 45)
    let oldLines = ["Before: " + prose, token + "/before", "Last line"]
    let newLines = ["After: " + prose, token + "/after", "Last line"]
    try git.write("long.txt", oldLines.joined(separator: "\n") + "\n")
    try git.commit("Base")
    try git.write("long.txt", newLines.joined(separator: "\n") + "\n")
    let view = try TreeViewFixture(root: git.root)
    defer { view.close() }
    let model = view.model
    model.refresh()
    try await waitUntil { model.location != nil && !model.isLoadingFile }
    for width in [1100, 640, 1100] {
      view.window.setContentSize(NSSize(width: width, height: 700))
      try await waitForJavaScript(
        model.webView, "document.documentElement.clientWidth === \(width)")
      for mode in ["split", "unified", "old", "new"] {
        // An explicit choice keeps Split at narrow widths.
        model.chooseDisplayMode(mode)
        let selector =
          mode == "old" || mode == "new"
          ? "pre[data-file]" : "pre[data-diff-type='\(mode == "split" ? "split" : "single")']"
        let text = mode == "old" ? "Before:" : "After:"
        try await waitForJavaScript(
          model.webView,
          """
          (() => {
            const shadow = document.querySelector('diffs-container')?.shadowRoot;
            return !!shadow?.querySelector("\(selector)") && shadow.textContent.includes('\(text)');
          })()
          """)
        let result =
          try await model.webView.evaluateJavaScript(
            """
            (() => {
              const shadow = document.querySelector('diffs-container').shadowRoot;
              const pre = shadow.querySelector('pre');
              const lines = [...shadow.querySelectorAll('[data-content] [data-line]')];
              const long = lines.filter(line => /Before:|After:|https:/.test(line.textContent));
              const scrollable = [document.getElementById('review-code'), ...shadow.querySelectorAll('[data-code]')];
              return {
                wrap: pre.getAttribute('data-overflow'),
                wrapped: long.length > 0 && long.every(line => line.getBoundingClientRect().height > parseFloat(getComputedStyle(line).lineHeight) * 1.5),
                overflow: Math.max(...scrollable.map(node => node.scrollWidth - node.clientWidth)),
                texts: long.map(line => line.textContent.replace(/\\n$/, '')),
                numbers: long.map(line => Number(line.dataset.line))
              };
            })()
            """) as? [String: Any]
        let label = "\(mode), width \(width)"
        XCTAssertEqual(result?["wrap"] as? String, "wrap", label)
        XCTAssertEqual(result?["wrapped"] as? Bool, true, label)
        XCTAssertLessThanOrEqual(try XCTUnwrap(result?["overflow"] as? Int), 1, label)
        let expected = mode == "old" ? oldLines : mode == "new" ? newLines : oldLines + newLines
        XCTAssertEqual(
          Set(try XCTUnwrap(result?["texts"] as? [String])),
          Set(expected.filter { $0 != "Last line" }), label)
        XCTAssertEqual(Set(try XCTUnwrap(result?["numbers"] as? [Int])), [1, 2], label)
      }
    }
    model.findQuery = "/after"
    model.find()
    try await waitForReviewHighlight(model.webView, line: 2, containing: "/after")
    // Find never picks the comment target; without a selection the note is about the file.
    model.addNote()
    XCTAssertEqual(model.notes.last?.start, 0)
    XCTAssertNil(model.error)
  }

  func testPreparedFilesAndWorkerHighlightsAreReusedUntilRefresh() async throws {
    let fixture = try GitReviewFixture()
    defer { fixture.remove() }
    try fixture.write("a.swift", "let answer = 1\n")
    try fixture.write("b.swift", "let second = 1\n")
    try fixture.commit("base")
    try fixture.write("a.swift", "let answer = 2\n")
    try fixture.write("b.swift", "let second = 2\n")
    let view = try TreeViewFixture(root: fixture.root)
    defer { view.close() }
    let model = view.model
    model.refresh()
    try await waitForJavaScript(
      model.webView,
      "typeof window.reviewDiagnostics === 'function' && window.reviewDiagnostics().managerState === 'initialized' && window.reviewDiagnostics().diffCacheSize >= 2 && window.reviewDiagnostics().activeTasks === 0"
    )
    let before =
      try await model.webView.evaluateJavaScript("window.reviewDiagnostics()") as? [String: Any]
    XCTAssertEqual(before?["workersFailed"] as? Bool, false)
    XCTAssertEqual(before?["totalWorkers"] as? Int, 2)
    XCTAssertEqual(before?["patchHits"] as? Int, 2)
    let firstLocation = try XCTUnwrap(model.location)
    model.selectFile("b.swift")
    XCTAssertFalse(model.isLoadingFile)
    XCTAssertEqual(model.location?.file.path, "b.swift")
    try fixture.write("a.swift", "let answer = 3\n")
    model.selectFile("a.swift")
    XCTAssertFalse(model.isLoadingFile)
    XCTAssertEqual(model.location, firstLocation)
    try await waitForJavaScript(
      model.webView,
      "document.querySelector('diffs-container')?.shadowRoot?.textContent.includes('answer = 2') === true"
    )
    let after =
      try await model.webView.evaluateJavaScript("window.reviewDiagnostics()") as? [String: Any]
    XCTAssertEqual(after?["diffPreparations"] as? Int, before?["diffPreparations"] as? Int)
    model.refresh()
    try await waitUntil {
      !model.isLoading && !model.isLoadingFile && model.location != firstLocation
    }
    try await waitForJavaScript(
      model.webView,
      "document.querySelector('diffs-container')?.shadowRoot?.textContent.includes('answer = 3') === true"
    )
    XCTAssertNil(model.error)
  }

  func testFileMetadataDoesNotMoveOrResizeTheDiffViewport() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("plain.txt", "original\n")
    try git.write("mode.sh", "#!/bin/sh\nexit 0\n")
    try git.write("old-name.swift", "let renamed = true\n")
    try git.commit("base")
    try git.git(["config", "core.filemode", "true"])
    try git.write("plain.txt", "changed\n")
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o755], ofItemAtPath: git.root.appendingPathComponent("mode.sh").path)
    let renamed = "destination/" + String(repeating: "long-component-", count: 8) + "/renamed.swift"
    try FileManager.default.createDirectory(
      at: git.root.appendingPathComponent(renamed).deletingLastPathComponent(),
      withIntermediateDirectories: true)
    try git.git(["mv", "old-name.swift", renamed])
    try git.write("added.txt", "added\n")
    try git.git(["add", "added.txt"])
    let view = try TreeViewFixture(root: git.root, includeControls: true)
    defer { view.close() }
    view.model.refresh()
    try await waitUntil {
      !view.model.isLoading && view.model.location != nil
        && view.model.webView.window === view.window
    }

    func viewport(afterSelecting path: String) async throws -> NSRect {
      view.model.selectFile(path)
      try await waitUntil { view.model.location?.file.path == path && !view.model.isLoadingFile }
      // Allow observable updates to reach the native SwiftUI layout host.
      try await Task.sleep(for: .milliseconds(80))
      let host = try XCTUnwrap(view.window.contentView)
      host.layoutSubtreeIfNeeded()
      return host.convert(view.model.webView.bounds, from: view.model.webView)
    }

    for width in [CGFloat(1100), CGFloat(900)] {
      view.window.setContentSize(NSSize(width: width, height: 700))
      let baseline = try await viewport(afterSelecting: "plain.txt")
      XCTAssertNil(view.model.changeDetails)
      XCTAssertGreaterThan(baseline.height, 400)
      XCTAssertEqual(view.window.contentView?.bounds.width, width)
      for path in ["mode.sh", "added.txt", renamed, "plain.txt"] {
        let actual = try await viewport(afterSelecting: path)
        if path == "mode.sh" { XCTAssertEqual(view.model.changeDetails, "Mode 100644 → 100755") }
        if path == renamed {
          XCTAssertEqual(view.model.changeDetails, "old-name.swift → \(renamed)")
        }
        XCTAssertEqual(actual.minX, baseline.minX, accuracy: 0.5, path)
        XCTAssertEqual(actual.minY, baseline.minY, accuracy: 0.5, path)
        XCTAssertEqual(actual.width, baseline.width, accuracy: 0.5, path)
        XCTAssertEqual(actual.height, baseline.height, accuracy: 0.5, path)
      }
    }
    XCTAssertNil(view.model.error)
    XCTAssertEqual(view.window.alphaValue, 0)
    XCTAssertTrue(view.window.ignoresMouseEvents)
  }

  func testReviewWindowRestoresAnOpenNoteAfterClosing() async throws {
    try await checkReviewWindowRestoration(resize: false)
  }

  func testLocalDesktopReviewWindowKeepsItsInitialBoundsAndRestoresUserFrame() async throws {
    try await checkReviewWindowRestoration(resize: true)
  }

  private func checkReviewWindowRestoration(resize: Bool) async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("file.txt", "original\n")
    try git.commit("base")
    try git.write("file.txt", "changed\n")
    let repository = try GitReviewRepository.discover(at: git.root)
    let store = ReviewMetadataStore(
      directory: git.root.appendingPathComponent(".git/review-test-state"))
    let workspace = WorkspaceController(suppressWindowPresentation: true, reviewStore: store)
    defer { workspace.closeAllForShutdown() }
    let first = try await workspace.openReview(repository.root, focus: false)
    let firstWindow = try XCTUnwrap(first.window)
    firstWindow.orderBack(nil)
    defer { first.finishClosing() }
    let firstModel = try XCTUnwrap(first.model)
    try await waitUntil { !firstModel.isLoading && firstModel.location != nil }
    try await Task.sleep(for: .milliseconds(100))
    firstWindow.contentView?.layoutSubtreeIfNeeded()
    XCTAssertEqual(firstWindow.contentMinSize, ReviewWorkspaceWindow.minimumContentSize)
    var resized = firstWindow.frame
    if resize {
      let available = NSScreen.main?.visibleFrame ?? ReviewWorkspaceWindow.defaultFrame
      XCTAssertEqual(firstWindow.frame.width, min(1420, available.width), accuracy: 1)
      XCTAssertEqual(firstWindow.frame.height, min(900, available.height), accuracy: 1)
      XCTAssertGreaterThan(firstModel.webView.bounds.height, 400)
      resized.size.width = max(firstWindow.minSize.width, resized.width - 80)
      resized.size.height = max(firstWindow.minSize.height, resized.height - 60)
      resized.origin.x += 15
      resized.origin.y += 10
      firstWindow.setFrame(resized, display: false)
    }
    firstModel.addNote()
    firstModel.notes[0].body = "Retain this draft across window restoration"
    XCTAssertFalse(first.confirmClosing())  // The close transaction must capture the open note.
    let saved = first.session()
    first.close()
    try await waitUntil { first.isClosed && !workspace.hasPendingClose }
    XCTAssertNotNil(saved.frame)

    let restoredWorkspace = WorkspaceController(
      suppressWindowPresentation: true, reviewStore: store)
    defer { restoredWorkspace.closeAllForShutdown() }
    let second = restoredWorkspace.openWorkspace(saved, repository: repository)
    defer { second.finishClosing() }
    let secondWindow = try XCTUnwrap(second.window)
    let secondModel = try XCTUnwrap(second.model)
    try await waitUntil { !secondModel.isLoading && secondModel.location != nil }
    secondWindow.contentView?.layoutSubtreeIfNeeded()
    if resize {
      XCTAssertEqual(secondWindow.frame.minX, resized.minX, accuracy: 1)
      XCTAssertEqual(secondWindow.frame.minY, resized.minY, accuracy: 1)
      XCTAssertEqual(secondWindow.frame.width, resized.width, accuracy: 1)
      XCTAssertEqual(secondWindow.frame.height, resized.height, accuracy: 1)
    }
    XCTAssertEqual(secondModel.notes.first?.body, "Retain this draft across window restoration")
    XCTAssertFalse(secondWindow.isVisible)
  }

}
