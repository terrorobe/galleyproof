import AppKit
import Combine
import Foundation
import WebKit
import XCTest

@testable import GalleyProof

extension RepositoryReviewModel {
  /// Model-only fixtures simulate Done with an already captured snapshot. Live boundary tests
  /// send textarea input through WebKit instead.
  func endComposing(_ id: String, file: StaticString = #filePath, line: UInt = #line) {
    guard let note = notes.first(where: { $0.id == id }) else {
      return XCTFail("Missing fixture note", file: file, line: line)
    }
    XCTAssertNoThrow(try endComposing(id, captured: note.body), file: file, line: line)
  }
}

@MainActor
final class RepositoryReviewHookTests: XCTestCase {
  func testProgrammaticComparisonRefreshesOnceWithoutHumanChanges() async throws {
    let git = try fixture()
    defer { git.remove() }
    let view = try TreeViewFixture(root: git.root, includeControls: true)
    defer { view.close() }
    let model = view.model
    var interactions = 0
    var changes: [[ReviewNote]] = []
    model.onInteraction = { interactions += 1 }
    model.onNotesChanged = { changes.append($0) }
    model.refresh()
    try await waitUntil { !model.isLoading && model.location != nil }
    try await waitForJavaScript(model.webView, "typeof window.reviewDiagnostics === 'function'")
    var refreshes = 0
    let subscription = model.$isLoading.dropFirst().sink { if $0 { refreshes += 1 } }
    defer { subscription.cancel() }
    let selection = GitReviewSelection(
      scope: .custom, base: "HEAD~1", target: "HEAD", sinceDivergence: true,
      includeUntracked: false)
    model.applyComparison(selection)
    try await waitUntil { !model.isLoading && model.comparison?.selection == selection }
    // Let SwiftUI process every changed field; none may schedule an additional refresh.
    try await Task.sleep(for: .milliseconds(250))
    XCTAssertEqual(refreshes, 1)
    XCTAssertEqual(interactions, 0)
    XCTAssertTrue(changes.isEmpty)
    XCTAssertNil(model.composingNoteID)
    XCTAssertFalse(model.isSelecting)
    XCTAssertFalse(view.window.isKeyWindow)
    XCTAssertEqual(view.window.alphaValue, 0)
    XCTAssertTrue(view.window.ignoresMouseEvents)
  }

  func testNotesRestorationDoesNotEditAndEditorRoutingIsExplicit() async throws {
    let git = try fixture()
    defer { git.remove() }
    let view = try TreeViewFixture(root: git.root)
    defer { view.close() }
    let model = view.model
    model.refresh()
    try await waitUntil { !model.isLoading && model.location != nil }
    var changes: [[ReviewNote]] = []
    var interactions = 0
    model.onNotesChanged = { changes.append($0) }
    model.onInteraction = { interactions += 1 }
    // A new note opens in the inline editor, which holds updates until it closes.
    model.addNote()
    let id = try XCTUnwrap(model.notes.first?.id)
    XCTAssertEqual(model.composingNoteID, id)
    XCTAssertEqual(changes, [model.notes])
    model.updateComposedText(id, "Why this behavior?")
    let edited = model.notes
    XCTAssertEqual(edited.first?.body, "Why this behavior?")
    let recorded = changes
    model.notes = edited
    XCTAssertEqual(changes, recorded)
    model.endComposing(id)
    XCTAssertNil(model.composingNoteID)
    XCTAssertGreaterThan(interactions, 0)
    model.editNote("missing")
    XCTAssertNil(model.composingNoteID)
    model.editNote(id)
    XCTAssertEqual(model.composingNoteID, id)
    model.endComposing(id)
    XCTAssertEqual(model.notes, edited)  // The coordinator owns durable batch creation/clearing.
    XCTAssertEqual(changes, recorded)
    // Closing an empty note leaves nothing behind.
    model.addNote()
    let empty = try XCTUnwrap(model.composingNoteID)
    model.endComposing(empty)
    XCTAssertEqual(model.notes, edited)

    let restored = RepositoryReviewModel(
      repository: model.repository,
      store: ReviewMetadataStore(
        directory: git.root.appendingPathComponent(".git/review-test-state")))
    defer { restored.close() }
    var restoredChanges: [[ReviewNote]] = []
    var restoredInteractions = 0
    restored.onNotesChanged = { restoredChanges.append($0) }
    restored.onInteraction = { restoredInteractions += 1 }
    try restored.loadAnnotations { _ in edited }
    restored.refresh()
    try await waitUntil { !restored.isLoading && restored.location != nil }
    XCTAssertEqual(restored.notes, edited)
    XCTAssertTrue(restoredChanges.isEmpty)
    XCTAssertEqual(restoredInteractions, 0)
    XCTAssertNil(restored.annotationLoadError)
  }

