import AppKit
import Foundation

@MainActor
final class WorkspaceController {
  private struct ClosedTab {
    let fileURL: URL
    let neighborURL: URL?
    let insertBeforeNeighbor: Bool
    let frameDescriptor: String?
    let workspaceID: String?
    let role: ReviewDraftRole?
  }

  var onStateChange: (() -> Void)?
  private(set) var controllers: [DocumentController] = []
  private(set) var reviews: [String: ReviewWorkspaceWindow] = [:]
  private var closedReviews: [String: ReviewWorkspaceSession] = [:]
  private var closedTabs: [ClosedTab] = []
  private var pendingRestoration: ViewerSession?
  private(set) var restorationError: String?
  var hasPendingRestoration: Bool { pendingRestoration != nil }
  private let historyStore: DocumentHistoryStore?
  private let postingMonitor: PostingMonitor?
  private let reviewStore: ReviewMetadataStore
  private let suppressWindowPresentation: Bool
  private weak var lastFocusedController: DocumentController?
  private weak var lastFocusedWindow: NSWindow?
  private weak var lastFocusedReviewGroup: NSWindowTabGroup?
  private var reviewGroupObservations: [NSKeyValueObservation] = []
  let closeCoordinator = CloseCoordinator()
  private var stateChangeDepth = 0
  private var stateChangePending = false
  private let reviewClock: () -> Date
  private let agentStore: AgentReviewStore
  lazy var reviewBridge: WorkspaceReviewBridge = {
    let bridge = WorkspaceReviewBridge(
      workspace: self, store: agentStore, metadataStore: reviewStore, clock: reviewClock,
      automaticUpdates: !suppressWindowPresentation)
    bridge.controller.retirementBlocker = { [weak self] id in
      guard let self else { return "Viewer workspace is unavailable." }
      return reviewRetirementBlocker(id)
    }
    return bridge
  }()
  var registeredSessions: [String: PiSessionRegistration] = [:]

  var isEmpty: Bool { controllers.isEmpty && reviews.isEmpty }
  var hasPendingClose: Bool { closeCoordinator.isPending }
  var orderedReviews: [ReviewWorkspaceWindow] {
    reviews.values.sorted { $0.id < $1.id }
  }
  private var currentWindow: NSWindow? {
    if let window = NSApplication.shared.keyWindow {
      return window.tabGroup?.selectedWindow ?? window
    }
    let selected = lastFocusedWindow?.tabGroup?.selectedWindow ?? lastFocusedWindow
    if review(for: selected) != nil || controller(for: selected) != nil { return selected }
    return lastFocusedReviewGroup?.selectedWindow
  }
  var activeReview: ReviewWorkspaceWindow? {
    review(for: currentWindow)
  }
  var keyReview: RepositoryReviewModel? {
    guard let review = activeReview, review.acceptsCodeCommands else { return nil }
    return review.model
  }
  var keyDocument: DocumentTab? {
    if let review = activeReview { return review.selectedDocument?.tab }
    return controller(for: currentWindow)?.tab
  }

  init(
    historyStore: DocumentHistoryStore? = nil, postingMonitor: PostingMonitor? = nil,
    suppressWindowPresentation: Bool = false,
    reviewStore: ReviewMetadataStore = ReviewMetadataStore(),
    agentStore: AgentReviewStore? = nil, reviewClock: @escaping () -> Date = Date.init
  ) {
    self.historyStore = historyStore
    self.postingMonitor = postingMonitor
    self.suppressWindowPresentation = suppressWindowPresentation
    self.reviewStore = reviewStore
    self.agentStore = agentStore ?? AgentReviewStore(fileURL: reviewStore.agentStateURL)
    self.reviewClock = reviewClock
    closeCoordinator.onPendingChange = { [weak self] pending in
      guard let self else { return }
      if pending { beginStateChange() }
      for document in controllers { document.tab.setTerminationPending(pending) }
      for review in reviews.values {
        if pending, review.presentationModel.focusedEditor == "general" {
          review.window?.endEditing(for: nil)
        }
        review.presentationModel.closePending = pending
        review.updateControls()
      }
      if !pending { endStateChange() }
    }
    closeCoordinator.flushFeedback = { [weak self] ids in
      guard let self else { return false }
      return ids.compactMap { reviews[$0] }.allSatisfy { reviewBridge.flushFeedback(in: $0) }
    }
    postingMonitor?.canAutoClose = { [weak self] in self?.canAutoClose(tabID: $0) ?? false }
    postingMonitor?.onAutoClose = { [weak self] id in
      self?.controllers.first { $0.tab.id == id }?.requestClose()
    }
  }

