import AppKit
import WebKit
import XCTest

@testable import GalleyProof

@MainActor
final class ReviewWindowTabsTests: XCTestCase {
  func testBackgroundOpenAndOuterNavigationRetainPrivateEditorsAndInnerSelection() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let active = NSApplication.shared.isActive
    let first = f.open("first")
    f.workspace.focusReview(first, activate: false)
    let document = try f.workspace.attachDraft(f.draft, to: first, role: .body)
    let editor = document.tab.webView
    let host = document.contentController
    try await waitForJavaScript(editor, "typeof window.renderSource === 'function'")
    document.tab.setDisplayMode(.edit)
    try await waitForJavaScript(editor, "!document.getElementById('raw-source').readOnly")
    _ = try await editor.evaluateJavaScript(
      """
      const source = document.getElementById('raw-source');
      source.value = 'Private unsaved text';
      source.dispatchEvent(new Event('input', {bubbles:true}));
      source.setSelectionRange(2, 8);
      true
      """)
    try await waitUntil { document.tab.hasUnsavedEdits }
    var selections: [NSWindow] = []
    let group = try XCTUnwrap(first.window?.tabGroup)
    let observation = group.observe(\.selectedWindow, options: [.new]) { _, change in
      MainActor.assumeIsolated {
        if let window = change.newValue ?? nil { selections.append(window) }
      }
    }
    let second = f.open("second")
    observation.invalidate()
    XCTAssertFalse(selections.contains { $0 === second.window })
    XCTAssertEqual(f.workspace.reviewGroups.map { $0.map(\.id) }, [["first", "second"]])
    XCTAssertTrue(f.workspace.activeReview === first)
    XCTAssertTrue(first.window?.tabGroup?.selectedWindow === first.window)
    XCTAssertEqual(second.window?.tab.title, "Review second")
    second.setTitle("Updated second")
    XCTAssertEqual(second.window?.tab.title, "Updated second")
    f.workspace.stepReview(backwards: false)
    XCTAssertTrue(f.workspace.activeReview === second)
    f.workspace.stepReview(backwards: true)
    XCTAssertTrue(f.workspace.activeReview === first)
    XCTAssertTrue(first.selectedDocument === document)
    XCTAssertTrue(document.tab.webView === editor)
    XCTAssertTrue(document.contentController === host)
    XCTAssertTrue(document.containsOwnWebView)
    let contents =
      try await editor.evaluateJavaScript("document.getElementById('raw-source').value") as? String
    let selection =
      try await editor.evaluateJavaScript(
        "[document.getElementById('raw-source').selectionStart, document.getElementById('raw-source').selectionEnd]"
      ) as? [Int]
    XCTAssertEqual(contents, "Private unsaved text")
    XCTAssertEqual(selection, [2, 8])
    XCTAssertTrue(document.tab.hasUnsavedEdits)
    let transaction = try XCTUnwrap(
      f.workspace.closeCoordinator.begin(
        documents: [document], workspaceIDs: [first.id]))
    let prepared = await transaction.prepare { _ in .cancel }
    XCTAssertFalse(prepared)
    f.workspace.closeCoordinator.end(transaction)
    XCTAssertEqual(f.workspace.reviewGroups.map { $0.map(\.id) }, [["first", "second"]])
    XCTAssertTrue(document.tab.hasUnsavedEdits)
    // A dirty outer tab cannot close silently; the clean sibling closes independently.
    first.close()
    XCTAssertFalse(first.isClosed)
    second.close()
    XCTAssertTrue(second.isClosed)
    XCTAssertFalse(document.isClosed)
    XCTAssertEqual(f.workspace.reviewGroups.map { $0.map(\.id) }, [["first"]])
    XCTAssertTrue(
      f.workspace.reviewBridge.controller.submittedBatches(workspaceID: first.id).isEmpty)
    assertInvisible(f.workspace)
    XCTAssertEqual(NSApplication.shared.isActive, active)
  }

  func testOneReviewPerWorktreeAndSeparateStandaloneDocumentGroups() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("file.txt", "base\n")
    try git.commit("base")
    let linked = git.root.appendingPathComponent("linked")
    _ = try git.git(["worktree", "add", "-b", "other-pr", linked.path])
    let f = try Fixture()
    defer { f.dispose() }
    let standalone = f.workspace.open(f.draft, focus: false)
    let first = try await f.workspace.openReview(git.root, focus: false)
    let again = try await f.workspace.openReview(git.root.appendingPathComponent("."), focus: false)
    let second = try await f.workspace.openReview(linked, focus: false)
    XCTAssertTrue(first === again)
    XCTAssertNotEqual(first.id, second.id)
    XCTAssertFalse(first.model === second.model)
    XCTAssertEqual(f.workspace.reviewGroups.count, 1)
    XCTAssertEqual(f.workspace.reviews.count, 2)
    XCTAssertFalse(standalone.window?.tabGroup === first.window?.tabGroup)
    XCTAssertNotEqual(standalone.window?.tabbingIdentifier, first.window?.tabbingIdentifier)
    XCTAssertEqual(first.window?.tab.toolTip, git.root.path)
    assertInvisible(f.workspace)
  }

  func testNativeReorderDetachAndSelectionAreObservedAndRestored() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let first = f.open("first")
    let second = f.open("second")
    let third = f.open("third")
    let body = try f.workspace.attachDraft(f.draft, to: first, role: .draft)
    f.workspace.focusReview(third, activate: false)
    f.workspace.detachReview(third)
    let group = try XCTUnwrap(first.window?.tabGroup)
    var snapshots: [ViewerSession] = []
    f.workspace.onStateChange = { snapshots.append(f.workspace.session()) }
    group.insertWindow(try XCTUnwrap(second.window), at: 0)
    group.selectedWindow = second.window
    let origin = NSScreen.main?.visibleFrame.origin ?? NSPoint(x: 100, y: 100)
    second.window?.setFrame(
      NSRect(x: origin.x + 90, y: origin.y + 90, width: 1200, height: 850), display: false)
    third.window?.setFrame(
      NSRect(x: origin.x + 130, y: origin.y + 120, width: 1000, height: 750), display: false)
    try await waitUntil {
      snapshots.last?.reviewWindows.first?.reviewIDs == ["second", "first"]
        && snapshots.last?.reviewWindows.first?.selectedReviewID == "second"
    }
    let saved = f.workspace.session()
    XCTAssertEqual(saved.reviewWindows.map(\.reviewIDs), [["second", "first"], ["third"]])
    XCTAssertEqual(saved.frontmostReviewID, "third")
    XCTAssertEqual(saved.reviews.first { $0.id == first.id }?.selectedDraftPath, body.fileURL.path)
    let encoded = try JSONEncoder().encode(saved)
    let decoded = try JSONDecoder().decode(ViewerSession.self, from: encoded)
    XCTAssertEqual(decoded, saved)
    f.workspace.closeAllForShutdown()
    let restored = f.newWorkspace()
    defer { restored.closeAllForShutdown() }
    restored.restore(decoded)
    XCTAssertEqual(restored.session().reviewWindows, saved.reviewWindows)
    XCTAssertEqual(restored.session().frontmostReviewID, saved.frontmostReviewID)
    XCTAssertEqual(restored.session().reviews, saved.reviews)
    let restoredFirst = try XCTUnwrap(restored.reviews["first"])
    XCTAssertEqual(restoredFirst.selectedDocument?.fileURL, f.draft)
    XCTAssertEqual(restored.reviews["third"]?.window?.tabGroup?.isTabBarVisible, true)
    restored.mergeReviewWindows()
    XCTAssertEqual(restored.reviewGroups.count, 1)
    XCTAssertEqual(restored.activeReview?.id, "third")
    assertInvisible(restored)
  }

  func testNativeTearOffWithoutControllerCommandIsPersisted() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let first = f.open("first")
    let second = f.open("second")
    var observed: ViewerSession?
    f.workspace.onStateChange = { observed = f.workspace.session() }
    // The same native membership mutation used by drag-out, without synthetic OS input.
    try XCTUnwrap(first.window?.tabGroup).removeWindow(try XCTUnwrap(second.window))
    try await waitUntil { observed?.reviewWindows.count == 2 }
    XCTAssertEqual(observed?.reviewWindows.map(\.reviewIDs), [["first"], ["second"]])
    XCTAssertEqual(second.window?.tabGroup?.isTabBarVisible, true)
    let third = f.open("third")
    f.workspace.focusReview(second, activate: false)
    let fourth = f.open("fourth")
    XCTAssertTrue(second.window?.tabGroup === fourth.window?.tabGroup)
    XCTAssertFalse(first.window?.tabGroup === fourth.window?.tabGroup)
    XCTAssertTrue(first.window?.tabGroup === third.window?.tabGroup)
    XCTAssertTrue(f.workspace.activeReview === second)
    assertInvisible(f.workspace)
  }

  func testLegacyWindowsStaySeparateAndMissingOrClosedReviewsAreNotDropped() throws {
    let f = try Fixture()
    defer { f.dispose() }
    let missing = f.root.appendingPathComponent("missing-checkout").path
    let legacy = Data(
      """
      {"windows":[],"reviews":[
        {"id":"documents","title":"Documents","drafts":[],"isOpen":true},
        {"root":"\(missing)","drafts":[],"isOpen":true},
        {"id":"closed","title":"Closed","drafts":[],"isOpen":false}
      ],"frontmostReviewID":"documents"}
      """.utf8)
    let saved = try JSONDecoder().decode(ViewerSession.self, from: legacy)
    f.workspace.restore(saved)
    XCTAssertEqual(f.workspace.reviewGroups.count, 2)
    XCTAssertEqual(f.workspace.reviews[missing]?.root?.path, missing)
    XCTAssertEqual(f.workspace.session().reviews.count, 3)
    XCTAssertNil(f.workspace.reviews["closed"])
    assertInvisible(f.workspace)
  }

  func testMenusSeparateReviewAndDocumentActionsAndClosingSelectsTheSurvivor() throws {
    let f = try Fixture()
    defer { f.dispose() }
    let app = NSApplication.shared
    let previousMenu = app.mainMenu
    let previousWindows = app.windowsMenu
    let previousTabbing = NSWindow.allowsAutomaticWindowTabbing
    defer {
      app.mainMenu = previousMenu
      app.windowsMenu = previousWindows
      NSWindow.allowsAutomaticWindowTabbing = previousTabbing
    }
    let delegate = AppDelegate(workspace: f.workspace)
    delegate.applicationWillFinishLaunching(
      Notification(name: NSApplication.willFinishLaunchingNotification, object: app))
    let first = f.open("first")
    let second = f.open("second")
    _ = try f.workspace.attachDraft(f.draft, to: first, role: .body)
    let menu = try XCTUnwrap(app.windowsMenu)
    let next = try XCTUnwrap(menu.items.first { $0.action == NSSelectorFromString("nextReview:") })
    let document = try XCTUnwrap(
      menu.items.first { $0.action == NSSelectorFromString("detachCurrentTab:") })
    let detach = try XCTUnwrap(
      menu.items.first { $0.action == NSSelectorFromString("detachReview:") })
    XCTAssertEqual(next.keyEquivalent, "\t")
    XCTAssertEqual(next.keyEquivalentModifierMask, [.control])
    XCTAssertTrue(delegate.validateMenuItem(next))
    XCTAssertTrue(delegate.validateMenuItem(document))
    XCTAssertEqual(document.title, "Detach Document to New Window")
    XCTAssertTrue(delegate.validateMenuItem(detach))
    menu.update()
    let event = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [.control], timestamp: 0,
        windowNumber: try XCTUnwrap(first.window).windowNumber, context: nil,
        characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48))
    // Dispatch only inside this suppressed fixture's menu; never post OS keyboard input.
    XCTAssertTrue(try XCTUnwrap(app.mainMenu).performKeyEquivalent(with: event))
    XCTAssertTrue(f.workspace.activeReview === second)
    XCTAssertFalse(delegate.validateMenuItem(document))
    let transaction = try XCTUnwrap(f.workspace.closeCoordinator.begin(documents: []))
    XCTAssertFalse(delegate.validateMenuItem(detach))
    f.workspace.closeCoordinator.end(transaction)
    app.sendAction(NSSelectorFromString("closeReviewWorkspace:"), to: delegate, from: nil)
    XCTAssertTrue(second.isClosed)
    XCTAssertTrue(f.workspace.activeReview === first)
    XCTAssertFalse(delegate.validateMenuItem(next))
    XCTAssertTrue(delegate.validateMenuItem(document))
    XCTAssertEqual(first.window?.tabGroup?.isTabBarVisible, true)
    let third = f.open("third")
    f.workspace.focusReview(third, activate: false)
    try XCTUnwrap(third.window?.standardWindowButton(.closeButton)).performClick(nil)
    XCTAssertTrue(third.isClosed)
    XCTAssertFalse(first.isClosed)
    XCTAssertTrue(f.workspace.activeReview === first)
    assertInvisible(f.workspace)
  }

  func testControlTabAtTheWindowBoundarySwitchesReviewsInsteadOfReachingTheEditor() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let active = NSApplication.shared.isActive
    let first = f.open("first")
    let second = f.open("second")
    let third = f.open("third")
    let document = try f.workspace.attachDraft(f.draft, to: first, role: .body)
    let window = try XCTUnwrap(first.window)
    let secondWindow = try XCTUnwrap(second.window)
    try await waitForJavaScript(document.tab.webView, "typeof window.renderSource === 'function'")
    document.tab.setDisplayMode(.edit)
    try await waitForJavaScript(
      document.tab.webView, "!document.getElementById('raw-source').readOnly")
    _ = try await document.tab.webView.evaluateJavaScript(
      """
      const source = document.getElementById('raw-source');
      source.value = 'Keep this unsaved text';
      source.dispatchEvent(new Event('input', {bubbles:true}));
      source.setSelectionRange(2, 8);
      true
      """)
    try await waitUntil { document.tab.hasUnsavedEdits }
    XCTAssertTrue(window.makeFirstResponder(document.tab.webView))
    let nativeEditor = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
    nativeEditor.string = "Keep native editor text"
    secondWindow.contentView?.addSubview(nativeEditor)
    XCTAssertTrue(secondWindow.makeFirstResponder(nativeEditor))
    // Both AppKit dispatch paths stay inside these suppressed fixtures. No OS input is posted.
    for keyEquivalent in [false, true] {
      let next = try tabEvent(window, modifiers: [.control, .capsLock])
      if keyEquivalent {
        XCTAssertTrue(window.performKeyEquivalent(with: next))
      } else {
        window.sendEvent(next)
      }
      XCTAssertTrue(f.workspace.activeReview === second)
      let previous = try tabEvent(secondWindow, modifiers: [.control, .shift])
      if keyEquivalent {
        XCTAssertTrue(secondWindow.performKeyEquivalent(with: previous))
      } else {
        secondWindow.sendEvent(previous)
      }
      XCTAssertTrue(f.workspace.activeReview === first)
      XCTAssertTrue(first.selectedDocument === document)
    }
    let transaction = try XCTUnwrap(
      f.workspace.closeCoordinator.begin(
        documents: [document], workspaceIDs: [first.id]))
    window.sendEvent(try tabEvent(window, modifiers: .control))
    XCTAssertTrue(f.workspace.activeReview === first)
    f.workspace.closeCoordinator.end(transaction)
    second.finishClosing()
    third.finishClosing()
    // With only one review, Control-Tab must not navigate the inner document tabs instead.
    window.sendEvent(try tabEvent(window, modifiers: .control))
    XCTAssertTrue(first.selectedDocument === document)
    let text =
      try await document.tab.webView.evaluateJavaScript(
        "document.getElementById('raw-source').value") as? String
    let selection =
      try await document.tab.webView.evaluateJavaScript(
        "[document.getElementById('raw-source').selectionStart, document.getElementById('raw-source').selectionEnd]"
      ) as? [Int]
    XCTAssertEqual(text, "Keep this unsaved text")
    XCTAssertEqual(selection, [2, 8])
    XCTAssertEqual(nativeEditor.string, "Keep native editor text")
    XCTAssertTrue(document.tab.hasUnsavedEdits)
    XCTAssertEqual(NSApplication.shared.isActive, active)
    assertInvisible(f.workspace)
  }

  private let otherControlTabModifiers: [NSEvent.ModifierFlags] = [
    [.control, .option], [.control, .command], [.control, .function],
  ]

  func testLocalDesktopModifiedTabsReachTheFirstResponder() throws {
    let f = try Fixture()
    defer { f.dispose() }
    let first = f.open("first")
    _ = f.open("second")
    let (window, probe) = try f.focusWithKeyProbe(first)
    for modifiers in otherControlTabModifiers {
      let count = probe.keyDowns
      window.sendEvent(try tabEvent(window, modifiers: modifiers))
      XCTAssertEqual(probe.keyDowns, count + 1, "Tab with modifiers: \(modifiers)")
    }
  }

  func testReviewShortcutLeavesOtherKeysAndOtherWindowsAlone() throws {
    let f = try Fixture()
    defer { f.dispose() }
    let first = f.open("first")
    let second = f.open("second")
    let (window, probe) = try f.focusWithKeyProbe(first)
    let secondWindow = try XCTUnwrap(second.window)
    for modifiers: NSEvent.ModifierFlags in [[], .shift] {
      let count = probe.keyDowns
      window.sendEvent(try tabEvent(window, modifiers: modifiers))
      XCTAssertEqual(probe.keyDowns, count + 1)
      XCTAssertTrue(f.workspace.activeReview === first)
    }
    // AppKit may consume these before keyDown, but they must never switch reviews.
    for modifiers in otherControlTabModifiers {
      window.sendEvent(try tabEvent(window, modifiers: modifiers))
      XCTAssertTrue(f.workspace.activeReview === first)
    }
    let unrelated = try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: .control, timestamp: 0,
        windowNumber: window.windowNumber, context: nil, characters: "a",
        charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0))
    let count = probe.keyDowns
    window.sendEvent(unrelated)
    XCTAssertEqual(probe.keyDowns, count + 1)
    window.sendEvent(try tabEvent(secondWindow, modifiers: .control))
    XCTAssertTrue(f.workspace.activeReview === first)
    // An inactive review cannot turn an event into a command on the active review.
    secondWindow.sendEvent(try tabEvent(secondWindow, modifiers: .control))
    XCTAssertTrue(f.workspace.activeReview === first)
    assertInvisible(f.workspace)
  }

  private func tabEvent(_ window: NSWindow, modifiers: NSEvent.ModifierFlags) throws -> NSEvent {
    let character = modifiers.contains(.shift) ? "\u{19}" : "\t"
    return try XCTUnwrap(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
        windowNumber: window.windowNumber, context: nil, characters: character,
        charactersIgnoringModifiers: character, isARepeat: false, keyCode: 48))
  }

  private final class KeyEventProbe: NSView {
    var keyDowns = 0
    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with event: NSEvent) { keyDowns += 1 }
  }

  private func assertInvisible(
    _ workspace: WorkspaceController, file: StaticString = #filePath, line: UInt = #line
  ) {
    for review in workspace.reviews.values {
      XCTAssertEqual(review.window?.alphaValue, 0, file: file, line: line)
      XCTAssertEqual(review.window?.ignoresMouseEvents, true, file: file, line: line)
      XCTAssertEqual(review.window?.isKeyWindow, false, file: file, line: line)
    }
  }

  private func waitUntil(_ condition: @escaping @MainActor () -> Bool) async throws {
    for _ in 0..<200 {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTFail("Timed out waiting for review tabs")
    throw CocoaError(.coderReadCorrupt)
  }

  private func waitForJavaScript(_ webView: WKWebView, _ source: String) async throws {
    for _ in 0..<200 {
      if (try? await webView.evaluateJavaScript(source)) as? Bool == true { return }
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTFail("Timed out waiting for editor")
    throw CocoaError(.coderReadCorrupt)
  }

  @MainActor
  private final class Fixture {
    let root: URL
    let draft: URL
    let workspace: WorkspaceController
    init() throws {
      root =
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        .canonicalFileURL
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      draft = root.appendingPathComponent("draft.md")
      try "Draft".write(to: draft, atomically: true, encoding: .utf8)
      workspace = WorkspaceController(
        suppressWindowPresentation: true,
        reviewStore: ReviewMetadataStore(directory: root.appendingPathComponent("metadata")))
    }
    func newWorkspace() -> WorkspaceController {
      WorkspaceController(
        suppressWindowPresentation: true,
        reviewStore: ReviewMetadataStore(directory: root.appendingPathComponent("metadata")))
    }
    func open(_ id: String) -> ReviewWorkspaceWindow {
      workspace.openWorkspace(
        ReviewWorkspaceSession(
          drafts: [], selectedDraftPath: nil, frame: nil,
          id: id, title: "Review \(id)"))
    }
    func focusWithKeyProbe(_ review: ReviewWorkspaceWindow) throws -> (NSWindow, KeyEventProbe) {
      workspace.focusReview(review, activate: false)
      let window = try XCTUnwrap(review.window)
      let probe = KeyEventProbe(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
      window.contentView?.addSubview(probe)
      XCTAssertTrue(window.makeFirstResponder(probe))
      return (window, probe)
    }
    func dispose() {
      workspace.onStateChange = nil
      workspace.closeAllForShutdown()
      try? FileManager.default.removeItem(at: root)
    }
  }
}
