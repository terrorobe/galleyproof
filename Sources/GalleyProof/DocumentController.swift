import AppKit
import Combine
import SwiftUI

/// Owns one live Markdown presentation, either in a standalone native tab or a review workspace.
@MainActor
final class DocumentController: NSObject, NSWindowDelegate {
  static let defaultFrame = NSRect(x: 0, y: 0, width: 980, height: 760)
  static var tabbingIdentifier: String { ViewerProfile.tabbingIdentifier }

  enum CloseDecision { case save, discard, cancel }

  let tab: DocumentTab
  let contentController: NSViewController
  private(set) weak var reviewWorkspace: ReviewWorkspaceWindow?
  private var standaloneWindow: NSWindow?
  var window: NSWindow? { reviewWorkspace?.window ?? standaloneWindow }
  var isStandalone: Bool { reviewWorkspace == nil }
  private(set) var isClosed = false
  private let closeCoordinator: CloseCoordinator
  private var didCaptureClose = false
  private var labelObservation: AnyCancellable?
  private let suppressWindowPresentation: Bool

  var onBecameKey: ((DocumentController) -> Void)?
  var onCloseRequested: ((DocumentController) -> Void)?
  var onClose: ((DocumentController) -> Void)?
  var onLabelChange: ((DocumentController) -> Void)?
  var onMove: ((URL, URL) -> Void)?
  var onStateChange: (() -> Void)?

  var fileURL: URL { tab.fileURL }
  var baseTitle: String { tab.label }
  private(set) var displayTitle: String
  var containsOwnWebView: Bool { contains(tab.webView, in: contentController.view) }

  init(
    fileURL: URL, frameDescriptor: String? = nil,
    historyStore: DocumentHistoryStore? = nil, postingMonitor: PostingMonitor? = nil,
    suppressWindowPresentation: Bool = false, standalone: Bool = true,
    closeCoordinator: CloseCoordinator = CloseCoordinator()
  ) {
    self.suppressWindowPresentation = suppressWindowPresentation
    self.closeCoordinator = closeCoordinator
    tab = DocumentTab(fileURL: fileURL, historyStore: historyStore, postingMonitor: postingMonitor)
    displayTitle = tab.label
    contentController = NSHostingController(rootView: DocumentView(tab: tab))
    super.init()
    if standalone { makeStandalone(frameDescriptor: frameDescriptor) }
    tab.onMoveDocument = { [weak self] oldURL, _ in
      guard let self else { return }
      onMove?(oldURL, self.fileURL)
      reviewWorkspace?.documentDidMove(self, from: oldURL)
      standaloneWindow?.representedURL = self.fileURL
      onLabelChange?(self)
      onStateChange?()
    }
    labelObservation = tab.$label.sink { [weak self] label in
      guard let self else { return }
      setDisplayTitle(label)
      Task { @MainActor [weak self] in
        guard let self else { return }
        onLabelChange?(self)
      }
    }
  }

  func setDisplayTitle(_ title: String) {
    guard displayTitle != title else { return }
    displayTitle = title
    standaloneWindow?.title = title
    standaloneWindow?.tab.title = title
    reviewWorkspace?.updateDocumentLabel(self)
  }

  func movePresentation(to workspace: ReviewWorkspaceWindow) {
    if let old = standaloneWindow {
      old.delegate = nil
      old.contentViewController = nil
      old.tabGroup?.removeWindow(old)
      old.close()
      standaloneWindow = nil
    }
    reviewWorkspace = workspace
  }

  func makeStandalone(frameDescriptor: String? = nil) {
    precondition(standaloneWindow == nil)
    reviewWorkspace = nil
    let window = NSWindow(
      contentRect: Self.defaultFrame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered, defer: false)
    window.title = displayTitle
    window.tab.title = displayTitle
    window.representedURL = fileURL
    window.contentViewController = contentController
    window.isReleasedWhenClosed = false
    window.isRestorable = false
    window.tabbingIdentifier = Self.tabbingIdentifier
    window.tabbingMode = .preferred
    if suppressWindowPresentation { window.suppressTestPresentation() }
    if let frameDescriptor { window.setFrame(from: frameDescriptor) }
    if window.frame.width < 600 || window.frame.height < 400 {
      window.setFrame(Self.defaultFrame, display: false)
    }
    standaloneWindow = window
    window.delegate = self
  }

  func focus(activate: Bool = true) {
    if let reviewWorkspace {
      reviewWorkspace.select(self)
      reviewWorkspace.focus(activate: activate)
      return
    }
    guard let window = standaloneWindow else { return }
    window.tabGroup?.selectedWindow = window
    if suppressWindowPresentation {
      window.orderBack(nil)
    } else {
      window.present(activating: activate)
    }
    showTabBarIfNeeded()
  }

  func promptForClose() async -> CloseDecision {
    guard let window else { return .cancel }
    let alert = NSAlert()
    alert.messageText = "Save changes to \(tab.label)?"
    alert.informativeText = "Closing this draft will discard unsaved edits."
    alert.addButton(withTitle: "Save")
    alert.addButton(withTitle: "Discard Changes")
    alert.addButton(withTitle: "Cancel")
    let response = await alert.beginSheetModal(for: window)
    return response == .alertFirstButtonReturn
      ? .save : response == .alertSecondButtonReturn ? .discard : .cancel
  }

  func requestClose() {
    guard !isClosed else { return }
    closeCoordinator.request(documents: [self]) { self.finishClosing() }
  }

  /// Only use after close checks, or for process shutdown after the session snapshot is saved.
  func finishClosing() {
    guard !isClosed else { return }
    captureClose()
    isClosed = true
    tab.prepareForClose()
    reviewWorkspace?.removeDocument(self)
    reviewWorkspace = nil
    if let window = standaloneWindow {
      window.delegate = nil
      window.close()
      standaloneWindow = nil
    }
    onClose?(self)
  }

  func close() { requestClose() }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    requestClose()
    return false
  }

  private func captureClose() {
    guard !didCaptureClose else { return }
    didCaptureClose = true
    onCloseRequested?(self)
  }

  func windowWillClose(_ notification: Notification) { finishClosing() }
  func windowDidBecomeKey(_ notification: Notification) {
    showTabBarIfNeeded()
    onBecameKey?(self)
  }
  func windowDidMove(_ notification: Notification) { onStateChange?() }
  func windowDidResize(_ notification: Notification) { onStateChange?() }

  private func contains(_ expected: NSView, in root: NSView) -> Bool {
    root === expected || root.subviews.contains { contains(expected, in: $0) }
  }

  private func showTabBarIfNeeded() {
    guard let window = standaloneWindow, let group = window.tabGroup, !group.isTabBarVisible else {
      return
    }
    window.toggleTabBar(nil)
  }
}

extension NSWindow {
  /// During a background launch, restore visible windows without covering the current app.
  func present(activating: Bool) {
    guard activating || NSApp.isActive else {
      orderBack(nil)
      return
    }
    makeKeyAndOrderFront(nil)
    if activating { NSApp.activate(ignoringOtherApps: true) }
  }

  func suppressTestPresentation() {
    // Invisible window animations can tie up worker threads while the display sleeps.
    animationBehavior = .none
    alphaValue = 0
    ignoresMouseEvents = true
    hasShadow = false
    isExcludedFromWindowsMenu = true
  }
}
