import AppKit
import Combine
import SwiftUI

@MainActor
final class ReviewWorkspaceWindow: NSWindowController, NSWindowDelegate, NSTabViewDelegate {
  static let defaultFrame = NSRect(x: 0, y: 0, width: 1420, height: 900)
  static let minimumContentSize = NSSize(width: 900, height: 620)
  static let documentTabsHeight: CGFloat = 32

  struct Draft {
    let document: DocumentController
    var role: ReviewDraftRole
    let item: NSTabViewItem
  }

  let id: String
  let root: URL?
  private(set) var workspaceTitle: String
  let state: ReviewWorkspaceState
  let presentationModel = WorkspacePresentationModel()
  let targetStatus: WorkspaceTargetStatus
  private let closeCoordinator: CloseCoordinator
  private(set) var model: RepositoryReviewModel?
  private(set) var drafts: [Draft] = []
  private(set) var unavailableReason: String?
  var isClosing: Bool {
    isClosed || closeCoordinator.active?.workspaceIDs.contains(id) == true
  }
  private(set) var isClosed = false
  let tabView = NSTabView()
  private let primaryItem = NSTabViewItem(identifier: "primary")
  private let content = NSViewController()
  private var primaryController: NSViewController?
  private var workspaceToolbar: WorkspaceToolbar?
  private lazy var documentTabs = NSHostingController(
    rootView: WorkspaceDocumentTabs(model: presentationModel, checkout: root?.path))
  private var branchObservation: AnyCancellable?
  private var noteStateObservation: AnyCancellable?
  private var workspaceContent: WorkspaceContentView?
  private var inspectorController: NSHostingController<WorkspaceFeedbackInspector>?
  private var documentObservations: [UUID: AnyCancellable] = [:]
  private var presentationTask: Task<Void, Never>?
  private weak var returnResponder: NSResponder?
  private let store: ReviewMetadataStore
  private let restoredComparison: RepositoryReviewComparisonState?
  private let suppressWindowPresentation: Bool
  /// Mutable comparisons refresh when the checkout changes; off by default for suppressed
  /// test presentations.
  private let autoRefresh: Bool
  private var loadTask: Task<Void, Never>?
  private var unavailableDrafts: [String: NSViewController] = [:]
  private weak var previousSelection: DocumentController?
  var hasPendingClose: Bool { closeCoordinator.isPending }
  var isPrimarySelected: Bool { tabView.selectedTabViewItem === primaryItem }
  var isCodeSelected: Bool { root != nil && isPrimarySelected }
  private var updatingTabs = false
  private let clock: () -> Date
  private var activity: WorkspaceInteractionState
  private var activityMonitor: Any?
  private var selectionObservation: AnyCancellable?
  private var feedbackObservation: AnyCancellable?
  var lastInteraction: Date { activity.lastInteraction }

  var onModelInstalled: ((RepositoryReviewModel) -> Void)?
  var onRetryAttachment: ((ReviewWorkspaceWindow, ReviewDraftSession) -> Void)?
  var onSelectionChange: ((ReviewWorkspaceWindow, DocumentController?) -> Void)?
  var onBecameKey: ((ReviewWorkspaceWindow) -> Void)?
  var onStepReview: ((Bool) -> Void)?
  var onStateChange: (() -> Void)?
  var onDocumentPresentationChange: (() -> Void)?
  private var documentsBusy = false
  var onWillClose: ((ReviewWorkspaceSession) throws -> Void)?
  var onClose: (() -> Void)?

  var selectedDocument: DocumentController? {
    drafts.first { $0.item === tabView.selectedTabViewItem }?.document
  }
  var bodyDocument: DocumentController? { drafts.first { $0.role == .body }?.document }

