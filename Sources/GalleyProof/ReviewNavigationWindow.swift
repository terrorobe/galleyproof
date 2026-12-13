import AppKit

/// Routes review navigation before a focused WebKit view or text editor handles Tab.
@MainActor
final class ReviewNavigationWindow: NSWindow {
  var onStepReview: ((Bool) -> Void)?

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    handleReviewNavigation(event) || super.performKeyEquivalent(with: event)
  }

  override func sendEvent(_ event: NSEvent) {
    if !handleReviewNavigation(event) { super.sendEvent(event) }
  }

  private func handleReviewNavigation(_ event: NSEvent) -> Bool {
    let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
      .subtracting(.capsLock)
    guard event.type == .keyDown, event.keyCode == 48,  // Virtual Tab key, independent of layout.
      modifiers == .control || modifiers == [.control, .shift],
      event.window === self, tabGroup?.selectedWindow === self,
      attachedSheet == nil, !isSheet, NSApp.modalWindow == nil,
      let onStepReview
    else { return false }
    onStepReview(modifiers.contains(.shift))
    return true
  }
}