  func beginStateChange() { stateChangeDepth += 1 }
  func endStateChange() {
    stateChangeDepth -= 1
    if stateChangeDepth == 0, stateChangePending {
      stateChangePending = false
      onStateChange?()
    }
  }
  private func stateDidChange() {
    if stateChangeDepth > 0 { stateChangePending = true } else { onStateChange?() }
  }

  @discardableResult
  func open(_ inputURL: URL, focus: Bool = true) -> DocumentController {
    open(inputURL, focus: focus, restoring: nil)
  }

  func openWithoutChangingSelection(_ inputURL: URL) {
    let selectedWindow = targetWindowForNewDocument?.tabGroup?.selectedWindow
    let controller = open(inputURL, focus: false)
    if controller.isStandalone, let selectedWindow, controller.window !== selectedWindow,
      controller.window?.tabGroup === selectedWindow.tabGroup
    {
      controller.window?.tabGroup?.selectedWindow = selectedWindow
      postingMonitor?.documentDidDeselect(controller.tab)
      if let previous = self.controller(for: selectedWindow) {
        postingMonitor?.documentDidSelect(previous.tab)
      }
    }
  }

  private func open(_ inputURL: URL, focus: Bool, restoring closed: ClosedTab?)
    -> DocumentController
  {
    beginStateChange()
    defer { endStateChange() }
    let url = inputURL.canonicalFileURL
    if let existing = controllers.first(where: { $0.fileURL == url }) {
      if focus { focusController(existing) }
      return existing
    }
    let neighbor = closed?.neighborURL.flatMap { neighbor in
      controllers.first { $0.isStandalone && $0.fileURL == neighbor }?.window
    }
    let target = closed == nil ? targetWindowForNewDocument : neighbor
    let previous = controller(for: target?.tabGroup?.selectedWindow ?? target)
    let frame = target?.frameDescriptor ?? closed?.frameDescriptor
    let document = makeController(fileURL: url, frame: frame)
    if let target, let window = document.window {
      target.addTabbedWindow(
        window, ordered: closed?.insertBeforeNeighbor == true ? .below : .above)
      window.tabGroup?.selectedWindow = window
      if let previous { postingMonitor?.documentDidDeselect(previous.tab) }
      postingMonitor?.documentDidSelect(document.tab)
    } else if frame == nil {
      document.window?.center()
    }
    if focus { focusController(document) }
    stateDidChange()
    return document
  }

  @discardableResult
  func openReview(_ url: URL, focus: Bool = true) async throws -> ReviewWorkspaceWindow {
    guard !hasPendingRestoration else {
      throw GitReviewError(
        message: restorationError ?? "Retry saved workspaces before opening a review.")
    }
    guard !hasPendingClose else {
      throw GitReviewError(message: "A close operation is in progress.")
    }
    let repository = try await Task.detached { try GitReviewRepository.discover(at: url) }.value
    guard !hasPendingClose else {
      throw GitReviewError(message: "A close operation is in progress.")
    }
    beginStateChange()
    defer { endStateChange() }
    let review: ReviewWorkspaceWindow
    if let existing = reviews[repository.root.path] {
      review = existing
      if review.model == nil { review.retryRepository() }
    } else {
      let target = targetWindowForNewReview
      if reviewBridge.controller.isRetired(workspaceID: repository.root.path) {
        // This is an explicit human open, not restoration from a saved session row.
        try reviewBridge.controller.observeWorkspace(
          workspaceID: repository.root.path, drafts: [], isOpen: false,
          root: repository.root.path, title: repository.root.lastPathComponent,
          reopeningRetiredReview: true)
      }
      let saved = closedReviews.removeValue(forKey: repository.root.path)
      review = makeReview(root: repository.root, repository: repository, saved: saved)
      if let saved { restoreDrafts(saved, in: review) }
      groupReview(review, with: target)
    }
    if focus { focusReview(review) }
    stateDidChange()
    return review
  }

  @discardableResult
  func attachDraft(
    _ inputURL: URL, to review: ReviewWorkspaceWindow, role: ReviewDraftRole, focus: Bool = true
  ) throws -> DocumentController {
    beginStateChange()
    defer { endStateChange() }
    guard reviews[review.id] === review, !hasPendingClose else {
      throw GitReviewError(message: "The review workspace is closing.")
    }
    let url = inputURL.canonicalFileURL
    if let existing = review.drafts.first(where: { $0.document.fileURL == url }) {
      guard existing.role == role else {
        throw GitReviewError(message: "Detach this draft before changing its role.")
      }
      if focus { focusController(existing.document) }
      return existing.document
    }
    if let saved = review.state.drafts.first(where: { $0.path == url.path }), saved.role != role {
      throw GitReviewError(message: "Remove this attachment before changing its role.")
    }
    guard
      role != .body
        || !review.state.drafts.contains(where: { $0.role == .body && $0.path != url.path })
    else {
      throw GitReviewError(
        message: "This workspace already has a primary body. Detach it before attaching another.")
    }
    let document: DocumentController
    if let existing = controllers.first(where: { $0.fileURL == url }) {
      guard existing.reviewWorkspace == nil else {
        throw GitReviewError(
          message: "This draft belongs to another workspace. Detach it there first.")
      }
      document = existing
    } else {
      document = makeController(fileURL: url, standalone: false)
    }
    review.addDocument(document, role: role, focus: focus)
    reviewBridge.documentAttached(document, to: review)
    if focus {
      focusController(document)
    } else {
      postingMonitor?.documentDidDeselect(document.tab)
    }
    stateDidChange()
    return document
  }