  init(
    root: URL?, id: String? = nil, title: String? = nil,
    repository: GitReviewRepository? = nil,
    restoredComparison: RepositoryReviewComparisonState? = nil,
    store: ReviewMetadataStore = ReviewMetadataStore(), frame: String? = nil,
    suppressWindowPresentation: Bool = false,
    state: ReviewWorkspaceState = ReviewWorkspaceState(),
    closeCoordinator: CloseCoordinator = CloseCoordinator(),
    clock: @escaping () -> Date = Date.init,
    autoRefresh: Bool? = nil
  ) {
    let root = root?.standardizedFileURL.resolvingSymlinksInPath()
    let workspaceID = id ?? root?.path ?? UUID().uuidString
    self.id = workspaceID
    targetStatus = WorkspaceTargetStatus(id: workspaceID, automatic: !suppressWindowPresentation)
    self.root = root
    workspaceTitle = title ?? root?.lastPathComponent ?? "Document review"
    self.clock = clock
    activity = WorkspaceInteractionState(lastInteraction: clock())
    self.state = state
    self.closeCoordinator = closeCoordinator
    self.store = store
    self.restoredComparison = restoredComparison
    self.suppressWindowPresentation = suppressWindowPresentation
    self.autoRefresh = autoRefresh ?? !suppressWindowPresentation
    let window = ReviewNavigationWindow(
      contentRect: Self.defaultFrame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered, defer: false)
    window.title = workspaceTitle
    window.toolbarStyle = .unified
    window.titleVisibility = .visible
    window.tab.title = workspaceTitle
    window.tab.toolTip = root?.path ?? workspaceTitle
    window.isReleasedWhenClosed = false
    window.isRestorable = false
    window.tabbingIdentifier = ViewerProfile.tabbingIdentifier + ".reviews"
    window.tabbingMode = .preferred
    window.contentMinSize = Self.minimumContentSize
    if suppressWindowPresentation { window.suppressTestPresentation() }
    super.init(window: window)
    window.tab.accessoryView = NSHostingView(rootView: WorkspaceTargetBadge(status: targetStatus))
    let toolbar = WorkspaceToolbar(model: presentationModel, target: targetStatus)
    workspaceToolbar = toolbar
    window.toolbar = toolbar.toolbar
    updateSubtitle()
    window.onStepReview = { [weak self] backwards in
      guard let self, !isClosed else { return }
      onStepReview?(backwards)
    }
    buildContent()
    window.contentViewController = content
    window.delegate = self
    showTabBarIfNeeded()
    // The session owns workspace geometry. Read the old review-only frame once for migration.
    restoreFrame(frame ?? root.flatMap { (try? store.load(root: $0.path))?.windowFrame })
    if root == nil {
      showOverview()
    } else if let repository {
      install(repository)
    } else {
      retryRepository()
    }
    feedbackObservation = Publishers.CombineLatest(
      presentationModel.$error, presentationModel.$isSubmitting
    )
    .sink { [weak self] error, submitting in
      guard let self else { return }
      presentationModel.canCloseDocuments = !hasPendingClose && error == nil && !submitting
    }
    presentationModel.onVisibilityChange = { [weak self] visible in self?.showFeedback(visible) }
    presentationModel.onSelectDocument = { [weak self] path in self?.navigateToDraft(path: path) }
    presentationModel.onCloseDocument = { [weak self] path in self?.closeDocument(path: path) }
    presentationModel.onOpenDocument = { [weak self] path in self?.openDocument(path: path) }
    presentationModel.onOpenEditor = { [weak self] path in self?.openEditor(path: path) }
    presentationModel.onShowLatest = { [weak self] path in self?.showLatest(path: path) }
    presentationModel.onAnnounce = { [weak self] message in
      guard let self, !self.suppressWindowPresentation, let view = self.window?.contentView else {
        return
      }
      NSAccessibility.post(
        element: view, notification: .announcementRequested,
        userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }
    startObservingActivity()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  isolated deinit {
    if let activityMonitor { NSEvent.removeMonitor(activityMonitor) }
  }

  func setTitle(_ title: String) {
    guard workspaceTitle != title else { return }
    workspaceTitle = title
    window?.title = title
    window?.tab.title = title
    window?.tab.toolTip = root?.path ?? title
    if root == nil { showOverview() }
    onStateChange?()
  }

  /// The checkout and branch under the title; document reviews have no subtitle.
  private func updateSubtitle() {
    guard let root else {
      window?.subtitle = ""
      return
    }
    let branch = model?.comparison == nil ? nil : model?.branchTitle
    window?.subtitle = [root.lastPathComponent, branch].compactMap { $0 }.joined(separator: " · ")
  }

  private func buildContent() {
    content.view = NSView(frame: Self.defaultFrame)
    tabView.frame = content.view.bounds
    tabView.tabViewType = .noTabsNoBorder
    tabView.delegate = self
    primaryItem.identifier = root == nil ? "overview" : "code"
    primaryItem.label = root == nil ? "Overview" : "Code changes"
    primaryItem.view = NSView()
    tabView.addTabViewItem(primaryItem)
    let inspector = NSHostingController(
      rootView: WorkspaceFeedbackInspector(model: presentationModel))
    documentTabs.sizingOptions = []
    inspector.sizingOptions = []
    content.addChild(documentTabs)
    content.addChild(inspector)
    inspectorController = inspector
    let body = WorkspaceContentView(readingView: tabView, feedbackView: inspector.view)
    workspaceContent = body
    body.onCompactChange = { [weak self] compact in
      Task { @MainActor [weak self] in self?.presentationModel.compact = compact }
    }
    for view in [documentTabs.view, body] {
      view.translatesAutoresizingMaskIntoConstraints = false
      content.view.addSubview(view)
      view.leadingAnchor.constraint(equalTo: content.view.leadingAnchor).isActive = true
      view.trailingAnchor.constraint(equalTo: content.view.trailingAnchor).isActive = true
    }
    // A permanent document tab row keeps reading and feedback bounds aligned across reviews.
    NSLayoutConstraint.activate([
      documentTabs.view.topAnchor.constraint(equalTo: content.view.topAnchor),
      documentTabs.view.heightAnchor.constraint(equalToConstant: Self.documentTabsHeight),
      body.topAnchor.constraint(equalTo: documentTabs.view.bottomAnchor),
      body.bottomAnchor.constraint(equalTo: content.view.bottomAnchor),
    ])
    updateControls()
  }

  func showUnavailableAttachment(_ draft: ReviewDraftSession, error: String) {
    // An unavailable placeholder must never replace a live editor.
    guard !drafts.contains(where: { $0.document.fileURL.path == draft.path }) else { return }
    var unavailable = draft
    unavailable.unavailableReason = error
    state.attach(unavailable)
    let controller = NSViewController()
    controller.view = NSView()
    let label = NSTextField(
      wrappingLabelWithString:
        "\(draft.path)\n\nAttachment unavailable: \(error)\n\nThis attachment is retained. Resolve the conflict and retry, or close this attachment."
    )
    label.isSelectable = true
    let retry = NSButton(
      title: "Retry attachment", target: self, action: #selector(retryAttachment))
    let stack = NSStackView(views: [label, retry])
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 16
    stack.translatesAutoresizingMaskIntoConstraints = false
    controller.view.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: controller.view.leadingAnchor, constant: 24),
      stack.topAnchor.constraint(equalTo: controller.view.topAnchor, constant: 24),
      stack.trailingAnchor.constraint(
        lessThanOrEqualTo: controller.view.trailingAnchor, constant: -24),
    ])
    unavailableDrafts[draft.path]?.removeFromParent()
    unavailableDrafts[draft.path] = controller
    content.addChild(controller)
    if let item = item(for: draft.path) {
      item.view = controller.view
    } else {
      let item = NSTabViewItem(identifier: draft.path)
      item.view = controller.view
      insert(item, path: draft.path)
    }
    updateUnavailableLabel(path: draft.path)
    updateControls()
    onStateChange?()
  }