  func testNativeActivityAndGestureMessagesDoNotBecomeNotes() async throws {
    let git = try fixture()
    defer { git.remove() }
    let view = try TreeViewFixture(root: git.root)
    defer { view.close() }
    let model = view.model
    var interactions = 0
    var changes: [[ReviewNote]] = []
    model.onInteraction = { interactions += 1 }
    model.onNotesChanged = { changes.append($0) }
    try await waitForJavaScript(model.webView, "typeof window.renderReview === 'function'")
    _ = try await model.webView.evaluateJavaScript(
      """
      window.webkit.messageHandlers.reviewEvent.postMessage({type:'interaction'});
      window.webkit.messageHandlers.reviewEvent.postMessage({type:'gesture', selecting:true});
      true
      """)
    try await waitUntil { model.isSelecting && interactions == 1 }
    _ = try await model.webView.evaluateJavaScript(
      """
      window.webkit.messageHandlers.reviewEvent.postMessage({type:'gesture', selecting:'false'});
      true
      """)
    try await Task.sleep(for: .milliseconds(50))
    XCTAssertTrue(model.isSelecting)
    _ = try await model.webView.evaluateJavaScript(
      """
      window.webkit.messageHandlers.reviewEvent.postMessage({type:'gesture', selecting:false});
      true
      """)
    try await waitUntil { !model.isSelecting }
    XCTAssertTrue(changes.isEmpty)
    XCTAssertEqual(interactions, 1)
  }