  func detachDraft(_ document: DocumentController, focus: Bool = true) {
    beginStateChange()
    defer { endStateChange() }
    guard let review = document.reviewWorkspace, !hasPendingClose,
      !review.presentationModel.isSubmitting, reviewBridge.flushFeedback(in: review)
    else {
      return
    }
    let frame = review.window?.frameDescriptor
    reviewBridge.documentDetached(document)
    review.removeDocument(document)
    document.makeStandalone(frameDescriptor: frame)
    if focus { focusController(document) }
    stateDidChange()
  }

  private func makeReview(
    root: URL?, repository: GitReviewRepository? = nil, saved: ReviewWorkspaceSession? = nil
  )
    -> ReviewWorkspaceWindow
  {
    let review = ReviewWorkspaceWindow(
      root: root, id: saved?.id, title: saved?.title,
      repository: repository,
      restoredComparison: reviewBridge.controller.committedComparison(
        workspaceID: saved?.id ?? root?.path ?? ""),
      store: reviewStore, frame: saved?.frame,
      suppressWindowPresentation: suppressWindowPresentation,
      state: ReviewWorkspaceState(
        drafts: saved?.drafts ?? [], selectedDraftPath: saved?.selectedDraftPath),
      closeCoordinator: closeCoordinator, clock: reviewClock)
    reviews[review.id] = review
    review.onRetryAttachment = { [weak self] review, draft in
      self?.restoreDraft(draft, in: review, retry: true)
    }
    review.onSelectionChange = { [weak self] review, previous in
      guard let self else { return }
      if let previous { postingMonitor?.documentDidDeselect(previous.tab) }
      if let selected = review.selectedDocument { postingMonitor?.documentDidSelect(selected.tab) }
      if review.window?.isKeyWindow == true {
        recordFocus(review.selectedDocument, window: review.window)
      }
    }
    review.onBecameKey = { [weak self] review in
      self?.recordFocus(review.selectedDocument, window: review.window)
      self?.stateDidChange()
    }
    review.onStepReview = { [weak self, weak review] backwards in
      guard let self, let review, activeReview === review else { return }
      stepReview(backwards: backwards)
    }
    review.onStateChange = { [weak self, weak review] in
      guard let self, let review else { return }
      reviewBridge.workspaceChanged(review)
      stateDidChange()
    }
    review.onWillClose = { [weak self] saved in
      try self?.reviewBridge.workspacesWillClose([saved])
      self?.closedReviews[saved.id] = saved
    }
    review.onClose = { [weak self, weak review] in
      guard let self, let review else { return }
      reviews.removeValue(forKey: review.id)
      reviewBridge.workspaceClosed(review)
      observeReviewGroups()
      stateDidChange()
    }
    observeReviewGroups()
    reviewBridge.configure(review)
    return review
  }

  /// Synchronous presentation after the bridge validates a complete checkpoint.
  func openWorkspace(_ saved: ReviewWorkspaceSession, repository: GitReviewRepository? = nil)
    -> ReviewWorkspaceWindow
  {
    if let existing = reviews[saved.id] { return existing }
    let target = targetWindowForNewReview
    let closed = closedReviews.removeValue(forKey: saved.id)
    var restoring = saved
    restoring.frame = saved.frame ?? closed?.frame
    let review = makeReview(
      root: restoring.root.map { URL(fileURLWithPath: $0) }, repository: repository,
      saved: restoring)
    restoreDrafts(restoring, in: review)
    groupReview(review, with: target)
    // The first background checkpoint has no visible review tab group to join.
    if target == nil, !suppressWindowPresentation { review.window?.orderBack(nil) }
    stateDidChange()
    return review
  }

  func restore(_ session: ViewerSession) {
    guard isEmpty, !hasPendingRestoration else { return }
    pendingRestoration = session
    restorePendingWindows(reload: false)
  }