  private func item(for path: String) -> NSTabViewItem? {
    tabView.tabViewItems.first { ($0.identifier as? String) == path }
  }

  private func insert(_ item: NSTabViewItem, path: String) {
    let order = state.drafts.map(\.path)
    let preceding = order.prefix { $0 != path }.filter { self.item(for: $0) != nil }.count
    tabView.insertTabViewItem(item, at: preceding + 1)
  }

  @objc private func retryAttachment() {
    guard !hasPendingClose, let path = state.selectedDraftPath,
      let draft = state.drafts.first(where: { $0.path == path })
    else { return }
    onRetryAttachment?(self, draft)
  }

  func removeUnavailableAttachment(path: String) {
    guard let controller = unavailableDrafts.removeValue(forKey: path) else { return }
    if state.selectedDraftPath == path { select(nil) }
    if let item = item(for: path) { tabView.removeTabViewItem(item) }
    controller.removeFromParent()
    state.remove(path: path)
    updateControls()
    onStateChange?()
  }

  @objc func closeSelectedDraft() {
    if let path = state.selectedDraftPath { closeDocument(path: path) }
  }

  func closeDocument(path: String) {
    guard !hasPendingClose, presentationModel.error == nil, !presentationModel.isSubmitting else {
      return
    }
    if let document = drafts.first(where: { $0.document.fileURL.path == path })?.document {
      guard !suppressWindowPresentation || !needsClosePrompt(document) else { return }
      document.requestClose()
    } else if presentationModel.onFlushDraft?() != false {
      removeUnavailableAttachment(path: path)
    }
  }

  func addDocument(_ document: DocumentController, role: ReviewDraftRole, focus: Bool) {
    let path = document.fileURL.path
    if let existing = drafts.first(where: { $0.document.fileURL.path == path }) {
      setAttachmentRole(path: path, role: role)
      if focus { select(existing.document) }
      return
    }
    precondition(!drafts.contains { $0.document === document })
    let previousPath = state.selectedDraftPath
    state.attach(ReviewDraftSession(path: path, role: role))
    document.movePresentation(to: self)
    content.addChild(document.contentController)
    let item = item(for: path) ?? NSTabViewItem(identifier: path)
    unavailableDrafts.removeValue(forKey: path)?.removeFromParent()
    item.view = document.contentController.view
    drafts.append(Draft(document: document, role: role, item: item))
    document.tab.codeReviewCheckout = model?.repository.root
    document.tab.onReviewComment = { [weak self, weak document] quote in
      guard let self, let document, !isClosed, !hasPendingClose, !presentationModel.isSubmitting,
        drafts.contains(where: { $0.document === document })
      else { return }
      presentationModel.beginGeneral(path: document.fileURL.path, quote: quote)
    }
    observeDocumentPresentation(document)
    let order = state.drafts.map(\.path)
    drafts.sort {
      order.firstIndex(of: $0.document.fileURL.path)! < order.firstIndex(
        of: $1.document.fileURL.path)!
    }
    if !tabView.tabViewItems.contains(item) { insert(item, path: path) }
    updateDocumentLabel(document)
    selectDraft(path: focus ? path : previousPath)
    updateControls()
    onStateChange?()
  }

  /// The coordinator validates the complete transaction, including the single-body constraint.
  func setAttachmentRole(path: String, role: ReviewDraftRole) {
    guard var saved = state.drafts.first(where: { $0.path == path }), saved.role != role else {
      return
    }
    saved.role = role
    state.attach(saved)
    if let index = drafts.firstIndex(where: { $0.document.fileURL.path == path }) {
      drafts[index].role = role
      updateDocumentLabel(drafts[index].document)
    } else {
      updateUnavailableLabel(path: path)
    }
    onStateChange?()
  }