  func testWebInteractionTrustAndGestureLifecycleWithoutOSInput() async throws {
    let probe = ReviewHookProbe()
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    configuration.userContentController.add(probe, name: "reviewEvent")
    // Capture the shell's input listeners before its error listener and library setup.
    // Invoking these functions tests trusted-input branches without forging OS input or focus.
    configuration.userContentController.addUserScript(
      WKUserScript(
        source: """
          (() => {
            const add = EventTarget.prototype.addEventListener;
            const handlers = [];
            let capturing = true;
            EventTarget.prototype.addEventListener = function(type, listener, options) {
              if (this === window && type === 'error') capturing = false;
              if (capturing && (this === window || this === document)) {
                handlers.push({target:this, type, listener});
              }
              return add.call(this, type, listener, options);
            };
            window.deliverHookInput = (type, properties = {}) => {
              const matching = handlers.filter(h => h.type === type);
              if (!matching.length) throw new Error('Missing input hook: ' + type);
              for (const h of matching) h.listener.call(h.target, {isTrusted:true, target:h.target, ...properties});
            };
          })();
          """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    let webView = WKWebView(
      frame: NSRect(x: 0, y: 0, width: 1100, height: 700), configuration: configuration)
    let window = hiddenWindow(webView)
    defer {
      webView.evaluateJavaScript("window.closeReview?.()", completionHandler: nil)
      configuration.userContentController.removeScriptMessageHandler(forName: "reviewEvent")
      webView.stopLoading()
      window.close()
    }
    webView.loadHTMLString(try WebAssets.reviewShell(), baseURL: nil)
    try await waitUntil { probe.events.contains { $0["type"] as? String == "ready" } }
    try await run(
      webView, probe,
      """
      window.renderReview({id:'test', path:'file.swift', oldContent:'let n = 1\\n', newContent:'let n = 2\\n', mode:'split', notes:[]});
      window.reviewFind('let', false);
      window.reviewNextChange(false);
      window.dispatchEvent(new KeyboardEvent('keydown', {code:'ArrowDown'}));
      window.dispatchEvent(new MouseEvent('click'));
      window.dispatchEvent(new WheelEvent('wheel', {deltaY:20}));
      window.dispatchEvent(new PointerEvent('pointerdown', {pointerId:7, button:0, isPrimary:true}));
      window.dispatchEvent(new PointerEvent('pointermove', {pointerId:7, buttons:1}));
      // Programmatic DOM selectionchange is browser-trusted, but is not human activity.
      const text = document.createElement('p'); text.textContent = 'selectable'; document.body.append(text);
      const range = document.createRange(); range.selectNodeContents(text);
      getSelection().removeAllRanges(); getSelection().addRange(range);
      """)
    try await Task.sleep(for: .milliseconds(150))
    XCTAssertEqual(probe.interactions, 0)
    XCTAssertTrue(probe.gestures.isEmpty)
    try await run(
      webView, probe,
      """
      deliverHookInput('pointermove', {pointerId:7, buttons:0});
      deliverHookInput('selectionchange');
      """)
    XCTAssertEqual(probe.interactions, 0)

    try await run(
      webView, probe,
      """
      deliverHookInput('keydown', {code:'ArrowDown'});
      deliverHookInput('selectionchange');
      deliverHookInput('keyup', {code:'ArrowDown'});
      deliverHookInput('click');
      deliverHookInput('wheel');
      """)
    XCTAssertEqual(probe.interactions, 4)
    let keyboardInteractions = probe.interactions
    try await run(webView, probe, "deliverHookInput('selectionchange');")
    XCTAssertEqual(probe.interactions, keyboardInteractions)

    for end in ["pointerup", "pointercancel", "lostpointercapture", "blur"] {
      try await run(
        webView, probe,
        """
        deliverHookInput('pointerdown', {pointerId:7, button:0, isPrimary:true});
        deliverHookInput('pointermove', {pointerId:7, buttons:1});
        deliverHookInput('selectionchange');
        deliverHookInput('blur', {target:document.getElementById('review-file-filter')});
        deliverHookInput('pointercancel', {pointerId:8});
        """)
      XCTAssertEqual(probe.gestures.last, true)
      try await run(webView, probe, "deliverHookInput('\(end)', {pointerId:7});")
      XCTAssertEqual(probe.gestures.last, false)
      let afterEnd = probe.interactions
      try await run(
        webView, probe,
        """
        deliverHookInput('pointermove', {pointerId:7, buttons:0});
        deliverHookInput('selectionchange');
        """)
      XCTAssertEqual(probe.interactions, afterEnd)
    }
    XCTAssertFalse(window.isKeyWindow)
    XCTAssertEqual(window.alphaValue, 0)
    XCTAssertTrue(window.ignoresMouseEvents)
  }

  private func fixture() throws -> GitReviewFixture {
    let git = try GitReviewFixture()
    try git.write("file.swift", "let value = 1\n")
    try git.commit("base")
    try git.write("file.swift", "let value = 2\n")
    try git.commit("change")
    try git.write("file.swift", "let value = 3\n")
    return git
  }

  private func run(_ view: WKWebView, _ probe: ReviewHookProbe, _ script: String) async throws {
    let barrier = UUID().uuidString
    _ = try await view.evaluateJavaScript(
      """
      (() => {
        \(script)
        window.webkit.messageHandlers.reviewEvent.postMessage({type:'barrier', id:'\(barrier)'});
        return true;
      })()
      """)
    try await waitUntil { probe.events.contains { $0["id"] as? String == barrier } }
  }

  private func hiddenWindow(_ webView: WKWebView) -> NSWindow {
    _ = NSApplication.shared
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700),
      styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.alphaValue = 0
    window.ignoresMouseEvents = true
    window.hasShadow = false
    window.isExcludedFromWindowsMenu = true
    window.contentView = webView
    window.orderBack(nil)
    return window
  }

}

@MainActor
private final class ReviewHookProbe: NSObject, WKScriptMessageHandler {
  var events: [[String: Any]] = []
  var interactions: Int { events.filter { $0["type"] as? String == "interaction" }.count }
  var gestures: [Bool] {
    events.filter { $0["type"] as? String == "gesture" }.compactMap { $0["selecting"] as? Bool }
  }

  func userContentController(
    _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
  ) {
    if let body = message.body as? [String: Any] { events.append(body) }
  }
}
