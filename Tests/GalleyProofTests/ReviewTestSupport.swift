import WebKit
import XCTest

@testable import GalleyProof

extension WorkspacePresentationModel {
  /// Non-UI fixtures stand in for the button showing the projected recipient.
  func submit() { submit(to: recipient) }
}

@MainActor
func waitUntil(
  file: StaticString = #filePath, line: UInt = #line,
  timeoutMessage: () async -> String = { "Timed out waiting for review state" },
  _ condition: () async -> Bool
) async throws {
  let deadline = ContinuousClock.now + .seconds(10)
  repeat {
    if await condition() { return }
    try await Task.sleep(for: .milliseconds(25))
  } while ContinuousClock.now < deadline
  let message = await timeoutMessage()
  XCTFail(message, file: file, line: line)
  throw GitReviewError(message: message)
}

@MainActor
func waitForJavaScript(
  _ view: WKWebView, _ expression: String, file: StaticString = #filePath, line: UInt = #line
) async throws {
  var lastError: String?
  func timeoutDescription() async -> String {
    let state =
      try? await view.evaluateJavaScript(
        """
        (() => {
          const diff = document.querySelector('diffs-container')?.shadowRoot;
          return JSON.stringify({ready:document.readyState, notice:document.getElementById('review-notice')?.textContent,
            layout:document.getElementById('review-layout')?.className, width:document.documentElement.clientWidth,
            treeWidth:document.getElementById('review-tree-panel')?.clientWidth, focus:document.activeElement?.tagName,
            scroll:document.getElementById('review-code')?.scrollTop,
            highlighted:Array.from(diff?.querySelectorAll('[data-line][data-selected-line]') ?? [], n => n.dataset.line)})
        })()
        """) as? String
    let error = lastError.map { "; \($0)" } ?? ""
    return "WebKit timed out: \(expression); \(state ?? "no DOM state")\(error)"
  }
  try await waitUntil(file: file, line: line, timeoutMessage: timeoutDescription) {
    do {
      let value = try await view.evaluateJavaScript(expression)
      lastError = nil
      return value as? Bool == true
    } catch {
      lastError =
        (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String
        ?? error.localizedDescription
      return false
    }
  }
}

/// Select through the gutter's DOM handlers without synthesizing system input.
@MainActor
func selectReviewLine(
  _ view: WKWebView, side: String, line number: Int, file: StaticString = #filePath,
  line: UInt = #line
) async throws {
  let gutter =
    "document.querySelector('diffs-container')?.shadowRoot?.querySelector('[data-\(side)] [data-column-number=\"\(number)\"]')"
  try await waitForJavaScript(view, "!!(\(gutter))", file: file, line: line)
  _ = try await view.evaluateJavaScript(
    """
    (() => {
      const number = \(gutter);
      for (const type of ['pointerdown', 'pointerup']) {
        number.dispatchEvent(new PointerEvent(type, {bubbles:true, composed:true, pointerType:'mouse', pointerId:1, button:0}));
      }
      return true;
    })()
    """)
}

/// The rendered content line, not a cursor echoed back to the native model. Text distinguishes sides.
@MainActor
func waitForReviewHighlight(
  _ view: WKWebView, line number: Int, containing text: String,
  file: StaticString = #filePath, line: UInt = #line
) async throws {
  let literal = String(decoding: try JSONEncoder().encode(text), as: UTF8.self)
  try await waitForJavaScript(
    view,
    """
    Array.from(document.querySelector('diffs-container')?.shadowRoot?.querySelectorAll(
      '[data-content] [data-selected-line][data-line="\(number)"]') ?? []).some(n => n.textContent.includes(\(literal)))
    """, file: file, line: line)
}