  /// Partial orders move named attachments first; unspecified attachments retain their order.
  func setAttachmentOrder(_ paths: [String]) {
    var remaining = state.drafts
    var ordered: [ReviewDraftSession] = []
    for path in paths {
      if let index = remaining.firstIndex(where: { $0.path == path }) {
        ordered.append(remaining.remove(at: index))
      }
    }
    ordered += remaining
    guard ordered != state.drafts else { return }
    let selectedPath = state.selectedDraftPath
    // attach() puts new bodies first. Seed identity/order before restoring roles so explicit
    // ordering can place a body anywhere, without replacing the shared state object.
    for draft in state.drafts { state.remove(path: draft.path) }
    for draft in ordered {
      state.attach(ReviewDraftSession(path: draft.path, role: .draft, resourceID: draft.resourceID))
    }
    for draft in ordered { state.attach(draft) }
    state.selectedDraftPath = selectedPath
    let indices = Dictionary(uniqueKeysWithValues: ordered.enumerated().map { ($1.path, $0) })
    drafts.sort { indices[$0.document.fileURL.path]! < indices[$1.document.fileURL.path]! }

    // Keep the primary and selected items mounted, including the first responder's live view.
    let selected = tabView.selectedTabViewItem
    let orderedItems = ordered.compactMap { item(for: $0.path) }
    updatingTabs = true
    for item in tabView.tabViewItems where item !== primaryItem && item !== selected {
      tabView.removeTabViewItem(item)
    }
    for (index, item) in orderedItems.enumerated() where item !== selected {
      tabView.insertTabViewItem(item, at: index + 1)
    }
    updatingTabs = false
    onStateChange?()
  }

  private func updateUnavailableLabel(path: String) {
    guard unavailableDrafts[path] != nil,
      let draft = state.drafts.first(where: { $0.path == path })
    else { return }
    item(for: path)?.label =
      "Unavailable — \(draft.role == .body ? "Primary body" : URL(fileURLWithPath: path).lastPathComponent)"
  }

  func updateDocumentLabel(_ document: DocumentController) {
    guard let draft = drafts.first(where: { $0.document === document }) else { return }
    draft.item.label =
      draft.role == .body ? "Primary body — \(document.displayTitle)" : document.displayTitle
    draft.item.view?.toolTip = document.fileURL.path
    refreshDocumentPresentations()
  }

  func documentDidMove(_ document: DocumentController, from oldURL: URL) {
    state.rename(from: oldURL.path, to: document.fileURL.path)
    drafts.first { $0.document === document }?.item.identifier = document.fileURL.path
    updateDocumentLabel(document)
    onStateChange?()
  }

  func removeDocument(_ document: DocumentController) {
    guard let index = drafts.firstIndex(where: { $0.document === document }) else { return }
    let draft = drafts[index]
    document.tab.codeReviewCheckout = nil
    document.tab.onReviewComment = nil
    // Select the stable primary tab before removing an active draft, not an arbitrary neighbor.
    if selectedDocument === document { select(nil) }
    tabView.removeTabViewItem(draft.item)
    document.contentController.view.removeFromSuperview()
    document.contentController.removeFromParent()
    drafts.remove(at: index)
    documentObservations.removeValue(forKey: document.tab.id)
    state.remove(path: document.fileURL.path)
    updateControls()
    onStateChange?()
  }

  func select(_ document: DocumentController?) {
    selectDraft(path: document?.fileURL.path)
  }

  func selectDraft(path: String?) {
    tabView.selectTabViewItem(path.flatMap { item(for: $0) } ?? primaryItem)
  }

  func navigateToDraft(path: String?) {
    guard !isClosed, !hasPendingClose, !presentationModel.isSubmitting else { return }
    selectDraft(path: path)
    revealSelectedContent()
  }

  /// Explicit navigation reveals content; automatic checkpoint selection only changes selection.
  func revealSelectedContent() {
    if workspaceContent?.compact == true { presentationModel.showing = false }
    window?.makeFirstResponder(selectedDocument?.tab.webView ?? model?.webView)
  }

  func selectTab(number: Int) {
    guard number > 0, number <= tabView.numberOfTabViewItems,
      !hasPendingClose, !presentationModel.isSubmitting
    else { return }
    tabView.selectTabViewItem(at: number - 1)
    revealSelectedContent()
  }

  func stepTab(backwards: Bool) {
    guard let selected = tabView.selectedTabViewItem, !hasPendingClose,
      !presentationModel.isSubmitting
    else { return }
    let count = tabView.numberOfTabViewItems
    let index = (tabView.indexOfTabViewItem(selected) + (backwards ? count - 1 : 1)) % count
    tabView.selectTabViewItem(at: index)
    revealSelectedContent()
  }