  func retrySavedWorkspaces() {
    guard hasPendingRestoration, !hasPendingClose else { return }
    restorePendingWindows(reload: true)
  }

  private func restorePendingWindows(reload: Bool) {
    guard var restored = pendingRestoration else { return }
    beginStateChange()
    defer {
      stateDidChange()
      endStateChange()
    }
    do {
      // Review mutations are gated while recovery is pending. Re-read repaired storage rather
      // than writing a failed migration's in-memory intent over it.
      if reload { try reviewBridge.controller.reloadForRestoration() }
      restored.reviews = try reviewBridge.controller.restorePresentations(restored.reviews) {
        root in
        FileManager.default.fileExists(atPath: reviewStore.url(for: root).path)
          && (try? reviewStore.load(root: root)) != nil
      }
    } catch {
      restorationError =
        "Saved workspaces could not be restored: \(error.localizedDescription) "
        + "The saved layout is retained. Resolve the storage problem, then Retry saved workspaces."
      return
    }
    reviewBridge.withoutPresentationObservation { restoreWindows(restored) }
    pendingRestoration = nil
    restorationError = nil
    // Persist ownership-conflict placeholders as observed availability, so a later launch does
    // not silently adopt the standalone documents that this recovery deliberately kept separate.
    for review in orderedReviews
    where review.state.drafts
      != reviewBridge.controller.presentation(workspaceID: review.id)?.drafts
    {
      reviewBridge.workspaceChanged(review)
    }
  }

  private func restoreWindows(_ session: ViewerSession) {
    beginStateChange()
    defer { endStateChange() }
    // Restore attachments first so a file appearing twice in saved state has one editing owner.
    for saved in session.reviews {
      guard !reviewBridge.controller.isRetired(workspaceID: saved.id) else { continue }
      let root = saved.root.map { URL(fileURLWithPath: $0).standardizedFileURL }
      guard reviews[saved.id] == nil else { continue }
      if !saved.isOpen {
        closedReviews[saved.id] = saved
        continue
      }
      let review = makeReview(root: root, saved: saved)
      restoreDrafts(saved, in: review)
    }
    // Missing group metadata means legacy separate windows, not permission to merge them.
    var grouped = Set<String>()
    for saved in session.reviewWindows {
      let members = saved.reviewIDs.compactMap { id -> ReviewWorkspaceWindow? in
        guard let review = reviews[id], grouped.insert(id).inserted else { return nil }
        return review
      }
      guard let first = members.first, let window = first.window else { continue }
      for review in members.dropFirst() { groupReview(review, with: window) }
      let selected = members.first { $0.id == saved.selectedReviewID } ?? first
      window.tabGroup?.selectedWindow = selected.window
    }
    for group in reviewGroups {
      let selected = review(for: group.first?.window?.tabGroup?.selectedWindow) ?? group.first
      selected?.focus(activate: false)
    }
    for saved in session.windows {
      var group: [DocumentController] = []
      for path in saved.openFilePaths where FileManager.default.isReadableFile(atPath: path) {
        let url = URL(fileURLWithPath: path).canonicalFileURL
        guard !controllers.contains(where: { $0.fileURL == url }) else { continue }
        group.append(makeController(fileURL: url, frame: saved.frame))
      }
      guard let firstWindow = group.first?.window else { continue }
      for document in group.dropFirst().reversed() {
        if let window = document.window { firstWindow.addTabbedWindow(window, ordered: .above) }
      }
      if saved.frame == nil { firstWindow.center() }
      if let selected = group.first(where: { $0.fileURL.path == saved.selectedFilePath })
        ?? group.last
      {
        focusController(selected, activate: false)
      }
    }
    if let id = session.frontmostReviewID, let review = reviews[id] {
      focusReview(review, activate: false)
    } else if let path = session.frontmostFilePath,
      let document = controllers.first(where: { $0.fileURL.path == path })
    {
      focusController(document, activate: false)
    } else if standaloneGroups.isEmpty, let review = orderedReviews.first {
      focusReview(review, activate: false)
    }
    refreshWindowTitles()
  }

  private func restoreDrafts(_ saved: ReviewWorkspaceSession, in review: ReviewWorkspaceWindow) {
    for draft in saved.drafts { restoreDraft(draft, in: review) }
    review.selectDraft(path: saved.selectedDraftPath)
  }

