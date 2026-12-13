import AppKit

@MainActor
final class DocumentFindContainerView: NSView {
  let documentView: NSView
  let findBarView = DocumentFindBarView()

  var isFindBarVisible = false {
    didSet {
      guard oldValue != isFindBarVisible else { return }
      findBarView.isHidden = !isFindBarVisible
      needsLayout = true
    }
  }

  override var isFlipped: Bool {
    true
  }

  init(documentView: NSView) {
    self.documentView = documentView
    super.init(frame: .zero)
    findBarView.isHidden = true
    addSubview(documentView)
    addSubview(findBarView)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) is not supported")
  }

  func showFindBar() {
    isFindBarVisible = true
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      window?.makeFirstResponder(findBarView.searchField)
      findBarView.searchField.selectText(nil)
    }
  }

  func hideFindBar() {
    isFindBarVisible = false
    window?.makeFirstResponder(documentView)
  }

  override func layout() {
    super.layout()
    let findBarHeight = isFindBarVisible ? findBarView.intrinsicContentSize.height : 0
    findBarView.frame = NSRect(x: 0, y: 0, width: bounds.width, height: findBarHeight)
    documentView.frame = NSRect(
      x: 0,
      y: findBarHeight,
      width: bounds.width,
      height: max(0, bounds.height - findBarHeight)
    )
  }
}

@MainActor
final class DocumentFindBarView: NSView, NSSearchFieldDelegate {
  let searchField = NSSearchField()

  var onQueryChange: ((String) -> Void)?
  var onNext: (() -> Void)?
  var onPrevious: (() -> Void)?
  var onDone: (() -> Void)?
  private(set) var matchFound: Bool?

  private let statusLabel = NSTextField(labelWithString: "")
  private let previousButton = NSButton()
  private let nextButton = NSButton()
  private let doneButton = NSButton(title: "Done", target: nil, action: nil)

  override var intrinsicContentSize: NSSize {
    NSSize(width: NSView.noIntrinsicMetric, height: 38)
  }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)

    searchField.placeholderString = "Find"
    searchField.delegate = self
    searchField.setAccessibilityLabel("Find")

    statusLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
    statusLabel.textColor = .secondaryLabelColor
    statusLabel.alignment = .right

    configure(
      previousButton,
      symbol: "chevron.up",
      toolTip: "Previous match",
      action: #selector(selectPrevious(_:))
    )
    configure(
      nextButton,
      symbol: "chevron.down",
      toolTip: "Next match",
      action: #selector(selectNext(_:))
    )
    doneButton.target = self
    doneButton.action = #selector(close(_:))
    doneButton.controlSize = .small

    for view in [searchField, statusLabel, previousButton, nextButton, doneButton] {
      addSubview(view)
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) is not supported")
  }

  override func layout() {
    super.layout()
    let padding: CGFloat = 8
    let spacing: CGFloat = 6
    let controlHeight: CGFloat = 24
    let buttonWidth: CGFloat = 28
    let doneWidth: CGFloat = 54
    let statusWidth: CGFloat = statusLabel.stringValue.isEmpty ? 0 : 72
    let fixedWidth = padding * 2 + spacing * 4 + buttonWidth * 2 + doneWidth + statusWidth
    let searchWidth = max(60, bounds.width - fixedWidth)
    let y = (bounds.height - controlHeight) / 2
    var x = padding

    searchField.frame = NSRect(x: x, y: y, width: searchWidth, height: controlHeight)
    x += searchWidth + spacing
    statusLabel.frame = NSRect(x: x, y: y + 3, width: statusWidth, height: controlHeight - 6)
    x += statusWidth + spacing
    previousButton.frame = NSRect(x: x, y: y, width: buttonWidth, height: controlHeight)
    x += buttonWidth + spacing
    nextButton.frame = NSRect(x: x, y: y, width: buttonWidth, height: controlHeight)
    x += buttonWidth + spacing
    doneButton.frame = NSRect(x: x, y: y, width: doneWidth, height: controlHeight)
  }

  var query: String {
    searchField.stringValue
  }

  func setQuery(_ query: String, notify: Bool) {
    searchField.stringValue = query
    if notify {
      onQueryChange?(query)
    }
  }

  func setSearching() {
    matchFound = nil
    statusLabel.stringValue = ""
    previousButton.isEnabled = !query.isEmpty
    nextButton.isEnabled = !query.isEmpty
    needsLayout = true
  }

  func setMatchFound(_ matchFound: Bool?) {
    self.matchFound = matchFound
    switch matchFound {
    case true:
      statusLabel.stringValue = ""
      previousButton.isEnabled = !query.isEmpty
      nextButton.isEnabled = !query.isEmpty
    case false:
      statusLabel.stringValue = "No matches"
      previousButton.isEnabled = false
      nextButton.isEnabled = false
    case nil:
      statusLabel.stringValue = ""
      previousButton.isEnabled = false
      nextButton.isEnabled = false
    }
    needsLayout = true
  }

  func controlTextDidChange(_ obj: Notification) {
    onQueryChange?(query)
  }

  func control(
    _ control: NSControl,
    textView: NSTextView,
    doCommandBy commandSelector: Selector
  ) -> Bool {
    switch commandSelector {
    case #selector(NSResponder.insertNewline(_:)):
      if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
        onPrevious?()
      } else {
        onNext?()
      }
      return true
    case #selector(NSResponder.cancelOperation(_:)):
      onDone?()
      return true
    default:
      return false
    }
  }

  @objc private func selectPrevious(_ sender: Any?) {
    onPrevious?()
  }

  @objc private func selectNext(_ sender: Any?) {
    onNext?()
  }

  @objc private func close(_ sender: Any?) {
    onDone?()
  }

  private func configure(
    _ button: NSButton,
    symbol: String,
    toolTip: String,
    action: Selector
  ) {
    button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: toolTip)
    button.isBordered = false
    button.toolTip = toolTip
    button.target = self
    button.action = action
    button.controlSize = .small
    button.isEnabled = false
  }
}