  func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
    guard !updatingTabs else { return }
    state.selectedDraftPath = isPrimarySelected ? nil : tabViewItem?.identifier as? String
    updateControls()
    if previousSelection !== selectedDocument {
      let previous = previousSelection
      previousSelection = selectedDocument
      onSelectionChange?(self, previous)
    }
    onStateChange?()
  }

  func updateControls() {
    presentationModel.canCloseDocuments =
      !hasPendingClose && presentationModel.error == nil && !presentationModel.isSubmitting
    presentationModel.selectedPath = state.selectedDraftPath
    refreshDocumentPresentations()
  }

  private func observeDocumentPresentation(_ document: DocumentController) {
    guard documentObservations[document.tab.id] == nil else { return }
    documentObservations[document.tab.id] = document.tab.objectWillChange.sink { [weak self] _ in
      guard let self, presentationTask == nil else { return }
      presentationTask = Task { @MainActor [weak self] in
        await Task.yield()
        guard let self else { return }
        presentationTask = nil
        refreshDocumentPresentations()
      }
    }
  }

  func refreshDocumentPresentations(notify: Bool = true) {
    targetStatus.primaryChanged(bodyDocument?.tab)
    let values = state.drafts.map { saved -> WorkspaceDocumentPresentation in
      let document = drafts.first { $0.document.fileURL.path == saved.path }?.document
      let tab = document?.tab
      return WorkspaceDocumentPresentation(
        path: saved.path,
        title: document?.displayTitle
          ?? URL(fileURLWithPath: saved.path).deletingPathExtension().lastPathComponent,
        role: saved.role, unsaved: tab?.hasUnsavedEdits ?? false,
        conflicted: tab?.editConflict == true || tab?.identityConflict != nil,
        editing: tab?.displayMode == .edit, updated: tab?.hasPendingPresentation ?? false,
        unavailable: saved.unavailableReason ?? tab?.readError ?? tab?.identityConflict)
    }
    let busy = drafts.contains { $0.document.tab.isSaving || $0.document.tab.isTransitioning }
    let changed = documentsBusy != busy || presentationModel.documents != values
    documentsBusy = busy
    if presentationModel.documents != values { presentationModel.documents = values }
    if notify, changed { onDocumentPresentationChange?() }
  }

  private func showFeedback(_ visible: Bool) {
    guard !isClosed else { return }
    if visible { returnResponder = window?.firstResponder }
    workspaceContent?.feedbackVisible = visible
    workspaceContent?.layoutSubtreeIfNeeded()
    if !visible { restoreReviewFocus() }
  }

  func restoreReviewFocus() {
    guard let window else { return }
    if let view = returnResponder as? NSView, view.window === window,
      !view.isHiddenOrHasHiddenAncestor
    {
      window.makeFirstResponder(view)
    } else {
      window.makeFirstResponder(selectedDocument?.tab.webView ?? model?.webView)
    }
    returnResponder = nil
  }

  func openEditor(path: String) {
    guard !isClosed, !hasPendingClose, !presentationModel.isSubmitting else { return }
    openDocument(path: path)
    guard let document = selectedDocument, document.fileURL.path == path,
      document.tab.displayMode != .edit
    else { return }
    if let reason = document.tab.editActionDisabledReason {
      presentationModel.notice = reason
    } else {
      document.tab.setDisplayMode(.edit)
    }
  }

  func openDocument(path: String) {
    guard !isClosed, !hasPendingClose, !presentationModel.isSubmitting else { return }
    selectDraft(path: path)
    presentationModel.showing = false
    if let document = selectedDocument { window?.makeFirstResponder(document.tab.webView) }
  }

  private func showLatest(path: String) {
    openDocument(path: path)
    guard let tab = selectedDocument?.tab else { return }
    tab.revealPendingPresentation()
    if tab.displayMode == .edit || tab.hasUnsavedEdits { tab.setDisplayMode(.raw) }
  }

  /// Code commands pause while a note or Markdown editor has keyboard focus.
  var acceptsCodeCommands: Bool {
    isCodeSelected && !(presentationModel.showing && presentationModel.compact)
      && presentationModel.focusedEditor == nil && model?.composerFocused != true
  }

  func focus(activate: Bool = true) {
    guard !isClosed, let window else { return }
    if window.tabGroup?.selectedWindow !== window { window.tabGroup?.selectedWindow = window }
    showTabBarIfNeeded()
    guard !suppressWindowPresentation else { return }
    window.present(activating: activate)
  }

  private func showTabBarIfNeeded() {
    guard let window, window.tabGroup?.isTabBarVisible == false else { return }
    window.toggleTabBar(nil)
  }

  func session() -> ReviewWorkspaceSession {
    ReviewWorkspaceSession(
      root: root?.path, drafts: state.drafts,
      selectedDraftPath: state.selectedDraftPath,
      frame: (window?.tabGroup?.selectedWindow ?? window)?.frameDescriptor,
      id: id, title: workspaceTitle)
  }

  @objc func retryRepository() {
    guard let root, model == nil, loadTask == nil, !isClosed else { return }
    showUnavailable("Opening local checkout…")
    loadTask = Task { [weak self] in
      let result = await Task.detached { Result { try GitReviewRepository.discover(at: root) } }
        .value
      guard let self, !isClosed, !Task.isCancelled else { return }
      loadTask = nil
      switch result {
      case .success(let repository) where repository.root.path == root.path:
        install(repository)
      case .success:
        showUnavailable(
          "The saved checkout is no longer a repository root. It was not reassociated with its parent repository."
        )
      case .failure(let error):
        showUnavailable("Checkout unavailable: \(error.localizedDescription)")
      }
      onStateChange?()
    }
  }

  private func install(_ repository: GitReviewRepository) {
    unavailableReason = nil
    let model = RepositoryReviewModel(
      repository: repository, store: store, restoredComparison: restoredComparison)
    self.model = model
    for draft in drafts { draft.document.tab.codeReviewCheckout = repository.root }
    model.noteInteractionBlocked = { [weak self] in
      guard let self else { return true }
      return hasPendingClose || isClosed || presentationModel.isSubmitting
    }
    model.onInteraction = { [weak self] in self?.recordInteraction() }
    model.onComparisonInstalled = { [weak self] in self?.onStateChange?() }
    // A WebKit blur/pointer-up can arrive without a matching native mouse-up.
    selectionObservation = model.$isSelecting.sink { [weak self] selecting in
      if !selecting { self?.activity.cancelSelectionGesture() }
    }
    documentTabs.rootView.review = model
    let host = NSHostingController(
      rootView: RepositoryReviewView(model: model, presentation: presentationModel))
    // AppKit owns geometry; neither Markdown nor WebKit supplies an intrinsic window height.
    host.sizingOptions = []
    setPrimaryController(host)
    workspaceToolbar?.install(model)
    if autoRefresh {
      model.autoRefreshHold = { [weak self] in self?.autoRefreshHold() }
      model.startAutoRefresh()
    }
    noteStateObservation = model.$noteStates.sink { [weak self] states in
      if self?.presentationModel.noteStates != states {
        self?.presentationModel.noteStates = states
      }
    }
    branchObservation = model.$branchName.combineLatest(model.$comparison.map { $0 != nil })
      .sink { [weak self] _, _ in
        // Published values change just before the model's properties; read them next turn.
        Task { @MainActor [weak self] in self?.updateSubtitle() }
      }
    onModelInstalled?(model)
    // Restore the displayed selection, even if a checkpoint named a base for the next Refresh.
    model.applyComparison(model.selection, endpoints: model.endpoints)
  }

  private func showOverview() {
    if let host = primaryController as? NSHostingController<WorkspaceOverview> {
      host.rootView = WorkspaceOverview(model: presentationModel, title: workspaceTitle)
      return
    }
    let host = NSHostingController(
      rootView: WorkspaceOverview(model: presentationModel, title: workspaceTitle))
    host.sizingOptions = []
    setPrimaryController(host)
  }

  private func showUnavailable(_ message: String) {
    guard let root else { return }
    unavailableReason = message
    let controller = NSViewController()
    controller.view = NSView()
    let label = NSTextField(
      wrappingLabelWithString:
        "\(root.path)\n\n\(message)\n\nDraft attachments and review metadata are retained.")
    label.isSelectable = true
    let retry = NSButton(title: "Retry checkout", target: self, action: #selector(retryRepository))
    let stack = NSStackView(views: [label, retry])
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 16
    stack.translatesAutoresizingMaskIntoConstraints = false
    controller.view.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: controller.view.leadingAnchor, constant: 24),
      stack.topAnchor.constraint(equalTo: controller.view.topAnchor, constant: 24),
      stack.trailingAnchor.constraint(
        lessThanOrEqualTo: controller.view.trailingAnchor, constant: -24),
    ])
    setPrimaryController(controller)
  }

  private func setPrimaryController(_ controller: NSViewController) {
    primaryController?.removeFromParent()
    primaryController = controller
    content.addChild(controller)
    primaryItem.view = controller.view
  }

  var canPrepareClose: Bool { presentationModel.error == nil && !presentationModel.isSubmitting }

  /// Unlike a human close, an owner request must never finish composition, prompt or discard.
  func prepareOwnerClose() throws -> ReviewWorkspaceSession {
    if let blocker = automaticUpdateBlocker(now: clock()) {
      throw AgentReviewError(message: blocker.message)
    }
    guard canSelectAutomatically(now: clock()) else {
      throw AgentReviewError(
        message: "Waiting for one minute of inactivity in the document review.")
    }
    guard !hasOpenFeedbackEditor, presentationModel.draft.text.isEmpty else {
      throw AgentReviewError(message: "A feedback editor or private draft is still open.")
    }
    guard let window, window.attachedSheet == nil,
      window.childWindows?.contains(where: \.isVisible) != true,
      (window.firstResponder as? NSTextView)?.isEditable != true,
      !targetStatus.showingEditor, !presentationModel.showingDetails, model?.showingFind != true
    else { throw AgentReviewError(message: "A review dialog or editor is open.") }
    guard loadTask == nil, model?.isLoading != true else {
      throw AgentReviewError(message: "The checkout or comparison is still loading.")
    }
    if let error = model?.annotationLoadError ?? model?.persistenceError {
      throw AgentReviewError(message: error)
    }
    model?.save()
    if let error = model?.persistenceError { throw AgentReviewError(message: error) }
    var saved = session()
    saved.isOpen = false
    return saved
  }

  func confirmClosing() -> Bool {
    guard canPrepareClose, model?.composingNoteID == nil else { return false }
    model?.save()
    return true
  }

  private func needsClosePrompt(_ document: DocumentController) -> Bool {
    document.tab.displayMode == .edit || document.tab.hasUnsavedEdits
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    guard !isClosed, canPrepareClose,
      !suppressWindowPresentation || !drafts.contains(where: { needsClosePrompt($0.document) })
    else { return false }
    closeCoordinator.request(
      documents: drafts.map(\.document), workspaceIDs: [id], noteEditors: [model].compactMap { $0 },
      confirm: { self.confirmClosing() }, commit: { self.acceptClosing() },
      finish: { self.finishClosing(accepted: true) })
    return false
  }

  func acceptClosing() -> Bool {
    guard !isClosed, canPrepareClose, model?.composingNoteID == nil else { return false }
    var saved = session()
    saved.isOpen = false
    do { try onWillClose?(saved) } catch {
      presentationModel.error = error.localizedDescription
      return false
    }
    return true
  }

  /// Accepted transactions and shutdown have no remaining fallible work before teardown.
  func finishClosing(accepted: Bool = false) {
    guard !isClosed, accepted || acceptClosing() else { return }
    isClosed = true
    targetStatus.stop()
    if let activityMonitor { NSEvent.removeMonitor(activityMonitor) }
    activityMonitor = nil
    selectionObservation = nil
    feedbackObservation = nil
    branchObservation = nil
    noteStateObservation = nil
    documentObservations.removeAll()
    presentationTask?.cancel()
    presentationTask = nil
    presentationModel.showing = false
    loadTask?.cancel()
    loadTask = nil
    for draft in Array(drafts) {
      draft.document.tab.onReviewComment = nil
      draft.document.finishClosing()
    }
    model?.close()
    window?.delegate = nil
    super.close()
    onClose?()
  }

  override func close() { window?.performClose(nil) }
  func windowWillClose(_ notification: Notification) { finishClosing() }
  func windowDidBecomeKey(_ notification: Notification) {
    showTabBarIfNeeded()
    recordInteraction()
    onBecameKey?(self)
  }
  func windowDidResignKey(_ notification: Notification) {
    activity.cancelSelectionGesture()
    model?.cancelSelectionGesture()
  }
  func windowDidMove(_ notification: Notification) { onStateChange?() }
  func windowDidResize(_ notification: Notification) { onStateChange?() }

  func recordInteraction() {
    guard !isClosed else { return }
    activity.record(at: clock())
  }

  func automaticUpdateBlocker(now: Date) -> ReviewUpdateBlocker? {
    activity.automaticUpdateBlocker(
      now: now, focused: window?.isKeyWindow == true, primarySelected: isPrimarySelected,
      hardBlocker: hardUpdateBlocker)
  }

  func canSelectAutomatically(now: Date) -> Bool {
    activity.canSelectAutomatically(
      now: now, focused: window?.isKeyWindow == true, primarySelected: isPrimarySelected,
      hardBlocker: hardUpdateBlocker)
  }

  /// Window-level reasons an automatic comparison refresh waits; the model adds its own forms,
  /// selection gestures, and annotation editing.
  func autoRefreshHold() -> AutoRefreshHold? {
    if presentationModel.isWorking { return .piWorking }
    if activity.isSelecting { return .selecting }
    if presentationModel.focusedEditor != nil { return .editing }
    if isClosing || hasPendingClose || presentationModel.isSubmitting
      || presentationModel.forwardConfirmation != nil
      || presentationModel.currentRecipientConfirmation != nil
      || presentationModel.discardCandidate != nil || presentationModel.removalCandidate != nil
    {
      return .dialog
    }
    return nil
  }

  var hasOpenFeedbackEditor: Bool {
    model?.composingNoteID != nil || presentationModel.focusedEditor != nil
      || (presentationModel.showing && presentationModel.showingGeneralEditor)
  }

  /// An unattended Quit must not interrupt an editor, confirmation, submission, or close.
  var blocksUnattendedQuit: Bool { hasOpenFeedbackEditor || hardUpdateBlocker != nil }

  private var hardUpdateBlocker: ReviewUpdateBlocker? {
    if isClosed || hasPendingClose {
      return ReviewUpdateBlocker(.human, "A close operation is in progress.")
    }
    if let error = presentationModel.error { return ReviewUpdateBlocker(.failure, error) }
    if drafts.contains(where: {
      let tab = $0.document.tab
      return tab.displayMode == .edit || tab.hasUnsavedEdits || tab.isSaving || tab.isTransitioning
    }) {
      return ReviewUpdateBlocker(.human, "A Markdown editor is active or has unsaved edits.")
    }
    if model?.composingNoteID != nil {
      return ReviewUpdateBlocker(.human, "A code annotation is being edited.")
    }
    if model?.isSelecting == true {
      return ReviewUpdateBlocker(.human, "A selection gesture is in progress.")
    }
    if presentationModel.isSubmitting {
      return ReviewUpdateBlocker(.human, "Feedback is being saved.")
    }
    if presentationModel.focusedEditor != nil {
      return ReviewUpdateBlocker(.human, "A feedback draft is being edited.")
    }
    if presentationModel.forwardConfirmation != nil
      || presentationModel.currentRecipientConfirmation != nil
      || presentationModel.discardCandidate != nil || presentationModel.removalCandidate != nil
    {
      return ReviewUpdateBlocker(.human, "A feedback confirmation is open.")
    }
    if model?.showingComparisonEditor == true || model?.showingRangeEditor == true
      || model?.showingCommitList == true || model?.showingBaseChooser == true
    {
      return ReviewUpdateBlocker(.human, "A comparison or annotation form is open.")
    }
    return nil
  }

  private func startObservingActivity() {
    // Tests and suppressed presentations never install an input monitor.
    guard !suppressWindowPresentation else { return }
    activityMonitor = NSEvent.addLocalMonitorForEvents(
      matching: WorkspaceInteractionState.eventMask
    ) {
      [weak self] event in
      // AppKit invokes local monitors on the main thread, before normal event dispatch.
      MainActor.assumeIsolated { self?.observeActivity(event) }
      return event
    }
  }

  private func observeActivity(_ event: NSEvent) {
    guard ownsEventWindow(event.window) else { return }
    observeActivity(event.type)
  }

  /// State-only input handling; the local monitor scopes real events before calling this.
  func observeActivity(_ type: NSEvent.EventType) {
    guard !isClosed else { return }
    activity.observe(type, at: clock())
    if WorkspaceInteractionState.endsSelection(type) { model?.cancelSelectionGesture() }
  }

  private func ownsEventWindow(_ candidate: NSWindow?) -> Bool {
    guard let window else { return false }
    var candidate = candidate
    while let current = candidate {
      if current === window { return true }
      candidate = current.sheetParent
    }
    return false
  }

  private func restoreFrame(_ saved: String?) {
    guard let window else { return }
    if let saved {
      window.setFrame(from: saved)
      let frame = window.frame
      let size = window.contentRect(forFrameRect: frame).size
      if size.width >= Self.minimumContentSize.width, size.height >= Self.minimumContentSize.height,
        NSScreen.screens.isEmpty
          || NSScreen.screens.contains(where: { $0.visibleFrame.intersects(frame) })
      {
        return
      }
    }
    var frame = Self.defaultFrame
    if let available = NSScreen.main?.visibleFrame {
      frame.size.width = min(frame.width, available.width)
      frame.size.height = min(frame.height, available.height)
    }
    window.setFrame(frame, display: false)
    window.center()
  }
}