  private func restoreDraft(
    _ draft: ReviewDraftSession, in review: ReviewWorkspaceWindow, retry: Bool = false
  ) {
    if let reason = draft.unavailableReason, !retry {
      review.showUnavailableAttachment(draft, error: reason)
      return
    }
    // Recovery must not adopt a standalone editor opened while storage was unavailable.
    // Explicit attachment can move it later; restoration only retains an unavailable placeholder.
    if hasPendingRestoration,
      let existing = controllers.first(where: {
        $0.fileURL == URL(fileURLWithPath: draft.path).canonicalFileURL
      }), existing.reviewWorkspace !== review
    {
      review.showUnavailableAttachment(
        draft,
        error: "This document is already open. Attach it explicitly to move it into this review.")
      return
    }
    // Missing files retain a document with a read error; ownership conflicts retain a placeholder.
    do {
      try attachDraft(URL(fileURLWithPath: draft.path), to: review, role: draft.role, focus: false)
    } catch { review.showUnavailableAttachment(draft, error: error.localizedDescription) }
  }

  func session() -> ViewerSession {
    let groups = standaloneGroups.map { group in
      let selected = selectedController(in: group) ?? group.last
      return ViewerWindowSession(
        openFilePaths: group.map(\.fileURL.path),
        selectedFilePath: selected?.fileURL.path, frame: selected?.window?.frameDescriptor)
    }
    let review = activeReview
    let document = review?.selectedDocument ?? controller(for: currentWindow)
    let live = ViewerSession(
      windows: groups,
      frontmostFilePath: document?.fileURL.path
        ?? (review == nil ? groups.first?.selectedFilePath : nil),
      reviews: (Array(closedReviews.values)
        + orderedReviews.filter { !$0.isClosed }.map { $0.session() })
        .map { saved in
          var saved = saved
          saved.presentationRevision =
            reviewBridge.controller.presentation(workspaceID: saved.id)?.presentationRevision
          return saved
        }.sorted { $0.id < $1.id },
      reviewWindows: reviewGroups.map { group in
        ReviewWindowSession(
          reviewIDs: group.map(\.id),
          selectedReviewID: self.review(for: group.first?.window?.tabGroup?.selectedWindow)?.id
            ?? group.first?.id)
      },
      frontmostReviewID: review?.isClosed == false ? review?.id : nil)
    guard var pending = pendingRestoration else { return live }
    // Keep unrecovered layout even when the debounced save or quit runs with no windows.
    // Documents opened during recovery also survive quit, without duplicate editing owners.
    let livePaths = Set(controllers.map(\.fileURL))
    pending.windows = pending.windows.compactMap { window in
      var window = window
      window.openFilePaths.removeAll {
        livePaths.contains(URL(fileURLWithPath: $0).canonicalFileURL)
      }
      guard !window.openFilePaths.isEmpty else { return nil }
      if let selected = window.selectedFilePath, !window.openFilePaths.contains(selected) {
        window.selectedFilePath = window.openFilePaths.last
      }
      return window
    }
    pending.windows += live.windows
    pending.frontmostFilePath = live.frontmostFilePath ?? pending.frontmostFilePath
    return pending
  }

  func reviewRetirementCandidates() -> [AgentReviewRetirementCandidate] {
    reviewBridge.controller.retirementCandidates()
  }

  func retireReview(_ candidate: AgentReviewRetirementCandidate) throws {
    guard !hasPendingRestoration else {
      throw GitReviewError(
        message: restorationError ?? "Retry saved workspaces before retiring reviews.")
    }
    // The domain rechecks this coordinator's live blocker immediately before its atomic save.
    try reviewBridge.controller.retireReview(candidate)
    ViewerProfile.defaults.removeObject(
      forKey: WorkspaceTargetStatus.storageKey(candidate.workspaceID))
    closedReviews.removeValue(forKey: candidate.workspaceID)
    stateDidChange()
  }

  private func reviewRetirementBlocker(_ id: String) -> String? {
    if hasPendingClose { return "A close operation is pending." }
    if reviews[id] != nil { return "The review still has a live window." }
    let record = reviewBridge.controller.inspect(id)
    let paths = Set(
      (closedReviews[id]?.drafts.map(\.path) ?? []) + (record?.drafts.map(\.path) ?? [])
        + (record?.changes.compactMap(\.path) ?? []))
    if controllers.contains(where: { paths.contains($0.fileURL.path) }) {
      return "A document from this review is still open. Close it before retiring the review."
    }
    return nil
  }

  var canReopenClosedTab: Bool {
    closedTabs.contains { canReopen($0) }
  }
  private func canReopen(_ closed: ClosedTab) -> Bool {
    (closed.workspaceID != nil || FileManager.default.isReadableFile(atPath: closed.fileURL.path))
      && !controllers.contains { $0.fileURL == closed.fileURL }
  }
  @discardableResult
  func reopenClosedTab() -> Bool {
    guard !hasPendingClose else { return false }
    while let closed = closedTabs.popLast() {
      guard canReopen(closed) else { continue }
      if let id = closed.workspaceID, let review = reviews[id], let role = closed.role {
        if (try? attachDraft(closed.fileURL, to: review, role: role)) != nil { return true }
      } else {
        _ = open(closed.fileURL, focus: true, restoring: closed)
        return true
      }
    }
    return false
  }

