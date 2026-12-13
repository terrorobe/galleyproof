import AppKit
import SwiftUI

struct VersionNavigatorView: NSViewRepresentable {
  let description: String?
  let tone: WorkspaceTone
  let canSelectPrevious: Bool
  let canSelectNext: Bool
  let selectPrevious: () -> Void
  let selectNext: () -> Void

  func makeNSView(context: Context) -> VersionNavigatorControl {
    VersionNavigatorControl()
  }

  func updateNSView(_ control: VersionNavigatorControl, context: Context) {
    control.setDescription(description ?? "No earlier version", tone: tone)
    control.canSelectPrevious = canSelectPrevious
    control.canSelectNext = canSelectNext
    control.selectPrevious = selectPrevious
    control.selectNext = selectNext
  }
}

@MainActor
final class VersionNavigatorControl: NSView {
  var selectPrevious: (() -> Void)?
  var selectNext: (() -> Void)?

  func setDescription(_ description: String, tone: WorkspaceTone) {
    descriptionField.stringValue = description
    descriptionField.textColor = NSColor(tone.ink)
    setAccessibilityValue(description)
  }

  var canSelectPrevious = false {
    didSet { previousButton.isEnabled = canSelectPrevious }
  }

  var canSelectNext = false {
    didSet { nextButton.isEnabled = canSelectNext }
  }

  private let previousButton = NSButton()
  private let nextButton = NSButton()
  private let descriptionField = NSTextField(labelWithString: "No earlier version")
  private var accumulatedScrollDelta: CGFloat = 0
  private var lastScrollSelection = Date.distantPast

  override var intrinsicContentSize: NSSize {
    NSSize(width: 206, height: 28)
  }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)

    configureButton(
      previousButton,
      symbol: "chevron.left",
      accessibilityLabel: "Previous version",
      action: #selector(selectPreviousVersion)
    )
    configureButton(
      nextButton,
      symbol: "chevron.right",
      accessibilityLabel: "Next version",
      action: #selector(selectNextVersion)
    )

    descriptionField.alignment = .center
    descriptionField.font = .monospacedDigitSystemFont(
      ofSize: NSFont.systemFontSize(for: .small), weight: .regular)
    descriptionField.isBezeled = true
    descriptionField.bezelStyle = .roundedBezel
    descriptionField.drawsBackground = true
    descriptionField.backgroundColor = .controlBackgroundColor
    descriptionField.lineBreakMode = .byTruncatingMiddle
    descriptionField.toolTip = "Scroll to move through captured versions"
    descriptionField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    let stack = NSStackView(views: [previousButton, descriptionField, nextButton])
    stack.orientation = .horizontal
    stack.alignment = .centerY
    stack.spacing = 5
    stack.translatesAutoresizingMaskIntoConstraints = false
    addSubview(stack)

    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: trailingAnchor),
      stack.topAnchor.constraint(equalTo: topAnchor),
      stack.bottomAnchor.constraint(equalTo: bottomAnchor),
      previousButton.widthAnchor.constraint(equalToConstant: 28),
      previousButton.heightAnchor.constraint(equalToConstant: 28),
      nextButton.widthAnchor.constraint(equalToConstant: 28),
      nextButton.heightAnchor.constraint(equalToConstant: 28),
      descriptionField.heightAnchor.constraint(equalToConstant: 24),
    ])

    toolTip = "Scroll to move through captured versions"
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityLabel("Version comparison")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) is not supported")
  }

  override func scrollWheel(with event: NSEvent) {
    guard event.momentumPhase.isEmpty else { return }
    if event.phase == .began {
      accumulatedScrollDelta = 0
    }

    let horizontal = event.scrollingDeltaX
    let vertical = event.scrollingDeltaY
    let delta = abs(horizontal) > abs(vertical) ? horizontal : vertical
    guard delta != 0 else { return }
    accumulatedScrollDelta += delta

    let threshold: CGFloat = event.hasPreciseScrollingDeltas ? 12 : 1
    guard abs(accumulatedScrollDelta) >= threshold else { return }
    guard Date().timeIntervalSince(lastScrollSelection) >= 0.12 else { return }

    if accumulatedScrollDelta > 0 {
      if canSelectPrevious { selectPrevious?() }
    } else if canSelectNext {
      selectNext?()
    }
    accumulatedScrollDelta = 0
    lastScrollSelection = Date()
  }

  private func configureButton(
    _ button: NSButton,
    symbol: String,
    accessibilityLabel: String,
    action: Selector
  ) {
    button.bezelStyle = .accessoryBarAction
    button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: accessibilityLabel)
    button.imagePosition = .imageOnly
    button.target = self
    button.action = action
    button.toolTip = accessibilityLabel
    button.setAccessibilityLabel(accessibilityLabel)
  }

  @objc private func selectPreviousVersion() {
    guard canSelectPrevious else { return }
    selectPrevious?()
  }

  @objc private func selectNextVersion() {
    guard canSelectNext else { return }
    selectNext?()
  }
}
