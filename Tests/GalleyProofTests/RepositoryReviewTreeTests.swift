import AppKit
import Foundation
import SwiftUI
import WebKit
import XCTest

@testable import GalleyProof

@MainActor
final class RepositoryReviewTreeTests: XCTestCase {
  private let firstFile = "Sources/Viewer/One.swift"
  private let secondFile = "Sources/Viewer/Two.swift"
  private let testFile = "Tests/ViewerTests/OneTests.swift"

  func testCompactFoldersGitBadgesSelectionAndKeyboardCollapse() async throws {
    let git = try fixture()
    defer { git.remove() }
    let view = try TreeViewFixture(root: git.root)
    defer { view.close() }
    view.model.refresh()
    try await wait(view.model.webView, "return row('Sources/Viewer/One.swift') != null")
    let compact =
      try await evaluate(
        view.model.webView,
        "return row('Sources/') == null && row('Sources/Viewer/').getAttribute('aria-expanded') === 'true'"
      ) as? Bool
    let modified =
      try await evaluate(
        view.model.webView,
        "return row('Sources/Viewer/One.swift').getAttribute('data-item-git-status')") as? String
    let untracked =
      try await evaluate(
        view.model.webView, "return row('Web/src/new.ts').getAttribute('data-item-git-status')")
      as? String
    XCTAssertEqual(compact, true)
    XCTAssertEqual(modified, "modified")
    XCTAssertEqual(untracked, "untracked")
    _ = try await evaluate(
      view.model.webView, "row('Sources/Viewer/Two.swift').click(); return true")
    try await waitUntil { view.model.selectedPath == self.secondFile && !view.model.isLoadingFile }
    try await wait(
      view.model.webView,
      "return document.querySelector('diffs-container')?.shadowRoot?.textContent.includes('two changed') === true"
    )
    _ = try await evaluate(
      view.model.webView,
      "row('Sources/Viewer/Two.swift').dispatchEvent(new PointerEvent('pointerover', {bubbles:true, composed:true})); return true"
    )
    let title =
      try await evaluate(view.model.webView, "return row('Sources/Viewer/Two.swift').title")
      as? String
    XCTAssertEqual(title, secondFile)
    view.model.addNote()
    try view.model.endComposing(
      try XCTUnwrap(view.model.composingNoteID), captured: "Check this file")
    try await wait(
      view.model.webView,
      """
      const file = row('Sources/Viewer/Two.swift');
      return file?.querySelector('[data-item-section=decoration]')?.textContent.replace(/[^0-9]/g, '') === '1' &&
        file.getAttribute('aria-description')?.endsWith(' · 1 note') === true;
      """)
    _ = try await evaluate(
      view.model.webView,
      "const folder=row('Tests/ViewerTests/'); folder.focus(); folder.dispatchEvent(new KeyboardEvent('keydown', {key:'ArrowLeft', bubbles:true, composed:true})); return true"
    )
    try await wait(
      view.model.webView,
      "return row('Tests/ViewerTests/')?.getAttribute('aria-expanded') === 'false'")
    XCTAssertEqual(view.model.selectedPath, secondFile)
    let draggable =
      try await evaluate(view.model.webView, "return row('Sources/Viewer/Two.swift').draggable")
      as? Bool
    XCTAssertEqual(draggable, false)
    _ = try await evaluate(
      view.model.webView,
      "const input=document.getElementById('review-file-filter'); input.value='One.swift'; input.dispatchEvent(new Event('input', {bubbles:true})); return true"
    )
    try await wait(
      view.model.webView,
      "return row('Sources/Viewer/One.swift') != null && row('Sources/Viewer/Two.swift') == null")
    _ = try await evaluate(
      view.model.webView, "row('Sources/Viewer/One.swift').click(); return true")
    try await waitUntil { view.model.selectedPath == self.firstFile }
    try await wait(
      view.model.webView,
      "return document.getElementById('review-file-filter').value === '' && row('Sources/Viewer/Two.swift') != null"
    )
    XCTAssertNil(view.model.error)
  }