  func focusTab(number: Int) {
    if let activeReview {
      activeReview.selectTab(number: number)
      return
    }
    guard number > 0, let window = NSApplication.shared.keyWindow,
      let windows = window.tabGroup?.windows,
      number <= windows.count
    else { return }
    window.tabGroup?.selectedWindow = windows[number - 1]
    windows[number - 1].makeKeyAndOrderFront(nil)
  }
  func reloadKeyDocument() { keyDocument?.forceRefresh() }
  func performTextFinderAction(_ action: NSTextFinder.Action) {
    keyDocument?.performTextFinderAction(action)
  }
  func validateTextFinderAction(_ action: NSTextFinder.Action) -> Bool {
    keyDocument?.validateTextFinderAction(action) ?? false
  }
  func focusFrontmost(activate: Bool = true) {
    if let activeReview {
      focusReview(activeReview, activate: activate)
    } else if let lastFocusedController, !lastFocusedController.isClosed {
      focusController(lastFocusedController, activate: activate)
    } else if let review = orderedReviews.first {
      focusReview(review, activate: activate)
    } else if let document = controllers.first {
      focusController(document, activate: activate)
    }
  }
  func closeAll() {
    guard orderedReviews.allSatisfy(\.canPrepareClose) else { return }
    closeCoordinator.request(
      documents: controllers, workspaceIDs: Set(reviews.keys),
      noteEditors: orderedReviews.compactMap(\.model),
      confirm: { self.orderedReviews.allSatisfy { $0.confirmClosing() } },
      commit: { self.acceptClosingReviews() },
      finish: {
        for review in self.orderedReviews { review.finishClosing(accepted: true) }
        for document in Array(self.controllers) { document.finishClosing() }
      })
  }
  /// Accept the complete workspace set durably before any transaction discards an editor.
  func acceptClosingReviews() -> Bool {
    let closing = orderedReviews
    let saved = closing.map { review in
      var saved = review.session()
      saved.isOpen = false
      return saved
    }
    do {
      try reviewBridge.workspacesWillClose(saved)
      for session in saved { closedReviews[session.id] = session }
      return true
    } catch {
      for review in closing { review.presentationModel.error = error.localizedDescription }
      return false
    }
  }

  /// The owner request committed this exact session with its lease release. Do not run
  /// the interactive close coordinator or accept the same snapshot a second time.
  func finishOwnerClose(_ review: ReviewWorkspaceWindow, saved: ReviewWorkspaceSession) {
    beginStateChange()
    defer { endStateChange() }
    closedReviews[saved.id] = saved
    review.finishClosing(accepted: true)
  }

  func closeAllDocuments() {
    closeCoordinator.request(documents: controllers) {
      for document in Array(self.controllers) { document.finishClosing() }
      for review in self.orderedReviews {
        for draft in review.state.drafts { review.removeUnavailableAttachment(path: draft.path) }
      }
    }
  }
  /// The application has accepted quit and saved the open-session snapshot.
  func closeAllForShutdown() {
    reviewBridge.stop()
    for review in orderedReviews { review.finishClosing(accepted: true) }
    for document in Array(controllers) { document.finishClosing() }
  }

  private func review(for window: NSWindow?) -> ReviewWorkspaceWindow? {
    guard let window else { return nil }
    return reviews.values.first { !$0.isClosed && $0.window === window }
  }

  var reviewGroups: [[ReviewWorkspaceWindow]] {
    var seen = Set<ObjectIdentifier>()
    return orderedReviews.filter { !$0.isClosed }.compactMap { review in
      guard let window = review.window,
        seen.insert(ObjectIdentifier(window.tabGroup ?? window)).inserted
      else { return nil }
      return (window.tabGroup?.windows ?? [window]).compactMap { self.review(for: $0) }
    }
  }

  private var targetWindowForNewReview: NSWindow? {
    let recent = review(for: lastFocusedReviewGroup?.selectedWindow)
    let window = (activeReview ?? recent ?? orderedReviews.first)?.window
    return window?.tabGroup?.selectedWindow ?? window
  }

  /// Only a new presentation joins a group. Updating an existing review never moves its tab.
  private func groupReview(_ review: ReviewWorkspaceWindow, with target: NSWindow?) {
    guard let target, let window = review.window, target !== window else { return }
    let selected = target.tabGroup?.selectedWindow ?? target
    target.tabGroup?.addWindow(window)
    target.tabGroup?.selectedWindow = selected
    observeReviewGroups()
  }

