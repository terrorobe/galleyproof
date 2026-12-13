import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
  let workspace: WorkspaceController

  private let instanceLock: ViewerInstanceLock?
  private let sessionStore: ViewerSessionStore
  private let historyStore: DocumentHistoryStore?
  private var controlServer: ControlServer?
  private var didRestoreSession = false
  private var terminationTask: Task<Void, Never>?
  private var sessionSaveTask: Task<Void, Never>?
  private var sessionSavingStopped = false
  private var welcomeWindowController: NSWindowController?
  private var keyReview: RepositoryReviewModel? { workspace.keyReview }

  init(
    sessionStore: ViewerSessionStore = ViewerSessionStore(),
    historyStore: DocumentHistoryStore? = nil,
    postingMonitor: PostingMonitor? = nil,
    workspace: WorkspaceController? = nil,
    instanceLock: ViewerInstanceLock? = nil
  ) {
    self.instanceLock = instanceLock
    let resolvedHistoryStore = historyStore ?? (workspace == nil ? DocumentHistoryStore() : nil)
    let resolvedPostingMonitor = postingMonitor ?? (workspace == nil ? PostingMonitor() : nil)
    self.sessionStore = sessionStore
    self.historyStore = resolvedHistoryStore
    self.workspace =
      workspace
      ?? WorkspaceController(
        historyStore: resolvedHistoryStore,
        postingMonitor: resolvedPostingMonitor
      )
    super.init()
  }

  func applicationWillFinishLaunching(_ notification: Notification) {
    NSWindow.allowsAutomaticWindowTabbing = true
    buildMainMenu()
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    restoreSessionIfNeeded()

    // This supports direct executable launches. Finder and `open` normally
    // deliver files through the application delegate methods below.
    let requests = (try? ViewerLaunch.requests(arguments: ProcessInfo.processInfo.arguments)) ?? []
    var directlyOpened: DocumentController?
    for request in requests {
      guard let path = request.path else { continue }
      if request.command == .reviewOpen {
        Task { await presentReview(URL(fileURLWithPath: path)) }
      } else {
        directlyOpened = workspace.open(URL(fileURLWithPath: path), focus: false)
      }
    }

    startObservingSession()
    startControlServer()
    // Launch Services decides whether a no-argument launch is foreground (Finder) or
    // background (Pi and the installer use open -g). Don't override that decision.
    if workspace.isEmpty && !requests.contains(where: { $0.command == .reviewOpen }) {
      showWelcomeWindow(activate: false)
    } else {
      dismissWelcomeWindow()
      directlyOpened?.focus()
    }
  }

  func application(_ application: NSApplication, open urls: [URL]) {
    guard !workspace.hasPendingClose else { return }
    restoreSessionIfNeeded()
    for url in urls where url.isFileURL {
      workspace.open(url)
    }
    startObservingSession()
    dismissWelcomeWindow()
  }

  func application(_ sender: NSApplication, openFiles filenames: [String]) {
    guard !workspace.hasPendingClose else {
      sender.reply(toOpenOrPrint: .failure)
      return
    }
    restoreSessionIfNeeded()
    for filename in filenames {
      workspace.open(URL(fileURLWithPath: filename))
    }
    startObservingSession()
    dismissWelcomeWindow()
    sender.reply(toOpenOrPrint: .success)
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    requestTermination { sender.reply(toApplicationShouldTerminate: $0) }
  }

  func requestTermination(reply: @escaping (Bool) -> Void) -> NSApplication.TerminateReply {
    if terminationTask != nil { return .terminateLater }
    guard !piWorkActive, workspace.reviews.values.allSatisfy(\.canPrepareClose),
      let transaction = workspace.closeCoordinator.begin(
        documents: workspace.controllers, workspaceIDs: Set(workspace.reviews.keys),
        noteEditors: workspace.reviews.values.compactMap(\.model))
    else { return .terminateCancel }
    terminationTask = Task {
      var choice: DocumentController.CloseDecision?
      let prepared = await transaction.prepare { _ in
        if let choice { return choice }
        let alert = NSAlert()
        alert.messageText = "Save unsaved edits before quitting?"
        alert.informativeText = "Unsaved changes in open drafts will be lost."
        alert.addButton(withTitle: "Save All")
        alert.addButton(withTitle: "Discard Changes")
        alert.addButton(withTitle: "Cancel")
        let response = alert.runModal()
        let decision: DocumentController.CloseDecision =
          response == .alertFirstButtonReturn
          ? .save : response == .alertSecondButtonReturn ? .discard : .cancel
        choice = decision
        return decision
      }
      guard prepared, !piWorkActive, workspace.reviews.values.allSatisfy({ $0.confirmClosing() }),
        transaction.commit()
      else {
        transaction.failedDocument?.focus()
        workspace.closeCoordinator.end(transaction)
        terminationTask = nil
        reply(false)
        return
      }
      prepareSessionForTermination()
      if let controlServer {
        await controlServer.stop()
        self.controlServer = nil
      }
      // Keep the close gate held through applicationWillTerminate and socket shutdown.
      reply(true)
    }
    return .terminateLater
  }

  func applicationWillTerminate(_ notification: Notification) {
    workspace.closeAllForShutdown()
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool
  {
    if workspace.isEmpty {
      showWelcomeWindow(activate: false)
    } else if !flag {
      workspace.focusFrontmost(activate: false)
    }
    return true
  }

  private var piWorkActive: Bool {
    workspace.hasWorkingReviewOwner
      || workspace.controllers.contains { $0.tab.isSessionActivityActive }
  }

  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    false
  }

  @objc private func reloadCurrentTab(_ sender: Any?) {
    if let review = workspace.activeReview, review.isCodeSelected {
      if let model = review.model { model.refresh() } else { review.retryRepository() }
    } else {
      workspace.reloadKeyDocument()
    }
  }

  private func presentReview(_ url: URL) async {
    do {
      try await workspace.openReview(url)
      dismissWelcomeWindow()
    } catch {
      let alert = NSAlert()
      alert.messageText = "Cannot open repository review"
      alert.informativeText = error.localizedDescription
      alert.runModal()
    }
  }

  @objc private func saveCurrentTab(_ sender: Any?) {
    guard keyReview == nil, let tab = workspace.keyDocument,
      tab.hasUnsavedEdits || tab.displayMode == .edit,
      !tab.editConflict, !tab.isSaving, !tab.isTransitioning
    else { return }
    Task { await tab.saveEdits() }
  }

  @objc private func reopenClosedTab(_ sender: Any?) {
    if workspace.reopenClosedTab() {
      dismissWelcomeWindow()
    }
  }

  @objc private func performTextFinderAction(_ sender: NSMenuItem) {
    guard let action = NSTextFinder.Action(rawValue: sender.tag) else { return }
    if let keyReview {
      switch action {
      case .showFindInterface: keyReview.findFocusToken += 1
      case .nextMatch: keyReview.find()
      case .previousMatch: keyReview.find(backwards: true)
      default: break
      }
      return
    }
    workspace.performTextFinderAction(action)
  }

  @objc private func closeCurrentTab(_ sender: Any?) {
    if let review = workspace.activeReview {
      if review.isPrimarySelected { review.close() } else { review.closeSelectedDraft() }
    } else {
      NSApp.keyWindow?.performClose(sender)
    }
  }

  @objc private func closeReviewWorkspace(_ sender: Any?) { workspace.activeReview?.close() }

  @objc private func retrySavedWorkspaces(_ sender: Any?) {
    workspace.retrySavedWorkspaces()
    if workspace.hasPendingRestoration || workspace.isEmpty {
      showWelcomeWindow()
    } else {
      dismissWelcomeWindow()
    }
  }

  @objc private func retireCompletedReview(_ sender: Any?) {
    guard !workspace.hasPendingClose, !workspace.hasPendingRestoration else { return }
    let candidates = workspace.reviewRetirementCandidates()
    let alert = NSAlert()
    guard !candidates.isEmpty else {
      alert.messageText = "No completed reviews can be retired"
      alert.informativeText =
        "Close the review and its documents, release ownership or wait for its lease to expire, "
        + "and resolve all pending checkpoints, private drafts, and unacknowledged changes. "
        + "Every submitted feedback batch must be delivered and acknowledged. "
        + "Persistence and legacy annotation errors must be resolved first."
      alert.runModal()
      return
    }
    alert.messageText = "Permanently retire completed review history?"
    alert.informativeText =
      "This permanently removes the selected review's viewer-local history, including completed "
      + "feedback batches and acknowledgment history, and frees review capacity. "
      + "Markdown files and their version history are not deleted. Compact replay protection "
      + "is retained. This cannot be undone."
    let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 480, height: 26))
    for candidate in candidates {
      picker.addItem(withTitle: "\(candidate.title) — \(candidate.workspaceID)")
    }
    alert.accessoryView = picker
    alert.addButton(withTitle: "Retire History").hasDestructiveAction = true
    alert.addButton(withTitle: "Cancel")
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    do {
      try workspace.retireReview(candidates[picker.indexOfSelectedItem])
    } catch {
      let failure = NSAlert()
      failure.messageText = "Review history was not retired"
      failure.informativeText = error.localizedDescription
      failure.runModal()
    }
  }

  @objc private func previousTab(_ sender: Any?) {
    if let review = workspace.activeReview {
      review.stepTab(backwards: true)
    } else {
      NSApp.keyWindow?.selectPreviousTab(sender)
    }
  }

  @objc private func nextTab(_ sender: Any?) {
    if let review = workspace.activeReview {
      review.stepTab(backwards: false)
    } else {
      NSApp.keyWindow?.selectNextTab(sender)
    }
  }

  @objc private func detachCurrentTab(_ sender: Any?) {
    if let review = workspace.activeReview {
      if let document = review.selectedDocument { workspace.detachDraft(document) }
    } else {
      NSApp.keyWindow?.moveTabToNewWindow(sender)
    }
  }

  @objc private func previousReview(_ sender: Any?) { workspace.stepReview(backwards: true) }
  @objc private func nextReview(_ sender: Any?) { workspace.stepReview(backwards: false) }
  @objc private func detachReview(_ sender: Any?) {
    if let review = workspace.activeReview { workspace.detachReview(review) }
  }
  @objc private func mergeWindows(_ sender: Any?) {
    if workspace.activeReview != nil {
      workspace.mergeReviewWindows()
    } else {
      NSApp.keyWindow?.mergeAllWindows(sender)
    }
  }

  @objc private func toggleFeedback(_ sender: Any?) {
    guard let feedback = workspace.activeReview?.presentationModel else { return }
    if feedback.showing { feedback.showing = false } else { feedback.showDrafts() }
  }
  @objc private func sendFeedback(_ sender: Any?) {
    workspace.activeReview?.presentationModel.reviewAndSend()
  }
  @objc private func addGeneralFeedback(_ sender: Any?) {
    workspace.activeReview?.presentationModel.beginGeneral()
  }
  /// ⇧⌘C comments on the selected lines or file in Code changes, or on the selected document.
  @objc private func comment(_ sender: Any?) {
    if let keyReview {
      keyReview.addNote()
    } else if let review = workspace.activeReview, let path = review.selectedDocument?.fileURL.path
    {
      review.presentationModel.beginGeneral(path: path)
    }
  }
  @objc private func previousNote(_ sender: Any?) { keyReview?.nextNote(backwards: true) }
  @objc private func nextNote(_ sender: Any?) { keyReview?.nextNote() }
  @objc private func previousVisitedFile(_ sender: Any?) { keyReview?.navigate(backwards: true) }
  @objc private func nextVisitedFile(_ sender: Any?) { keyReview?.navigate(backwards: false) }
  @objc private func addRangeNote(_ sender: Any?) { keyReview?.showingRangeEditor = true }
  @objc private func changeComparison(_ sender: Any?) { keyReview?.showingComparisonEditor = true }
  @objc private func showPiComparison(_ sender: Any?) { keyReview?.showView(.pi) }
  @objc private func showUncommittedComparison(_ sender: Any?) {
    keyReview?.showView(.uncommitted)
  }
  @objc private func showCommitsComparison(_ sender: Any?) { keyReview?.showView(.commits) }
  @objc private func showBaseComparison(_ sender: Any?) { keyReview?.showView(.base) }
  @objc private func showOlderCommit(_ sender: Any?) { keyReview?.stepCommit(older: true) }
  @objc private func showNewerCommit(_ sender: Any?) { keyReview?.stepCommit(older: false) }
  @objc private func chooseComparisonBase(_ sender: Any?) { keyReview?.showingBaseChooser = true }

  static let upArrow = String(Character(UnicodeScalar(NSUpArrowFunctionKey)!))
  static let downArrow = String(Character(UnicodeScalar(NSDownArrowFunctionKey)!))

  private static let comparisonViews: [Selector: ReviewComparisonView] = [
    #selector(showPiComparison(_:)): .pi,
    #selector(showUncommittedComparison(_:)): .uncommitted,
    #selector(showCommitsComparison(_:)): .commits,
    #selector(showBaseComparison(_:)): .base,
  ]
  @objc private func nextReviewChange(_ sender: Any?) { keyReview?.nextChange() }
  @objc private func previousReviewChange(_ sender: Any?) { keyReview?.nextChange(backwards: true) }
  @objc private func toggleReviewFiles(_ sender: Any?) { keyReview?.toggleFiles() }

  func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
    let review = workspace.activeReview
    let available =
      review != nil && !workspace.hasPendingClose && review?.presentationModel.isSubmitting != true
    if menuItem.action == #selector(toggleFeedback(_:)) {
      menuItem.title = review?.presentationModel.showing == true ? "Hide Feedback" : "Show Feedback"
      return available
    }
    if menuItem.action == #selector(sendFeedback(_:)) {
      menuItem.title = review?.presentationModel.sendMenuTitle ?? "Review and Send Feedback…"
      guard available, let feedback = review?.presentationModel else { return false }
      return !feedback.showing || feedback.submissionEnabled
    }
    if menuItem.action == #selector(addGeneralFeedback(_:)) { return available }
    if menuItem.action == #selector(addRangeNote(_:)) {
      return available && keyReview?.canAnnotate == true
    }
    if menuItem.action == #selector(comment(_:)) {
      if let keyReview {
        menuItem.title =
          keyReview.selectedRange == nil ? "Comment on File" : "Comment on Selected Lines"
        return available && keyReview.canAnnotate
      }
      menuItem.title = review?.selectedDocument == nil ? "Comment" : "Comment on Document"
      return available && review?.selectedDocument != nil
    }
    if [#selector(previousNote(_:)), #selector(nextNote(_:))].contains(menuItem.action) {
      return available && keyReview?.canNavigateNotes == true
    }
    if menuItem.action == #selector(previousVisitedFile(_:)) {
      return available && keyReview?.canGoBack == true
    }
    if menuItem.action == #selector(nextVisitedFile(_:)) {
      return available && keyReview?.canGoForward == true
    }
    if [#selector(nextReviewChange(_:)), #selector(previousReviewChange(_:))].contains(
      menuItem.action)
    {
      return available && keyReview?.canNavigateChanges == true
    }
    if menuItem.action == #selector(toggleReviewFiles(_:)) {
      menuItem.title = keyReview?.filesVisible == true ? "Hide Files" : "Show Files"
      menuItem.state = keyReview?.filesVisible == true ? .on : .off
      return available && keyReview != nil && keyReview?.isLoading == false
    }
    if menuItem.action == #selector(changeComparison(_:)) {
      return available && keyReview != nil && keyReview?.isLoading == false
    }
    if let action = menuItem.action, let view = Self.comparisonViews[action] {
      menuItem.state = keyReview?.comparisonView == view ? .on : .off
      guard available, let model = keyReview else { return false }
      switch view {
      case .pi: return model.agentComparison != nil
      case .commits: return model.canShowCommits
      case .base: return model.canShowBase
      default: return true
      }
    }
    if menuItem.action == #selector(showOlderCommit(_:)) {
      return available && keyReview?.canStepOlderCommit == true
    }
    if menuItem.action == #selector(showNewerCommit(_:)) {
      return available && keyReview?.canStepNewerCommit == true
    }
    if menuItem.action == #selector(chooseComparisonBase(_:)) {
      return available && keyReview?.canShowBase == true
    }
    if menuItem.action == #selector(closeReviewWorkspace(_:)) {
      return workspace.activeReview != nil && !workspace.hasPendingClose
    }
    if menuItem.action == #selector(retrySavedWorkspaces(_:)) {
      return workspace.hasPendingRestoration && !workspace.hasPendingClose
    }
    if menuItem.action == #selector(retireCompletedReview(_:)) {
      return !workspace.hasPendingClose && !workspace.hasPendingRestoration
    }
    if menuItem.action == #selector(detachCurrentTab(_:)) {
      menuItem.title = review == nil ? "Move Tab to New Window" : "Detach Document to New Window"
      return !workspace.hasPendingClose && (review == nil || review?.selectedDocument != nil)
    }
    if [#selector(previousTab(_:)), #selector(nextTab(_:))].contains(menuItem.action) {
      let direction = menuItem.action == #selector(previousTab(_:)) ? "Previous" : "Next"
      menuItem.title = "Show \(direction) \(review == nil ? "Tab" : "Document")"
      return true
    }
    if menuItem.action == #selector(selectNumberedTab(_:)) {
      menuItem.title = "Show \(review == nil ? "Tab" : "Document") \(menuItem.tag)"
      return true
    }
    if [#selector(previousReview(_:)), #selector(nextReview(_:)), #selector(detachReview(_:))]
      .contains(menuItem.action)
    {
      return !workspace.hasPendingClose && (review?.window?.tabGroup?.windows.count ?? 0) > 1
    }
    if menuItem.action == #selector(mergeWindows(_:)) {
      menuItem.title = review == nil ? "Merge All Windows" : "Merge Review Windows"
      return !workspace.hasPendingClose && (review == nil || workspace.reviewGroups.count > 1)
    }
    if menuItem.action == #selector(reopenClosedTab(_:)) {
      return workspace.canReopenClosedTab
    }
    if menuItem.action == #selector(saveCurrentTab(_:)) {
      guard keyReview == nil, let tab = workspace.keyDocument else { return false }
      return (tab.hasUnsavedEdits || tab.displayMode == .edit)
        && !tab.editConflict && !tab.isSaving && !tab.isTransitioning
    }
    guard menuItem.action == #selector(performTextFinderAction(_:)) else { return true }
    guard let action = NSTextFinder.Action(rawValue: menuItem.tag) else { return false }
    if let keyReview {
      return action == .showFindInterface
        || ([.nextMatch, .previousMatch].contains(action) && keyReview.canFind)
    }
    return workspace.validateTextFinderAction(action)
  }

  @objc private func selectNumberedTab(_ sender: NSMenuItem) {
    workspace.focusTab(number: sender.tag)
  }

  func prepareSessionForTermination() {
    sessionSaveTask?.cancel()
    sessionSaveTask = nil
    saveSession()
    sessionSavingStopped = true
    workspace.onStateChange = nil
  }

  func restoreSessionIfNeeded() {
    guard !didRestoreSession else { return }
    didRestoreSession = true
    historyStore?.retryPendingMoves()
    historyStore?.pruneExpiredHistory()
    workspace.restore(sessionStore.load())
  }

  private func startControlServer() {
    guard controlServer == nil else { return }
    let server = ControlServer(instanceLock: instanceLock) { [weak self, workspace] request in
      if request.command == .review {
        let response = await workspace.reviewBridge.handle(request)
        self?.startObservingSession()
        if !workspace.isEmpty { self?.dismissWelcomeWindow() }
        return response
      }
      if request.command == .reviewOpen {
        do {
          guard let self, let path = request.path else {
            throw GitReviewError(message: "Review requires a local checkout path.")
          }
          try await workspace.openReview(URL(fileURLWithPath: path), focus: request.focus ?? true)
          self.dismissWelcomeWindow()
          self.startObservingSession()
          return workspace.controlResponse()
        } catch {
          return ControlResponse(
            ok: false, running: true, tabs: [], closedPaths: [], error: error.localizedDescription)
        }
      }
      let response =
        request.command == .checkDirty
        ? await workspace.handleDirtyCheck(request)
        : workspace.handleControlRequest(request)
      if request.command == .open, response.ok {
        self?.dismissWelcomeWindow()
        self?.startObservingSession()
      }
      return response
    }
    controlServer = server
    Task {
      do {
        try await server.start()
      } catch {
        if self.controlServer === server {
          self.controlServer = nil
        }
        FileHandle.standardError.write(
          Data("Could not start control socket: \(error.localizedDescription)\n".utf8)
        )
      }
    }
  }

  func startObservingSession() {
    guard workspace.onStateChange == nil, !sessionSavingStopped else { return }
    workspace.onStateChange = { [weak self] in
      self?.refreshWelcomeContent()
      self?.scheduleSessionSave()
    }
    scheduleSessionSave()
  }

  private func scheduleSessionSave() {
    guard sessionSaveTask == nil, !sessionSavingStopped else { return }
    sessionSaveTask = Task { [weak self] in
      do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
      guard let self else { return }
      sessionSaveTask = nil
      saveSession()
    }
  }

  private func saveSession() {
    sessionStore.save(workspace.session())
  }

  private var welcomeView: WelcomeView {
    WelcomeView(
      recoveryError: workspace.restorationError,
      retrySavedWorkspaces: { [weak self] in self?.retrySavedWorkspaces(nil) })
  }

  private func refreshWelcomeContent() {
    let host =
      welcomeWindowController?.window?.contentViewController as? NSHostingController<WelcomeView>
    host?.rootView = welcomeView
  }

  private func showWelcomeWindow(activate: Bool = true) {
    if let welcomeWindowController {
      refreshWelcomeContent()
      welcomeWindowController.window?.present(activating: activate)
      return
    }

    let window = NSWindow(
      contentRect: DocumentController.defaultFrame,
      styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered,
      defer: false
    )
    window.title = "Galley Proof"
    window.contentViewController = NSHostingController(rootView: welcomeView)
    window.isReleasedWhenClosed = false
    window.isRestorable = false
    window.tabbingMode = .disallowed
    window.center()
    let controller = NSWindowController(window: window)
    welcomeWindowController = controller
    window.present(activating: activate)
  }

  private func dismissWelcomeWindow() {
    welcomeWindowController?.close()
    welcomeWindowController = nil
  }

  private func buildMainMenu() {
    let mainMenu = NSMenu()

    let applicationItem = NSMenuItem()
    mainMenu.addItem(applicationItem)
    let applicationMenu = NSMenu()
    applicationItem.submenu = applicationMenu
    applicationMenu.addItem(
      withTitle: "About Galley Proof",
      action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
      keyEquivalent: ""
    )
    applicationMenu.addItem(.separator())
    applicationMenu.addItem(
      withTitle: "Quit Galley Proof",
      action: #selector(NSApplication.terminate(_:)),
      keyEquivalent: "q"
    )

    let fileItem = NSMenuItem()
    mainMenu.addItem(fileItem)
    let fileMenu = NSMenu(title: "File")
    fileItem.submenu = fileMenu
    addMenuItem(to: fileMenu, title: "Close Tab", action: #selector(closeCurrentTab(_:)), key: "w")
    addMenuItem(
      to: fileMenu, title: "Close Review Workspace",
      action: #selector(closeReviewWorkspace(_:)), key: "w", modifiers: [.command, .shift])
    addMenuItem(
      to: fileMenu,
      title: "Reopen Closed Tab",
      action: #selector(reopenClosedTab(_:)),
      key: "t",
      modifiers: [.command, .shift]
    )
    addMenuItem(
      to: fileMenu,
      title: "Save",
      action: #selector(saveCurrentTab(_:)),
      key: "s"
    )
    addMenuItem(
      to: fileMenu,
      title: "Reload",
      action: #selector(reloadCurrentTab(_:)),
      key: "r"
    )

    addMenuItem(
      to: fileMenu, title: "Retry saved workspaces",
      action: #selector(retrySavedWorkspaces(_:)), key: "")

    let editItem = NSMenuItem()
    mainMenu.addItem(editItem)
    let editMenu = NSMenu(title: "Edit")
    editItem.submenu = editMenu
    addUntargetedMenuItem(
      to: editMenu,
      title: "Undo",
      action: NSSelectorFromString("undo:"),
      key: "z"
    )
    addUntargetedMenuItem(
      to: editMenu,
      title: "Redo",
      action: NSSelectorFromString("redo:"),
      key: "z",
      modifiers: [.command, .shift]
    )
    editMenu.addItem(.separator())
    addUntargetedMenuItem(to: editMenu, title: "Cut", action: #selector(NSText.cut(_:)), key: "x")
    addUntargetedMenuItem(
      to: editMenu, title: "Paste", action: #selector(NSText.paste(_:)), key: "v")
    addUntargetedMenuItem(
      to: editMenu,
      title: "Copy",
      action: #selector(NSText.copy(_:)),
      key: "c"
    )
    addUntargetedMenuItem(
      to: editMenu,
      title: "Select All",
      action: #selector(NSText.selectAll(_:)),
      key: "a"
    )
    editMenu.addItem(.separator())

    let findItem = NSMenuItem(title: "Find", action: nil, keyEquivalent: "")
    let findMenu = NSMenu(title: "Find")
    findItem.submenu = findMenu
    editMenu.addItem(findItem)
    addTextFinderItem(
      to: findMenu,
      title: "Find…",
      action: .showFindInterface,
      key: "f"
    )
    addTextFinderItem(
      to: findMenu,
      title: "Find Next",
      action: .nextMatch,
      key: "g"
    )
    addTextFinderItem(
      to: findMenu,
      title: "Find Previous",
      action: .previousMatch,
      key: "g",
      modifiers: [.command, .shift]
    )
    addTextFinderItem(
      to: findMenu,
      title: "Use Selection for Find",
      action: .setSearchString,
      key: "e"
    )

    let reviewItem = NSMenuItem()
    let reviewMenu = NSMenu(title: "Review")
    reviewItem.submenu = reviewMenu
    addMenuItem(
      to: reviewMenu, title: "Retire Completed Review History…",
      action: #selector(retireCompletedReview(_:)), key: "")
    reviewMenu.addItem(.separator())
    mainMenu.addItem(reviewItem)
    addMenuItem(
      to: reviewMenu, title: "Show Feedback", action: #selector(toggleFeedback(_:)), key: "i",
      modifiers: [.command, .option])
    addMenuItem(
      to: reviewMenu, title: "Add Review Feedback", action: #selector(addGeneralFeedback(_:)),
      key: "")
    addMenuItem(
      to: reviewMenu, title: "Comment", action: #selector(comment(_:)), key: "c",
      modifiers: [.command, .shift])
    addMenuItem(
      to: reviewMenu, title: "Comment on Line Range…", action: #selector(addRangeNote(_:)), key: "")
    addMenuItem(
      to: reviewMenu, title: "Review and Send Feedback…", action: #selector(sendFeedback(_:)),
      key: "\r", modifiers: [.command, .shift])
    reviewMenu.addItem(.separator())
    addMenuItem(
      to: reviewMenu, title: "Pi’s Comparison", action: #selector(showPiComparison(_:)),
      key: "1", modifiers: [.command, .option])
    addMenuItem(
      to: reviewMenu, title: "Uncommitted Changes",
      action: #selector(showUncommittedComparison(_:)), key: "2", modifiers: [.command, .option])
    addMenuItem(
      to: reviewMenu, title: "Commits", action: #selector(showCommitsComparison(_:)), key: "3",
      modifiers: [.command, .option])
    addMenuItem(
      to: reviewMenu, title: "Changes Since Base", action: #selector(showBaseComparison(_:)),
      key: "4", modifiers: [.command, .option])
    addMenuItem(
      to: reviewMenu, title: "Older Commit", action: #selector(showOlderCommit(_:)), key: "[",
      modifiers: [.command, .option])
    addMenuItem(
      to: reviewMenu, title: "Newer Commit", action: #selector(showNewerCommit(_:)), key: "]",
      modifiers: [.command, .option])
    addMenuItem(
      to: reviewMenu, title: "Choose Base…", action: #selector(chooseComparisonBase(_:)),
      key: "b", modifiers: [.command, .option])
    addMenuItem(
      to: reviewMenu, title: "Compare Revisions…", action: #selector(changeComparison(_:)), key: "")
    reviewMenu.addItem(.separator())
    addMenuItem(
      to: reviewMenu, title: "Show Files", action: #selector(toggleReviewFiles(_:)), key: "s",
      modifiers: [.command, .control])
    addMenuItem(
      to: reviewMenu, title: "Previous Change", action: #selector(previousReviewChange(_:)),
      key: Self.upArrow, modifiers: [.command, .option])
    addMenuItem(
      to: reviewMenu, title: "Next Change", action: #selector(nextReviewChange(_:)),
      key: Self.downArrow, modifiers: [.command, .option])
    addMenuItem(
      to: reviewMenu, title: "Previous Note", action: #selector(previousNote(_:)),
      key: Self.upArrow, modifiers: [.command, .control])
    addMenuItem(
      to: reviewMenu, title: "Next Note", action: #selector(nextNote(_:)), key: Self.downArrow,
      modifiers: [.command, .control])
    addMenuItem(
      to: reviewMenu, title: "Back", action: #selector(previousVisitedFile(_:)), key: "[")
    addMenuItem(
      to: reviewMenu, title: "Forward", action: #selector(nextVisitedFile(_:)), key: "]")

    let windowItem = NSMenuItem()
    mainMenu.addItem(windowItem)
    let windowMenu = NSMenu(title: "Window")
    windowItem.submenu = windowMenu
    windowMenu.addItem(
      withTitle: "Minimize",
      action: #selector(NSWindow.performMiniaturize(_:)),
      keyEquivalent: "m"
    )
    windowMenu.addItem(
      withTitle: "Zoom",
      action: #selector(NSWindow.performZoom(_:)),
      keyEquivalent: ""
    )
    windowMenu.addItem(.separator())
    addMenuItem(
      to: windowMenu,
      title: "Show Previous Tab",
      action: #selector(previousTab(_:)),
      key: "[",
      modifiers: [.command, .shift]
    )
    addMenuItem(
      to: windowMenu,
      title: "Show Next Tab",
      action: #selector(nextTab(_:)),
      key: "]",
      modifiers: [.command, .shift]
    )
    addMenuItem(
      to: windowMenu,
      title: "Move Tab to New Window",
      action: #selector(detachCurrentTab(_:)),
      key: ""
    )
    windowMenu.addItem(.separator())
    addMenuItem(
      to: windowMenu, title: "Show Previous Review", action: #selector(previousReview(_:)),
      key: "\t", modifiers: [.control, .shift])
    addMenuItem(
      to: windowMenu, title: "Show Next Review", action: #selector(nextReview(_:)),
      key: "\t", modifiers: [.control])
    addMenuItem(
      to: windowMenu, title: "Move Review to New Window", action: #selector(detachReview(_:)),
      key: "")
    windowMenu.addItem(.separator())
    addMenuItem(
      to: windowMenu, title: "Merge All Windows", action: #selector(mergeWindows(_:)), key: "")
    addUntargetedMenuItem(
      to: windowMenu,
      title: "Show Tab Bar",
      action: #selector(NSWindow.toggleTabBar(_:)),
      key: ""
    )
    windowMenu.addItem(.separator())
    for number in 1...9 {
      let item = addMenuItem(
        to: windowMenu,
        title: "Show Tab \(number)",
        action: #selector(selectNumberedTab(_:)),
        key: String(number)
      )
      item.tag = number
    }
    windowMenu.addItem(.separator())
    windowMenu.addItem(
      withTitle: "Bring All to Front",
      action: #selector(NSApplication.arrangeInFront(_:)),
      keyEquivalent: ""
    )
    NSApp.windowsMenu = windowMenu
    NSApp.mainMenu = mainMenu
  }

  @discardableResult
  private func addMenuItem(
    to menu: NSMenu,
    title: String,
    action: Selector,
    key: String,
    modifiers: NSEvent.ModifierFlags = [.command]
  ) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
    item.keyEquivalentModifierMask = modifiers
    item.target = self
    menu.addItem(item)
    return item
  }

  private func addTextFinderItem(
    to menu: NSMenu,
    title: String,
    action: NSTextFinder.Action,
    key: String,
    modifiers: NSEvent.ModifierFlags = [.command]
  ) {
    let item = addMenuItem(
      to: menu,
      title: title,
      action: #selector(performTextFinderAction(_:)),
      key: key,
      modifiers: modifiers
    )
    item.tag = action.rawValue
  }

  @discardableResult
  private func addUntargetedMenuItem(
    to menu: NSMenu,
    title: String,
    action: Selector,
    key: String,
    modifiers: NSEvent.ModifierFlags = [.command]
  ) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
    item.keyEquivalentModifierMask = modifiers
    menu.addItem(item)
    return item
  }
}