  func testFoldsAndFilterSurvivePathReplacementAndEmptyComparisons() async throws {
    let git = try fixture()
    defer { git.remove() }
    let view = try TreeViewFixture(root: git.root)
    defer { view.close() }
    view.model.refresh()
    try await wait(view.model.webView, "return row('Tests/ViewerTests/OneTests.swift') != null")
    _ = try await evaluate(view.model.webView, "row('Tests/ViewerTests/').click(); return true")
    try await wait(
      view.model.webView,
      "return row('Tests/ViewerTests/')?.getAttribute('aria-expanded') === 'false'")
    applyScope(.staged, to: view.model)
    try await waitUntil { !view.model.isLoading && view.model.comparison?.files.isEmpty == true }
    try await wait(
      view.model.webView, "return !document.getElementById('review-tree-empty').hidden")
    applyScope(.uncommitted, to: view.model)
    try await wait(view.model.webView, "return row('Sources/Viewer/One.swift') != null")
    try await wait(
      view.model.webView,
      "return row('Tests/ViewerTests/')?.getAttribute('aria-expanded') === 'false'")
    _ = try await evaluate(
      view.model.webView,
      "const input=document.getElementById('review-file-filter'); input.value='Two'; input.dispatchEvent(new Event('input', {bubbles:true})); return true"
    )
    try await wait(
      view.model.webView,
      "return row('Sources/Viewer/Two.swift') != null && row('Sources/Viewer/One.swift') == null")
    try git.write("Sources/Viewer/Third.swift", "new file\n")
    view.model.refresh()
    try await waitUntil {
      !view.model.isLoading
        && view.model.comparison?.files.contains(where: { $0.path.hasSuffix("Third.swift") })
          == true
    }
    try await wait(
      view.model.webView,
      "return document.getElementById('review-file-filter').value === 'Two' && row('Sources/Viewer/Two.swift') != null && row('Sources/Viewer/Third.swift') == null"
    )
    applyScope(.staged, to: view.model)
    try await waitUntil { !view.model.isLoading && view.model.comparison?.files.isEmpty == true }
    applyScope(.uncommitted, to: view.model)
    try await wait(
      view.model.webView,
      "return document.getElementById('review-file-filter').value === 'Two' && row('Sources/Viewer/Two.swift') != null && row('Sources/Viewer/One.swift') == null"
    )
    _ = try await evaluate(
      view.model.webView,
      "const input=document.getElementById('review-file-filter'); input.value=''; input.dispatchEvent(new Event('input', {bubbles:true})); return true"
    )
    try await wait(
      view.model.webView,
      "return row('Tests/ViewerTests/')?.getAttribute('aria-expanded') === 'false' && row('Sources/Viewer/Third.swift') != null"
    )
    _ = try await evaluate(view.model.webView, "row('Sources/Viewer/').click(); return true")
    try await wait(
      view.model.webView, "return row('Sources/Viewer/')?.getAttribute('aria-expanded') === 'false'"
    )
    try git.write("Web/src/extra.ts", "extra\n")
    view.model.refresh()
    try await waitUntil {
      !view.model.isLoading
        && view.model.comparison?.files.contains(where: { $0.path == "Web/src/extra.ts" }) == true
    }
    try await wait(
      view.model.webView, "return row('Sources/Viewer/')?.getAttribute('aria-expanded') === 'false'"
    )
    view.model.selectFile(testFile)
    try await wait(
      view.model.webView,
      "return row('Tests/ViewerTests/OneTests.swift')?.getAttribute('aria-selected') === 'true'")
    XCTAssertEqual(view.model.selectedPath, testFile)
    XCTAssertNil(view.model.error)
  }

  func testStaleAndUnlistedSelectionsCannotReadAnotherFile() async throws {
    let git = try fixture()
    defer { git.remove() }
    let view = try TreeViewFixture(root: git.root)
    defer { view.close() }
    view.model.refresh()
    try await wait(view.model.webView, "return row('Sources/Viewer/One.swift') != null")
    let generationValue =
      try await evaluate(
        view.model.webView,
        "return Number(document.getElementById('review-tree-panel').dataset.generation)") as? Int
    let generation = try XCTUnwrap(generationValue)
    view.model.selectTreeFile("README.md", generation: generation)
    view.model.selectTreeFile("../outside", generation: generation)
    XCTAssertEqual(view.model.selectedPath, firstFile)
    view.model.refresh()
    try await waitUntil { !view.model.isLoading && !view.model.isLoadingFile }
    view.model.selectTreeFile(secondFile, generation: generation)
    XCTAssertEqual(view.model.selectedPath, firstFile)
    view.model.showAllFiles = true
    try await wait(view.model.webView, "return row('README.md') != null")
    _ = try await evaluate(view.model.webView, "row('README.md').click(); return true")
    try await waitUntil { view.model.selectedPath == "README.md" && !view.model.isLoadingFile }
    try await wait(
      view.model.webView,
      "return document.querySelector('diffs-container')?.shadowRoot?.textContent.includes('unchanged context') === true"
    )
    XCTAssertNil(view.model.error)
  }