  private func observeReviewGroups() {
    reviewGroupObservations = reviewGroups.flatMap { reviews -> [NSKeyValueObservation] in
      guard let group = reviews.first?.window?.tabGroup else { return [] }
      // Native drag, reorder, tear-off, and selection also need durable session snapshots.
      return [
        group.observe(\.windows) { [weak self] _, _ in
          Task { @MainActor [weak self] in
            self?.observeReviewGroups()
            self?.reviewGroupSelectionChanged()
          }
        },
        group.observe(\.selectedWindow) { [weak self] _, _ in
          Task { @MainActor [weak self] in self?.reviewGroupSelectionChanged() }
        },
      ]
    }
  }

  private func reviewGroupSelectionChanged() {
    if let review = activeReview { recordFocus(review.selectedDocument, window: review.window) }
    stateDidChange()
  }

  func stepReview(backwards: Bool) {
    guard !hasPendingClose, let current = activeReview,
      let group = reviewGroups.first(where: { $0.contains { $0 === current } }),
      let index = group.firstIndex(where: { $0 === current }), group.count > 1
    else { return }
    focusReview(group[(index + (backwards ? group.count - 1 : 1)) % group.count])
    stateDidChange()
  }

  func detachReview(_ review: ReviewWorkspaceWindow) {
    guard !hasPendingClose, let window = review.window,
      let group = window.tabGroup, group.windows.count > 1
    else { return }
    group.removeWindow(window)
    focusReview(review)
    observeReviewGroups()
    stateDidChange()
  }

  func mergeReviewWindows() {
    guard !hasPendingClose, let current = activeReview, let target = current.window else { return }
    beginStateChange()
    defer { endStateChange() }
    for review in reviewGroups.flatMap({ $0 }) where review.window?.tabGroup !== target.tabGroup {
      groupReview(review, with: target)
    }
    focusReview(current)
    stateDidChange()
  }

  func reviewFocusBlocker(for id: String) -> ReviewUpdateBlocker? {
    let target = reviews[id]?.window ?? targetWindowForNewReview
    let selectedWindow = target?.tabGroup?.selectedWindow ?? target
    let current = currentWindow
    if hasPendingClose || NSApplication.shared.modalWindow != nil || current?.isSheet == true
      || current?.attachedSheet != nil || selectedWindow?.attachedSheet != nil
      || target?.attachedSheet != nil
    {
      return ReviewUpdateBlocker(.human, "Cannot switch reviews during a close or dialog.")
    }
    if let tab = controller(for: current)?.tab,
      tab.displayMode == .edit || tab.hasUnsavedEdits || tab.isSaving || tab.isTransitioning
    {
      return ReviewUpdateBlocker(.human, "Cannot leave an active Markdown editor.")
    }
    // Selecting a tab can displace the current review in another window group as well as
    // the selected tab in the destination group.
    let now = reviewClock()
    for case let selected? in [review(for: current), review(for: selectedWindow)]
    where selected.id != id && !selected.canSelectAutomatically(now: now) {
      if let blocker = selected.automaticUpdateBlocker(now: now) {
        return ReviewUpdateBlocker(blocker.kind, "Cannot switch review tabs: \(blocker.message)")
      }
      return ReviewUpdateBlocker(
        .interaction, "Waiting for one minute of inactivity before switching review tabs.")
    }
    return nil
  }

  private var targetWindowForNewDocument: NSWindow? {
    if let lastFocusedController, lastFocusedController.isStandalone,
      !lastFocusedController.isClosed
    {
      return lastFocusedController.window
    }
    if let document = controller(for: NSApplication.shared.keyWindow), document.isStandalone {
      return document.window
    }
    guard let window = controllers.first(where: \.isStandalone)?.window else { return nil }
    return window.tabGroup?.selectedWindow ?? window
  }
  private var standaloneGroups: [[DocumentController]] {
    var seen = Set<ObjectIdentifier>()
    return controllers.filter(\.isStandalone).compactMap { document in
      guard let window = document.window,
        seen.insert(ObjectIdentifier(window.tabGroup ?? window)).inserted
      else { return nil }
      return (window.tabGroup?.windows ?? [window]).compactMap { controller(for: $0) }
    }
  }
  var documentGroups: [[DocumentController]] {
    standaloneGroups + orderedReviews.map { $0.drafts.map(\.document) }
  }
  func selectedController(in group: [DocumentController]) -> DocumentController? {
    guard let document = group.first else { return nil }
    if let review = document.reviewWorkspace { return review.selectedDocument }
    return controller(for: document.window?.tabGroup?.selectedWindow ?? document.window)
  }
  private func controller(for window: NSWindow?) -> DocumentController? {
    guard let window else { return nil }
    return controllers.first { $0.isStandalone && $0.window === window }
  }

