import AppKit

/// The reading host stays mounted when compact feedback temporarily occupies its space.
@MainActor
final class WorkspaceContentView: NSView {
  let readingView: NSView
  let feedbackView: NSView
  var feedbackVisible = false { didSet { needsLayout = true } }
  private(set) var compact = false
  var onCompactChange: ((Bool) -> Void)?
  static let compactWidth: CGFloat = 1180
  static let inspectorWidth: CGFloat = 380

  init(readingView: NSView, feedbackView: NSView) {
    self.readingView = readingView
    self.feedbackView = feedbackView
    super.init(frame: .zero)
    addSubview(readingView)
    addSubview(feedbackView)
    feedbackView.isHidden = true
  }
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  override func hitTest(_ point: NSPoint) -> NSView? {
    let local = convert(point, from: superview)
    guard !isHiddenOrHasHiddenAncestor, isMousePoint(local, in: bounds) else { return nil }
    // A retained NSHostingView can return itself even while hidden. Only query visible panes.
    for pane in subviews.reversed() where !pane.isHidden && isMousePoint(local, in: pane.frame) {
      if let hit = pane.hitTest(local) { return hit }
    }
    return self
  }

  override func layout() {
    super.layout()
    let compact = bounds.width < Self.compactWidth
    if compact != self.compact {
      self.compact = compact
      onCompactChange?(compact)
    }
    let docked = feedbackVisible && !compact
    readingView.frame = NSRect(
      x: 0, y: 0,
      width: bounds.width - (docked ? Self.inspectorWidth : 0), height: bounds.height)
    feedbackView.frame =
      compact
      ? bounds
      : NSRect(
        x: bounds.width - Self.inspectorWidth, y: 0, width: Self.inspectorWidth,
        height: bounds.height)
    readingView.isHidden = feedbackVisible && compact
    feedbackView.isHidden = !feedbackVisible
  }
}