  func testUnusualPathsFilteringAndSidebarResize() async throws {
    let git = try fixture()
    defer { git.remove() }
    let unusual = "Sources/Viewer/space ' <tag>\\name\nfile.swift"
    try git.write(unusual, "unusual path\n")
    let pathJSON = String(data: try JSONEncoder().encode(unusual), encoding: .utf8)!
    let view = try TreeViewFixture(root: git.root)
    defer { view.close() }
    view.model.refresh()
    try await wait(view.model.webView, "return row(\(pathJSON)) != null")
    _ = try await evaluate(view.model.webView, "row(\(pathJSON)).click(); return true")
    try await waitUntil { view.model.selectedPath == unusual && !view.model.isLoadingFile }
    let escaped =
      try await evaluate(view.model.webView, "return tree.querySelector('tag') == null") as? Bool
    XCTAssertEqual(escaped, true)
    _ = try await evaluate(
      view.model.webView,
      "const input=document.getElementById('review-file-filter'); input.value='no such file'; input.dispatchEvent(new Event('input', {bubbles:true})); return true"
    )
    try await wait(
      view.model.webView,
      "return !document.getElementById('review-tree-empty').hidden && document.getElementById('review-tree-empty').textContent === 'No matching files.'"
    )
    _ = try await evaluate(
      view.model.webView,
      "const input=document.getElementById('review-file-filter'); input.dispatchEvent(new KeyboardEvent('keydown', {key:'Escape', bubbles:true})); return true"
    )
    try await wait(
      view.model.webView,
      "return row(\(pathJSON)) != null && document.getElementById('review-tree-empty').hidden")
    let widthValue =
      try await evaluate(
        view.model.webView,
        "return document.getElementById('review-tree-panel').getBoundingClientRect().width")
      as? Double
    let width = try XCTUnwrap(widthValue)
    _ = try await evaluate(
      view.model.webView,
      "document.getElementById('review-tree-divider').dispatchEvent(new KeyboardEvent('keydown', {key:'ArrowLeft', bubbles:true})); return true"
    )
    let resizedValue =
      try await evaluate(
        view.model.webView,
        "return document.getElementById('review-tree-panel').getBoundingClientRect().width")
      as? Double
    let resized = try XCTUnwrap(resizedValue)
    XCTAssertEqual(resized, width - 16, accuracy: 1)
    XCTAssertNil(view.model.error)
  }

  func testLargeTreeIsVirtualizedAndConflictDecorationUpdates() async throws {
    let git = try fixture()
    defer { git.remove() }
    let view = try TreeViewFixture(root: git.root)
    defer { view.close() }
    view.model.refresh()
    try await wait(view.model.webView, "return row('Sources/Viewer/One.swift') != null")
    _ = try await evaluate(
      view.model.webView,
      "const files=Array.from({length:2000}, (_,i)=>({path:`src/file-${String(i).padStart(4,'0')}.txt`,status:'M'})); window.renderReviewTree({generation:42,files,loading:false}); return true"
    )
    try await wait(view.model.webView, "return row('src/file-0000.txt') != null")
    let countValue =
      try await evaluate(
        view.model.webView, "return tree.querySelectorAll('[role=treeitem]').length") as? Int
    let count = try XCTUnwrap(countValue)
    XCTAssertLessThan(count, 100)
    _ = try await evaluate(
      view.model.webView,
      "window.renderReviewTree({generation:43,files:[{path:'src/file-0000.txt',status:'U'}],loading:false}); return true"
    )
    try await wait(
      view.model.webView, "return row('src/file-0000.txt')?.textContent.includes('U') === true")
    _ = try await evaluate(
      view.model.webView,
      "window.renderReviewTree({generation:44,files:[{path:'src/file-0000.txt',status:'M'}],loading:false}); return true"
    )
    try await wait(
      view.model.webView,
      "return row('src/file-0000.txt')?.getAttribute('data-item-git-status') === 'modified' && !row('src/file-0000.txt').textContent.includes('U')"
    )
    _ = try await evaluate(
      view.model.webView,
      "window.renderReviewTree({generation:45,files:[{path:'src/file-0000.txt',status:'U'}],loading:false}); return true"
    )
    try await wait(
      view.model.webView, "return row('src/file-0000.txt')?.textContent.includes('U') === true")
    XCTAssertNil(view.model.error)
  }