/// Pure activity policy: no event dispatch, focus changes, timers, or permanently pinned views.
struct WorkspaceInteractionState {
  static let idleInterval: TimeInterval = 60
  static let eventMask: NSEvent.EventTypeMask = [
    .keyDown, .keyUp, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
    .otherMouseDown, .otherMouseUp, .scrollWheel, .leftMouseDragged, .rightMouseDragged,
    .otherMouseDragged,
  ]
  private(set) var lastInteraction: Date
  private(set) var isSelecting = false

  mutating func record(at now: Date) { lastInteraction = now }

  mutating func observe(_ type: NSEvent.EventType, at now: Date) {
    switch type {
    case .leftMouseDown, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
      isSelecting = true
    case .leftMouseUp, .rightMouseUp, .otherMouseUp:
      cancelSelectionGesture()
    case .keyDown, .keyUp, .rightMouseDown, .otherMouseDown, .scrollWheel:
      break
    default:
      return
    }
    record(at: now)
  }

  static func endsSelection(_ type: NSEvent.EventType) -> Bool {
    type == .leftMouseUp || type == .rightMouseUp || type == .otherMouseUp
  }

  mutating func cancelSelectionGesture() { isSelecting = false }

  func automaticUpdateBlocker(
    now: Date, focused: Bool, primarySelected: Bool, hardBlocker: ReviewUpdateBlocker? = nil
  ) -> ReviewUpdateBlocker? {
    if let hardBlocker { return hardBlocker }
    if isSelecting { return ReviewUpdateBlocker(.human, "A selection gesture is in progress.") }
    if focused && primarySelected && now.timeIntervalSince(lastInteraction) < Self.idleInterval {
      return ReviewUpdateBlocker(
        .interaction, "Waiting for one minute of inactivity in the review.")
    }
    return nil
  }

  func canSelectAutomatically(
    now: Date, focused: Bool, primarySelected: Bool, hardBlocker: ReviewUpdateBlocker? = nil
  ) -> Bool {
    automaticUpdateBlocker(
      now: now, focused: focused, primarySelected: primarySelected, hardBlocker: hardBlocker) == nil
      && (!focused || now.timeIntervalSince(lastInteraction) >= Self.idleInterval)
  }
}