  private func makeController(fileURL: URL, frame: String? = nil, standalone: Bool = true)
    -> DocumentController
  {
    let document = DocumentController(
      fileURL: fileURL, frameDescriptor: frame,
      historyStore: historyStore, postingMonitor: postingMonitor,
      suppressWindowPresentation: suppressWindowPresentation, standalone: standalone,
      closeCoordinator: closeCoordinator)
    controllers.append(document)
    document.tab.setTerminationPending(hasPendingClose)
    document.tab.canMoveDocument = { [weak self, weak document] destination in
      guard let self, let document else { return false }
      return !controllers.contains { $0 !== document && $0.fileURL == destination }
        && !(document.reviewWorkspace?.state.drafts.contains {
          $0.path == destination.path && $0.path != document.fileURL.path
        } ?? false)
    }
    document.onBecameKey = { [weak self] document in
      self?.recordFocus(document, window: document.window)
      self?.stateDidChange()
    }
    reviewBridge.documentCreated(document)
    document.onCloseRequested = { [weak self] document in
      self?.rememberClosedTab(document)
      self?.reviewBridge.documentWillClose(document)
    }
    document.onClose = { [weak self] document in
      guard let self else { return }
      controllers.removeAll { $0 === document }
      if lastFocusedController === document { lastFocusedController = nil }
      refreshWindowTitles()
      stateDidChange()
    }
    document.onLabelChange = { [weak self] _ in
      self?.refreshWindowTitles()
    }
    document.onStateChange = { [weak self] in self?.stateDidChange() }
    refreshWindowTitles()
    return document
  }

  private func rememberClosedTab(_ document: DocumentController) {
    guard let window = document.window else { return }
    if let review = document.reviewWorkspace {
      guard !review.isClosing, !review.isClosed else { return }
      closedTabs.append(
        ClosedTab(
          fileURL: document.fileURL, neighborURL: nil, insertBeforeNeighbor: false,
          frameDescriptor: window.frameDescriptor, workspaceID: review.id,
          role: review.drafts.first { $0.document === document }?.role))
    } else {
      let group = window.tabGroup?.windows ?? [window]
      guard let index = group.firstIndex(of: window) else { return }
      let neighbor = index + 1 < group.count ? group[index + 1] : group[..<index].last
      closedTabs.append(
        ClosedTab(
          fileURL: document.fileURL, neighborURL: controller(for: neighbor)?.fileURL,
          insertBeforeNeighbor: index + 1 < group.count, frameDescriptor: window.frameDescriptor,
          workspaceID: nil, role: nil))
    }
    if closedTabs.count > 20 { closedTabs.removeFirst() }
  }

  func canAutoClose(tabID: UUID) -> Bool {
    guard let document = controllers.first(where: { $0.tab.id == tabID }),
      let window = document.window
    else { return false }
    guard !hasPendingClose, !document.tab.hasUnsavedEdits, !document.tab.editConflict,
      document.tab.displayMode != .edit, !document.tab.isTransitioning,
      document.tab.identityConflict == nil
    else { return false }
    if document.reviewWorkspace != nil { return false }
    return window.tabGroup?.selectedWindow !== window
  }

  private func refreshWindowTitles() {
    for (title, matches) in Dictionary(grouping: controllers, by: \.baseTitle) {
      if matches.count == 1 {
        matches.first?.setDisplayTitle(title)
        continue
      }
      let short = matches.map { $0.fileURL.deletingLastPathComponent().lastPathComponent }
      let useFull = Set(short).count != short.count
      for (document, suffix) in zip(matches, short) {
        let parent = (document.fileURL.deletingLastPathComponent().path as NSString)
          .abbreviatingWithTildeInPath
        document.setDisplayTitle("\(title) — \(useFull ? parent : suffix)")
      }
    }
  }
  private func focusController(_ document: DocumentController, activate: Bool = true) {
    document.focus(activate: activate)
    recordFocus(document, window: document.window)
  }
  func focusReview(_ review: ReviewWorkspaceWindow, activate: Bool = true) {
    review.focus(activate: activate)
    recordFocus(review.selectedDocument, window: review.window)
  }
  private func recordFocus(_ document: DocumentController?, window: NSWindow?) {
    if lastFocusedController !== document {
      if let previous = lastFocusedController { postingMonitor?.documentDidLoseFocus(previous.tab) }
      if let document { postingMonitor?.documentDidFocus(document.tab) }
    }
    lastFocusedController = document
    lastFocusedWindow = window
    if review(for: window) != nil { lastFocusedReviewGroup = window?.tabGroup }
  }
}