  func testFileDirectoryReplacementsKeepBothSidesSelectable() async throws {
    let git = try fixture()
    defer { git.remove() }
    try git.write("swap", "old file contents\n")
    try git.commit("before type change")
    try FileManager.default.removeItem(at: git.root.appendingPathComponent("swap"))
    try git.write("swap/child.txt", "new child contents\n")
    let view = try TreeViewFixture(root: git.root)
    defer { view.close() }
    view.model.refresh()
    try await wait(
      view.model.webView,
      "return row('swap/child.txt') != null && document.querySelector('[data-review-file-path=swap]') != null"
    )
    _ = try await evaluate(view.model.webView, "row('swap/child.txt').click(); return true")
    try await waitUntil { view.model.selectedPath == "swap/child.txt" && !view.model.isLoadingFile }
    _ = try await evaluate(
      view.model.webView,
      "document.querySelector('[data-review-file-path=swap]').click(); return true")
    try await waitUntil { view.model.selectedPath == "swap" && !view.model.isLoadingFile }
    try await wait(
      view.model.webView,
      "return document.querySelector('diffs-container')?.shadowRoot?.textContent.includes('old file contents') === true"
    )
    try git.commit("directory version")
    view.model.showingComparisonEditor = true
    view.model.comparisonDraft.scope = .custom
    view.model.comparisonDraft.base = "HEAD"
    view.model.comparisonDraft.target = "HEAD~1"
    view.model.applyComparisonDraft()
    try await wait(
      view.model.webView,
      "return document.querySelector('[data-review-file-path=swap]')?.getAttribute('data-status') === 'A' && row('swap/child.txt')?.getAttribute('data-item-git-status') === 'deleted'"
    )
    view.model.showAllFiles = true
    view.model.showingComparisonEditor = true
    view.model.comparisonDraft.base = "HEAD~1"
    view.model.applyComparisonDraft()
    try await wait(
      view.model.webView,
      "return document.getElementById('review-type-changes').hidden && row('swap')?.getAttribute('aria-selected') === 'true'"
    )
    XCTAssertNil(view.model.error)
  }

  private func applyScope(_ scope: GitReviewScope, to model: RepositoryReviewModel) {
    model.showingComparisonEditor = true
    model.comparisonDraft.scope = scope
    model.applyComparisonDraft()
  }

  private func fixture() throws -> GitReviewFixture {
    let git = try GitReviewFixture()
    try git.write(firstFile, "one original\n")
    try git.write(secondFile, "two original\n")
    try git.write(testFile, "test original\n")
    try git.write("README.md", "unchanged context\n")
    try git.commit("base")
    try git.write(firstFile, "one changed\n")
    try git.write(secondFile, "two changed\n")
    try git.write(testFile, "test changed\n")
    try git.write("Web/src/new.ts", "untracked\n")
    return git
  }

  private func treeScript(_ body: String) -> String {
    """
    (() => {
      const tree=document.querySelector('file-tree-container')?.shadowRoot;
      const row=(path)=>tree && [...tree.querySelectorAll('[role=treeitem]')].find(e=>e.getAttribute('data-item-path')===path && !e.hasAttribute('data-item-parked'));
      \(body)
    })()
    """
  }

  private func evaluate(_ webView: WKWebView, _ body: String) async throws -> Any? {
    try await webView.evaluateJavaScript(treeScript(body))
  }

  private func wait(
    _ webView: WKWebView, _ body: String, file: StaticString = #filePath, line: UInt = #line
  ) async throws {
    try await waitForJavaScript(webView, treeScript(body), file: file, line: line)
  }
}

@MainActor
struct TreeViewFixture {
  let model: RepositoryReviewModel
  let window: NSWindow

  init(root: URL, includeControls: Bool = false) throws {
    model = RepositoryReviewModel(
      repository: try GitReviewRepository.discover(at: root),
      store: ReviewMetadataStore(directory: root.appendingPathComponent(".git/review-test-state")))
    _ = NSApplication.shared
    window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700),
      styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    // Keep a layout host without displaying a window or intercepting user input.
    window.alphaValue = 0
    window.ignoresMouseEvents = true
    window.hasShadow = false
    window.isExcludedFromWindowsMenu = true
    if includeControls {
      let hosting = NSHostingController(
        rootView: RepositoryReviewView(model: model, presentation: WorkspacePresentationModel()))
      hosting.sizingOptions = []
      window.contentViewController = hosting
    } else {
      window.contentView = model.webView
    }
    window.orderBack(nil)
  }

  func close() {
    model.close()
    window.close()
  }
}
