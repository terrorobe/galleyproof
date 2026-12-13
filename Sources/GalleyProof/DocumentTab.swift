import AppKit
import CryptoKit
import Foundation
import WebKit

enum DocumentDisplayMode: String, CaseIterable, Identifiable {
  case preview = "Preview"
  case raw = "Raw"
  case edit = "Edit"
  case changes = "Changes"

  var id: Self { self }
}

/// Content identities only; unsaved editor text never crosses this callback boundary.
enum DocumentHumanEdit: Equatable {
  case edited(revision: String)
  case saved(revision: String)
  case discarded
}

private struct EditorSnapshot {
  let source: String
  let generation: Int
  let revision: Int

  init?(_ value: Any?) {
    guard let payload = value as? [String: Any],
      let source = payload["source"] as? String,
      let generation = payload["generation"] as? Int,
      let revision = payload["revision"] as? Int
    else { return nil }
    self.source = source
    self.generation = generation
    self.revision = revision
  }
}

/// Coordinates in the WebView, measured from its left and bottom edges. A missing
/// position routes the action to the document bar rather than covering text.
struct DocumentSelectionQuote: Equatable {
  let text: String
  let margin: CGPoint?
}

struct DocumentVersion: Identifiable {
  let id = UUID()
  let number: Int
  let capturedAt: Date
  let data: Data
  let isSyntheticBaseline: Bool

  init(
    number: Int,
    capturedAt: Date = Date(),
    data: Data,
    isSyntheticBaseline: Bool = false
  ) {
    self.number = number
    self.capturedAt = capturedAt
    self.data = data
    self.isSyntheticBaseline = isSyntheticBaseline
  }
}

/// A disposable comparison for the current presentation, including versions pruned from history.
private struct DocumentDiffPresentation {
  let from: DocumentVersion
  let to: DocumentVersion
  let working: Bool
}

@MainActor
final class DocumentTab: NSObject, ObservableObject, Identifiable {
  let id = UUID()
  @Published private(set) var fileURL: URL
  let webView: WKWebView
  let findContainer: DocumentFindContainerView

  @Published private(set) var label: String
  @Published private(set) var readError: String?
  @Published private(set) var displayMode = DocumentDisplayMode.preview
  @Published private var capturedVersions: [DocumentVersion] = []
  var versions: [DocumentVersion] { gitStatus == .untracked ? capturedVersions : [] }
  @Published private(set) var selectedDiffVersionIndex: Int?
  @Published private(set) var isShowingWorkingDiff = false
  @Published private(set) var isSessionActivityActive = false
  private(set) var fileModificationDate: Date?
  @Published private(set) var postingStatus: DraftPostingStatus?
  @Published private(set) var historyMigrationWarning: String?
  @Published private(set) var historyPersistenceWarning: String?
  @Published private(set) var identityConflict: String?
  @Published private(set) var hasUnsavedEdits = false
  @Published private(set) var editConflict = false
  @Published private(set) var editError: String?
  @Published private(set) var isSaving = false
  @Published private(set) var isTransitioning = false
  @Published private(set) var isTerminationPending = false
  @Published private(set) var hasPendingPresentation = false
  /// Git owns tracked history. Existing untracked captures stay available for recovery, but
  /// Changes compares a tracked file's saved bytes with HEAD.
  @Published private var gitStatus: DocumentGitStatus = .untracked
  var gitTracked: Bool { gitStatus.tracked }
  @Published var codeReviewCheckout: URL? {
    didSet { updateChangesVisibility() }
  }

  private var isPostingDraft: Bool { DraftPostingDescriptor.parse(fileURL) != nil }
  private var waitsForCheckpoint: Bool { managedPresentation && !isPostingDraft }
  private var readsLiveDraftText: Bool {
    isPostingDraft && (displayMode == .preview || displayMode == .raw)
  }
  var showingUnconfirmedDraftText: Bool { readsLiveDraftText && presentedData != lastData }

  /// Checkpoints control generic attachments. Posting drafts follow the file in place.
  @Published var managedPresentation = false {
    didSet {
      if oldValue, !managedPresentation { revealPendingPresentation() }
    }
  }

  var onOpenDocument: ((URL) -> Void)?
  var onMoveDocument: ((URL, URL) -> Void)?
  var canMoveDocument: ((URL) -> Bool)?
  var onHumanEdit: ((DocumentHumanEdit) -> Void)?
  var onExternalContentChange: ((String) -> Void)?
  @Published var onReviewComment: ((String?) -> Void)? {
    didSet { resetSelectionComment() }
  }
  @Published private(set) var selectionQuote: DocumentSelectionQuote?
  private var selectionContext = 0

  private var canQuoteSelection: Bool {
    onReviewComment != nil && !observationClosed && presentedReadError == nil
      && (displayMode == .raw || (displayMode == .preview && !hasUnsavedEdits))
  }

  private func resetSelectionComment() {
    selectionContext += 1
    if selectionQuote != nil { selectionQuote = nil }
    guard shellReady else { return }
    let context = canQuoteSelection ? String(selectionContext) : "null"
    webView.evaluateJavaScript(
      "window.setSelectionCommentContext(\(context))", completionHandler: nil)
  }

  func commentOnSelection(_ selection: DocumentSelectionQuote) {
    guard canQuoteSelection, documentActionDisabledReason == nil, selectionQuote == selection else {
      return
    }
    resetSelectionComment()
    onReviewComment?(selection.text)
  }

  /// Read disk, not the editor or a potentially stale history snapshot.
  var currentSavedRevision: String? {
    if documentObservation.isBusy { documentDidChange() }
    return (try? DocumentDiskSnapshot.readBytes(at: fileURL)).map(Self.revision)
  }

  private static func revision(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  private var hasFinishedInitialization = false
  private var savingData: Data?
  private var hasHumanEdits = false
  private var lastData: Data?
  private var content = DocumentContent(title: nil, markdown: "")
  private var presentedData: Data?
  private var presentedReadError: String?
  private var presentedDiff: DocumentDiffPresentation?
  private var filePresenter: DocumentFilePresenter?
  private var renameWatcher: DocumentFileRenameWatcher?
  private var renameWatcherRearmTask: Task<Void, Never>?
  private var pendingHistoryMove: (oldURL: URL, newURL: URL)?
  private lazy var gitTracking = makeGitTracking()
  private var receivedGitStatus = false
  private var presentedGitStatus: DocumentGitStatus = .untracked
  var gitComparisonIssue: String? { presentedGitStatus.issue }
  var presentsGitComparison: Bool { presentedGitStatus.tracked }
  private var pendingFileMove: DocumentFileRenameWatcher.Move?
  private var metadataTask: Task<Void, Never>?
  private var safetyTimer: Timer?
  private let observationReader: DocumentObservation.Reader
  private lazy var documentObservation = DocumentObservation(reader: observationReader) {
    [weak self] in
    self?.receiveObservedSnapshot($0)
  }
  private var pendingObservedBytes: Data?
  private var needsPathRefresh = false
  private var observationClosed = false
  private var historyRetryTask: Task<Void, Never>?
  private var historyRetryDelay: Duration = .seconds(1)
  private var localAssetObservation: LocalAssetMonitor.Observation?
  private var localAssetVersion = 0
  private var workingBaseData: Data?
  private var editorText: String?
  private var editorBaseData: Data?
  private var editorBaseURL: URL?
  private var focusEditorOnNextRender = false
  private var editorGeneration = 0
  private var latestEditorRevision = 0
  private(set) var associatedSessionID: String?
  private var shellReady = false
  private var findTask: Task<Void, Never>?
  private let messageHandler: WebMessageHandler
  private let assetSchemeHandler: LocalAssetSchemeHandler
  private let metadataResolver: any GitHubMetadataResolving
  private let historyStore: DocumentHistoryStore?
  private let postingMonitor: PostingMonitor?

  init(
    fileURL: URL,
    metadataResolver: any GitHubMetadataResolving = GitHubMetadataResolver.shared,
    historyStore: DocumentHistoryStore? = nil,
    postingMonitor: PostingMonitor? = nil,
    documentSafetyInterval: TimeInterval = 30,
    observationReader: @escaping DocumentObservation.Reader = { try Data(contentsOf: $0) }
  ) {
    self.observationReader = observationReader
    self.metadataResolver = metadataResolver
    self.historyStore = historyStore
    self.postingMonitor = postingMonitor
    self.fileURL = fileURL.canonicalFileURL
    label = fileURL.deletingPathExtension().lastPathComponent
    let shell: String
    do {
      shell = try WebAssets.shell()
    } catch {
      shell = "<html><body><pre>\(error.localizedDescription)</pre></body></html>"
    }
    assetSchemeHandler = LocalAssetSchemeHandler(
      rootDirectory: fileURL.deletingLastPathComponent(),
      shell: shell
    )

    let userContentController = WKUserContentController()
    messageHandler = WebMessageHandler()
    userContentController.add(messageHandler, name: "openLink")
    userContentController.add(messageHandler, name: "resolveGitHubReferences")
    userContentController.add(messageHandler, name: "observeLocalAssets")
    userContentController.add(messageHandler, name: "editorChanged")
    userContentController.add(messageHandler, name: "selectionComment")

    let configuration = WKWebViewConfiguration()
    configuration.userContentController = userContentController
    configuration.setURLSchemeHandler(assetSchemeHandler, forURLScheme: "galley")
    configuration.defaultWebpagePreferences.allowsContentJavaScript = true
    configuration.websiteDataStore = .nonPersistent()

    webView = WKWebView(frame: .zero, configuration: configuration)
    findContainer = DocumentFindContainerView(documentView: webView)
    super.init()

    findContainer.findBarView.onQueryChange = { [weak self] query in
      self?.find(query, backwards: false, debounce: true)
    }
    findContainer.findBarView.onNext = { [weak self] in
      self?.findCurrentQuery(backwards: false)
    }
    findContainer.findBarView.onPrevious = { [weak self] in
      self?.findCurrentQuery(backwards: true)
    }
    findContainer.findBarView.onDone = { [weak self] in
      self?.hideFindInterface()
    }

    if let restoredVersions = historyStore?.load(for: self.fileURL) {
      capturedVersions = restoredVersions
      lastData = restoredVersions.last?.data
      selectLatestDiff()
    }

    messageHandler.onLink = { [weak self] href in
      self?.openLink(href)
    }
    messageHandler.onResolveGitHubReferences = { [weak self] renderID, references in
      self?.resolveGitHubReferences(renderID: renderID, references: references)
    }
    messageHandler.onObserveLocalAssets = { [weak self] urls in
      self?.observeLocalAssets(urls)
    }
    messageHandler.onEditorChanged = { [weak self] snapshot in
      self?.applyEditorSnapshot(snapshot)
    }
    messageHandler.onSelectionComment = { [weak self] context, selection in
      guard let self, canQuoteSelection, context == selectionContext else { return }
      if selectionQuote != selection { selectionQuote = selection }
    }
    installFileObservers()

    webView.navigationDelegate = self
    loadShell()
    refreshIfChanged(force: true)
    hasFinishedInitialization = true
    let timer = Timer(
      fire: Date(timeIntervalSinceNow: documentSafetyInterval), interval: documentSafetyInterval,
      repeats: true
    ) { [weak self] timer in
      guard let self else {
        timer.invalidate()
        return
      }
      Task { @MainActor in
        guard !self.documentObservation.isBusy else { return }
        self.documentDidChange()
      }
    }
    timer.tolerance = documentSafetyInterval / 10
    safetyTimer = timer
    RunLoop.main.add(timer, forMode: .common)
    postingMonitor?.register(self)
  }

  deinit {
    if let filePresenter {
      NSFileCoordinator.removeFilePresenter(filePresenter)
    }
  }

  func prepareForClose() {
    observationClosed = true
    gitTracking.close()
    retryHistoryPersistence()
    postingMonitor?.unregister(self)
    documentObservation.invalidate()
    pendingObservedBytes = nil
    safetyTimer?.invalidate()
    safetyTimer = nil
    metadataTask?.cancel()
    metadataTask = nil
    findTask?.cancel()
    findTask = nil
    webView.stopLoading()
    webView.navigationDelegate = nil
    webView.configuration.userContentController.removeScriptMessageHandler(forName: "openLink")
    webView.configuration.userContentController.removeScriptMessageHandler(
      forName: "resolveGitHubReferences")
    messageHandler.onObserveLocalAssets = nil
    localAssetObservation = nil
    webView.configuration.userContentController.removeScriptMessageHandler(
      forName: "observeLocalAssets")
    webView.configuration.userContentController.removeScriptMessageHandler(forName: "editorChanged")
    webView.configuration.userContentController.removeScriptMessageHandler(
      forName: "selectionComment")
    renameWatcherRearmTask?.cancel()
    renameWatcherRearmTask = nil
    renameWatcher?.cancel()
    renameWatcher = nil
    pendingFileMove = nil
    if let filePresenter {
      NSFileCoordinator.removeFilePresenter(filePresenter)
      self.filePresenter = nil
    }
  }

  private func installFileObservers() {
    if let filePresenter {
      NSFileCoordinator.removeFilePresenter(filePresenter)
    }
    let presenter = DocumentFilePresenter(fileURL: fileURL) { [weak self, fileURL] in
      guard self?.fileURL == fileURL else { return }
      self?.documentDidChange()
    }
    filePresenter = presenter
    NSFileCoordinator.addFilePresenter(presenter)
    if let renameWatcher {
      renameWatcher.watch(fileURL)
    } else {
      renameWatcher = DocumentFileRenameWatcher(
        fileURL: fileURL,
        onChange: { [weak self] in self?.documentDidChange() },
        onMove: { [weak self] move in
          guard let self, pendingFileMove == nil else { return false }
          return handleFileMove(move)
        },
        onReplacement: { [weak self] in
          self?.scheduleRenameWatcherRearm()
        }
      )
    }
  }

  private func handleFileMove(_ move: DocumentFileRenameWatcher.Move) -> Bool {
    let canonicalURL = move.url
    let oldURL = fileURL
    guard !observationClosed, canonicalURL != oldURL,
      canonicalURL.deletingLastPathComponent() == oldURL.deletingLastPathComponent(),
      canonicalURL.pathExtension.lowercased() == "md"
    else { return false }
    let available = canMoveDocument?(canonicalURL) != false
    guard !observationClosed, move.isAtDestination else { return false }
    guard available else {
      pendingFileMove = move
      identityConflict =
        "Moved to \(canonicalURL.path), but that path already belongs to another open draft or attachment. This draft retains its original path and editor. Resolve the other attachment, then retry."
      editConflict = editorText != nil
      return false
    }
    pendingFileMove = nil
    identityConflict = nil

    renameWatcherRearmTask?.cancel()
    renameWatcherRearmTask = nil
    if historyStore != nil {
      pendingHistoryMove = (oldURL, canonicalURL)
      retryPendingHistoryMove()
      scheduleHistoryRetryIfNeeded()
    }
    gitTracking.close()
    fileURL = canonicalURL
    gitTracking = makeGitTracking()
    receivedGitStatus = false
    gitStatus = .untracked
    gitTracking.refresh()
    installFileObservers()
    followEditorMove(move, from: oldURL)
    needsPathRefresh = true
    documentDidChange()
    postingMonitor?.documentDidMove(self, from: oldURL, to: canonicalURL)
    onMoveDocument?(oldURL, canonicalURL)
    return true
  }

  private func followEditorMove(_ move: DocumentFileRenameWatcher.Move, from oldURL: URL) {
    guard let baseline = editorBaseData else { return }
    // The document follows the descriptor. The editor keeps its original Save destination
    // unless its live buffer and the bytes at the new path both match the original baseline.
    editConflict = true
    guard editorBaseURL == oldURL, !isSaving, !isTransitioning, !isTerminationPending else {
      return
    }
    let generation = editorGeneration
    let watchGeneration = renameWatcher?.generation
    isTransitioning = true
    Task { [weak self] in
      guard let self else { return }
      defer { finishEditorTransition() }
      guard !observationClosed, !isTerminationPending, editorGeneration == generation,
        renameWatcher?.generation == watchGeneration
      else { return }
      if displayMode == .edit, (try? await captureEditorSnapshot(freeze: true)) == nil { return }
      guard !hasUnsavedEdits else { return }
      let unchanged = await DocumentObservationIO.perform { move.matchesSavedBytes(baseline) }
      guard unchanged, !observationClosed, !isTerminationPending, !hasUnsavedEdits,
        editorGeneration == generation, editorBaseData == baseline, editorBaseURL == oldURL,
        renameWatcher?.generation == watchGeneration, fileURL == move.url, move.isAtDestination
      else { return }
      editorBaseURL = move.url
      editConflict = !editorBaseMatchesSavedFile
    }
  }

  func retryFileMove() {
    guard !isTerminationPending, !isSaving, !isTransitioning, let pendingFileMove else { return }
    guard pendingFileMove.isAtDestination else {
      identityConflict =
        "The moved file at \(pendingFileMove.url.path) is missing or has been replaced. This draft was not reassociated; copy any unsaved text before closing it."
      return
    }
    _ = handleFileMove(pendingFileMove)
  }

  private func scheduleRenameWatcherRearm() {
    renameWatcherRearmTask?.cancel()
    documentDidChange()
    renameWatcherRearmTask = Task { [weak self] in
      for _ in 0..<40 {
        guard !Task.isCancelled, let self, let renameWatcher else { return }
        if renameWatcher.isWatching { break }
        renameWatcher.watch(fileURL)
        if renameWatcher.isWatching {
          documentDidChange()
          break
        }
        try? await Task.sleep(for: .milliseconds(50))
      }
      if !Task.isCancelled { self?.renameWatcherRearmTask = nil }
    }
  }

  func refreshIfChanged(force: Bool = false) {
    documentObservation.invalidate()
    pendingObservedBytes = nil
    applyDiskSnapshot(DocumentDiskSnapshot(url: fileURL), force: force)
  }

  private func applyDiskSnapshot(_ snapshot: DocumentDiskSnapshot, force: Bool = false) {
    let force = force || needsPathRefresh
    needsPathRefresh = false
    gitTracking.refresh(force: force)
    fileModificationDate = snapshot.modificationDate
    do {
      let data = try snapshot.bytes.get()
      if renameWatcher?.isWatching == false {
        renameWatcher?.watch(fileURL)
      }
      let recoveredFromReadError = readError != nil
      let contentChanged = data != lastData
      readError = nil
      // After removal from the index, capture freshly read bytes, never a cached tracked snapshot.
      let needsCapture =
        !isSessionActivityActive && gitTracking.isUntracked
        && capturedVersions.last?.data != data
      // A write can revert before confirmation. Restore the visible bytes even if the last
      // confirmed revision did not change.
      let restoreDraftText = isPostingDraft && presentedData != data
      guard force || recoveredFromReadError || contentChanged || needsCapture || restoreDraftText
      else { return }
      let alreadyVisible =
        readsLiveDraftText && presentedData == data && presentedReadError == nil && !force
      let deferPresentation = waitsForCheckpoint && hasFinishedInitialization && data != savingData
      if contentChanged { lastData = data }
      if editorBaseData != nil, contentChanged || recoveredFromReadError {
        editConflict = !editorBaseMatchesSavedFile
      }
      if !isSessionActivityActive, contentChanged || needsCapture { appendVersion(data) }
      if deferPresentation {
        if contentChanged || recoveredFromReadError || needsCapture {
          hasPendingPresentation = true
        }
      } else {
        presentCurrentState(
          selectLatest: contentChanged || needsCapture, alreadyVisible: alreadyVisible)
      }
      if contentChanged {
        postingMonitor?.documentDidChange(self, stable: !isSessionActivityActive)
        if hasFinishedInitialization, data != savingData {
          onExternalContentChange?(Self.revision(data))
        }
      }
    } catch {
      var message = "Could not read \(fileURL.path): \(error.localizedDescription)"
      if pendingFileMove == nil, (error as? CocoaError)?.code == .fileReadNoSuchFile {
        message += " If the file moved, open its new path manually; this tab keeps its path."
      }
      guard readError != message || (isPostingDraft && presentedReadError != message) else {
        return
      }
      readError = message
      if editorText != nil { editConflict = true }
      if waitsForCheckpoint && hasFinishedInitialization {
        hasPendingPresentation = true
      } else {
        presentedReadError = message
        showReadError(message)
      }
    }
  }

  /// Re-read before revealing so a checkpoint never applies an obsolete queued file or error.
  /// Live and dirty editor buffers are retained; only the saved presentation advances.
  func revealPendingPresentation() {
    refreshIfChanged()
    guard hasPendingPresentation else { return }
    presentCurrentState(selectLatest: true)
    if displayMode == .edit, !isSaving, !isTransitioning {
      setEditorEditable(canEditCurrentBuffer)
    }
  }

  private func setPresentedBytes(_ data: Data?) {
    presentedData = data
    if let data {
      content = DocumentContent.parse(data, fileURL: fileURL)
      label = content.title ?? fileURL.deletingPathExtension().lastPathComponent
    }
  }

  private func presentCurrentState(selectLatest: Bool, alreadyVisible: Bool = false) {
    if !alreadyVisible { setPresentedBytes(lastData) }
    presentedReadError = readError
    if selectLatest { selectLatestDiff() }
    hasPendingPresentation = false
    if displayMode != .edit, !isTransitioning { reconcileCleanEditorWithPresentation() }
    if !alreadyVisible { render() }
  }

  /// Only a frozen, clean editor on the same path can accept the visible saved bytes.
  private func reconcileCleanEditorWithPresentation() {
    guard editorText != nil, !hasUnsavedEdits, editorBaseURL == fileURL, identityConflict == nil,
      !hasPendingPresentation, readError == nil, presentedReadError == nil,
      let data = presentedData, data == lastData
    else { return }
    if editorBaseData != data {
      // An Undo can leave a human revision at the old baseline. Never attribute other bytes to it.
      guard !hasHumanEdits else { return }
      // No local revision needs this obsolete buffer; the next Edit starts at the saved bytes.
      editorText = nil
      editorBaseData = nil
      editorBaseURL = nil
    }
    editConflict = false
  }

  private var editorBaseMatchesSavedFile: Bool {
    readError == nil && identityConflict == nil && editorBaseURL == fileURL
      && editorBaseData == lastData
  }

  func forceRefresh() {
    refreshIfChanged(force: true)
  }

  private func documentDidChange() {
    guard !observationClosed else { return }
    pendingObservedBytes = nil
    documentObservation.request(fileURL, after: isPostingDraft ? .zero : .milliseconds(125))
  }

  private func receiveObservedSnapshot(_ snapshot: DocumentDiskSnapshot) {
    // Only the read-only text presentation follows the first read. Keep version history,
    // posting verification, editor baselines and revision callbacks on confirmed bytes.
    if readsLiveDraftText, !isTransitioning, case .success(let bytes) = snapshot.bytes,
      presentedData != bytes || presentedReadError != nil
    {
      setPresentedBytes(bytes)
      presentedReadError = nil
      render()
    }
    // Confirm changed bytes across a quiet interval before publishing an uncoordinated write.
    if case .success(let bytes) = snapshot.bytes, bytes != lastData || readError != nil,
      bytes != pendingObservedBytes
    {
      pendingObservedBytes = bytes
      documentObservation.request(fileURL, after: .milliseconds(250))
      return
    }
    pendingObservedBytes = nil
    applyDiskSnapshot(snapshot)
  }

  private func reloadLocalAssets() {
    localAssetVersion += 1
    webView.evaluateJavaScript(
      "window.reloadLocalAssets(\(localAssetVersion))",
      completionHandler: nil
    )
  }

  func performTextFinderAction(_ action: NSTextFinder.Action) {
    switch action {
    case .showFindInterface:
      showFindInterface()
    case .nextMatch:
      findCurrentQuery(backwards: false)
    case .previousMatch:
      findCurrentQuery(backwards: true)
    case .setSearchString:
      useSelectionForFind()
    case .hideFindInterface:
      hideFindInterface()
    default:
      break
    }
  }

  func validateTextFinderAction(_ action: NSTextFinder.Action) -> Bool {
    switch action {
    case .showFindInterface, .setSearchString:
      shellReady
    case .nextMatch, .previousMatch:
      shellReady && !effectiveFindQuery.isEmpty
    case .hideFindInterface:
      findContainer.isFindBarVisible
    default:
      false
    }
  }

  private func showFindInterface() {
    if findContainer.findBarView.query.isEmpty,
      let sharedQuery = NSPasteboard(name: .find).string(forType: .string),
      !sharedQuery.isEmpty
    {
      findContainer.findBarView.setQuery(sharedQuery, notify: false)
    }
    findContainer.showFindBar()
    findCurrentQuery(backwards: false)
  }

  private func hideFindInterface() {
    findTask?.cancel()
    findTask = nil
    findContainer.hideFindBar()
    clearFindHighlights()
  }

  private var effectiveFindQuery: String {
    let localQuery = findContainer.findBarView.query
    if !localQuery.isEmpty { return localQuery }
    return NSPasteboard(name: .find).string(forType: .string) ?? ""
  }

  private func findCurrentQuery(backwards: Bool) {
    let query = effectiveFindQuery
    if findContainer.findBarView.query.isEmpty, !query.isEmpty {
      findContainer.findBarView.setQuery(query, notify: false)
    }
    find(query, backwards: backwards)
  }

  private func find(_ query: String, backwards: Bool, debounce: Bool = false) {
    findTask?.cancel()
    findTask = nil
    guard shellReady, !query.isEmpty else {
      findContainer.findBarView.setMatchFound(nil)
      clearFindHighlights()
      return
    }

    let findPasteboard = NSPasteboard(name: .find)
    findPasteboard.clearContents()
    findPasteboard.setString(query, forType: .string)
    findContainer.findBarView.setSearching()
    let configuration = WKFindConfiguration()
    configuration.backwards = backwards
    configuration.caseSensitive = false
    configuration.wraps = true
    findTask = Task { @MainActor [weak self] in
      guard let self else { return }
      if debounce {
        try? await Task.sleep(for: .milliseconds(100))
        guard !Task.isCancelled else { return }
      }
      let result = try? await webView.find(query, configuration: configuration)
      guard !Task.isCancelled, findContainer.findBarView.query == query else { return }
      findContainer.findBarView.setMatchFound(result?.matchFound ?? false)
      findTask = nil
    }
  }

  private func clearFindHighlights() {
    guard shellReady else { return }
    let configuration = WKFindConfiguration()
    findTask = Task { @MainActor [weak self] in
      guard let self else { return }
      _ = try? await webView.find("", configuration: configuration)
      if !Task.isCancelled {
        findTask = nil
      }
    }
  }

  private func useSelectionForFind() {
    guard shellReady else { return }
    webView.evaluateJavaScript(
      "(() => { const raw = document.getElementById('raw-source'); if (raw && !raw.closest('main').hidden) return raw.value.slice(raw.selectionStart, raw.selectionEnd); return getSelection()?.toString() || ''; })()"
    ) { [weak self] result, _ in
      Task { @MainActor in
        guard let self, let query = result as? String, !query.isEmpty else { return }
        self.findContainer.findBarView.setQuery(query, notify: false)
        self.findContainer.showFindBar()
        self.find(query, backwards: false)
      }
    }
  }

  func associate(withSessionID sessionID: String, activityActive: Bool) {
    if associatedSessionID != sessionID { settleSessionActivity() }
    associatedSessionID = sessionID
    if activityActive {
      beginSessionActivity()
    } else {
      settleSessionActivity()
    }
  }

  func beginSessionActivity() {
    guard !isSessionActivityActive else { return }
    refreshIfChanged()
    isSessionActivityActive = true
    workingBaseData = lastData
    postingMonitor?.documentActivityDidBegin(self)
    if !waitsForCheckpoint {
      selectLatestDiff()
      if !readsLiveDraftText { render() }
    }
    if displayMode == .edit { setEditorEditable(canEditCurrentBuffer) }
  }

  func settleSessionActivity() {
    guard isSessionActivityActive else { return }
    // Always reread disk at settlement; don't rebuild identical draft text under the reader.
    refreshIfChanged(force: !readsLiveDraftText)
    isSessionActivityActive = false
    let settledData = lastData
    let changed = settledData != workingBaseData || versions.last?.isSyntheticBaseline == true
    workingBaseData = nil
    if changed, readError == nil, let settledData { appendVersion(settledData) }
    if waitsForCheckpoint {
      hasPendingPresentation = hasPendingPresentation || changed || isShowingWorkingDiff
    } else {
      selectLatestDiff()
      if !readsLiveDraftText { render() }
    }
    if displayMode == .edit { setEditorEditable(canEditCurrentBuffer) }
    postingMonitor?.documentDidSettle(self)
  }

  var canBeginEditing: Bool {
    if isTerminationPending { return false }
    if hasUnsavedEdits { return true }
    return !isSessionActivityActive && !hasPendingPresentation && readError == nil
      && lastData.flatMap { DocumentEditor.source(for: $0) } != nil
  }

  /// Presentation only: keep entry and live-buffer protections in their existing guards.
  var sourceEditingUnavailableReason: String? {
    if hasUnsavedEdits { return nil }
    var reasons: [String] = []
    if isSessionActivityActive {
      reasons.append("Pi is working. New editing is paused until Pi finishes.")
    }
    if hasPendingPresentation, displayMode != .edit {
      reasons.append("Show latest saved content before starting a new edit.")
    }
    if readError != nil {
      reasons.append("Editing is unavailable until the saved file can be read.")
    } else if lastData.flatMap({ DocumentEditor.source(for: $0) }) == nil {
      reasons.append("Editing requires UTF-8 text with consistent line endings.")
    }
    return reasons.isEmpty ? nil : reasons.joined(separator: " ")
  }

  func setDisplayMode(_ mode: DocumentDisplayMode) {
    guard displayMode != mode, !isSaving, !isTransitioning, !isTerminationPending,
      mode != .changes || showsChangesMode
    else { return }
    if displayMode == .edit {
      isTransitioning = true
      Task { [weak self] in
        guard let self else { return }
        defer { finishEditorTransition() }
        do {
          try await captureEditorSnapshot(freeze: true)
          editorGeneration += 1  // Reject messages from the hidden editor.
          reconcileCleanEditorWithPresentation()
          applyDisplayMode(mode)
        } catch {
          editError = "Could not capture the editor. Your edits remain available."
        }
      }
      return
    }
    if mode == .edit, managedPresentation || isPostingDraft { refreshIfChanged() }
    applyDisplayMode(mode)
  }

  private func finishEditorTransition() {
    isTransitioning = false
    if !observationClosed, displayMode == .edit { setEditorEditable(canEditCurrentBuffer) }
  }

  private func applyDisplayMode(_ requested: DocumentDisplayMode) {
    // Coverage can change while a transition out of a live editor awaits its snapshot.
    let mode = requested == .changes && !showsChangesMode ? .preview : requested
    if mode == .edit {
      guard canBeginEditing else { return }
      if !hasUnsavedEdits, !editConflict, let lastData {
        guard identityConflict == nil else { return }
        editorText = DocumentEditor.source(for: lastData)
        editorBaseData = lastData
        editorBaseURL = fileURL
      }
    }
    displayMode = mode
    focusEditorOnNextRender = mode == .edit
    render(restoreEditor: mode == .edit)
  }

  private func applyEditorSnapshot(_ snapshot: EditorSnapshot, authoritative: Bool = false) {
    guard displayMode == .edit, editorText != nil,
      snapshot.generation == editorGeneration,
      snapshot.revision >= latestEditorRevision,
      authoritative || snapshot.revision > latestEditorRevision
    else { return }
    latestEditorRevision = snapshot.revision
    updateEditorText(snapshot.source)
    if !authoritative, isSessionActivityActive, hasUnsavedEdits, !isTerminationPending {
      setEditorEditable(canEditCurrentBuffer)
    }
  }

  @discardableResult
  private func captureEditorSnapshot(freeze: Bool) async throws -> EditorSnapshot {
    guard !observationClosed, shellReady, displayMode == .edit else {
      throw DocumentEditError.unavailable
    }
    let generation = editorGeneration
    let command = freeze ? "window.captureEditorSource()" : "window.currentEditorSource()"
    guard let snapshot = EditorSnapshot(try await webView.evaluateJavaScript(command)),
      !observationClosed, displayMode == .edit, editorText != nil,
      snapshot.generation == generation, editorGeneration == generation,
      snapshot.revision >= latestEditorRevision
    else { throw DocumentEditError.unavailable }
    applyEditorSnapshot(snapshot, authoritative: true)
    return snapshot
  }

  func liveDirtyState() async throws -> Bool {
    if isTransitioning { return true }
    if displayMode == .edit { try await captureEditorSnapshot(freeze: false) }
    return hasUnsavedEdits || editConflict || isTransitioning
  }

  func prepareEditorForClose() async -> Bool {
    guard displayMode == .edit else { return true }
    guard !isSaving, !isTransitioning else { return false }
    do {
      try await captureEditorSnapshot(freeze: true)
      return true
    } catch {
      editError = "Could not inspect the editor. Your text was not discarded."
      resumeEditorAfterCloseAttempt()
      return false
    }
  }

  func resumeEditorAfterCloseAttempt() {
    if displayMode == .edit, !isSaving, !isTransitioning {
      setEditorEditable(canEditCurrentBuffer)
    }
  }

  func setTerminationPending(_ pending: Bool) {
    guard isTerminationPending != pending else { return }
    isTerminationPending = pending
    resumeEditorAfterCloseAttempt()
  }

  // A pending presentation blocks entry from a stale preview, not an already-open editor.
  // Its final input message may still be in flight when session activity settles.
  private var canEditCurrentBuffer: Bool {
    !isTerminationPending && !isTransitioning && !isSaving
      && (hasUnsavedEdits || (!isSessionActivityActive && readError == nil && editorText != nil))
  }

  private func setEditorEditable(_ editable: Bool) {
    guard shellReady else { return }
    webView.evaluateJavaScript("window.setEditorEditable(\(editable))", completionHandler: nil)
  }

  private func updateEditorText(_ source: String) {
    guard let previousSource = editorText, let editorBaseData else { return }
    let data = DocumentEditor.data(for: source, matching: editorBaseData)
    let changed = data != DocumentEditor.data(for: previousSource, matching: editorBaseData)
    editorText = source
    hasUnsavedEdits = data != editorBaseData
    editConflict = !editorBaseMatchesSavedFile
    editError = nil
    if changed {
      hasHumanEdits = true
      onHumanEdit?(.edited(revision: Self.revision(data)))
    }
  }

  func discardEdits() {
    guard !isSaving, !isTransitioning else { return }
    let discardedHumanEdits = hasHumanEdits
    hasHumanEdits = false
    editorGeneration += 1
    editorText = nil
    editorBaseData = nil
    editorBaseURL = nil
    hasUnsavedEdits = false
    editConflict = false
    editError = nil
    displayMode = .preview
    if shellReady {
      webView.evaluateJavaScript("window.retireEditor()", completionHandler: nil)
    }
    if discardedHumanEdits { onHumanEdit?(.discarded) }
    refreshIfChanged(force: true)
    if waitsForCheckpoint { presentCurrentState(selectLatest: true) }
  }

  @discardableResult
  func saveEdits() async -> Bool {
    guard !isSaving, !isTransitioning, editorText != nil, let editorBaseData, let editorBaseURL
    else { return false }
    isSaving = true
    defer {
      savingData = nil
      isSaving = false
      render()
      if displayMode == .edit { setEditorEditable(canEditCurrentBuffer) }
    }
    do {
      // Read the live textarea; an input message may still be in flight.
      let source =
        displayMode == .edit
        ? try await captureEditorSnapshot(freeze: true).source
        : (editorText ?? "")
      updateEditorText(source)
      guard !observationClosed, fileURL == editorBaseURL, identityConflict == nil else {
        throw DocumentEditError.changed
      }
      guard hasUnsavedEdits else {
        // An undo back to the baseline is still a human revision, but opening an editor is not.
        if hasHumanEdits, currentSavedRevision == Self.revision(editorBaseData) {
          hasHumanEdits = false
          onHumanEdit?(.saved(revision: Self.revision(editorBaseData)))
        }
        return true
      }
      let data = DocumentEditor.data(for: source, matching: editorBaseData)
      savingData = data
      if documentObservation.isBusy { documentDidChange() }
      try DocumentEditor.save(
        data, to: editorBaseURL, ifUnchangedFrom: editorBaseData, presenter: filePresenter)
      self.editorBaseData = data
      self.editorText = source
      hasUnsavedEdits = false
      editConflict = false
      editError = nil
      hasHumanEdits = false
      onHumanEdit?(.saved(revision: Self.revision(data)))
      refreshIfChanged(force: true)
      return true
    } catch {
      if (error as? DocumentEditError) == .changed { editConflict = true }
      editError = error.localizedDescription
      return false
    }
  }

  private func selectLatestDiff() {
    presentedGitStatus = gitStatus
    if gitStatus != .untracked {
      presentedDiff = nil
      if case .tracked(_, let head) = gitStatus, let presentedData {
        let from: DocumentVersion?
        switch head {
        case .blob(let data): from = DocumentVersion(number: 0, data: data)
        case .missing: from = DocumentVersion(number: 0, data: Data(), isSyntheticBaseline: true)
        case .unavailable: from = nil
        }
        if let from {
          presentedDiff = DocumentDiffPresentation(
            from: from, to: DocumentVersion(number: 1, data: presentedData), working: false)
        }
      }
      isShowingWorkingDiff = false
      selectedDiffVersionIndex = nil
      return
    }
    if isSessionActivityActive, let baseline = versions.last,
      let workingBaseData, let lastData
    {
      presentedDiff = DocumentDiffPresentation(
        from: DocumentVersion(
          number: baseline.number, data: workingBaseData,
          isSyntheticBaseline: baseline.isSyntheticBaseline),
        to: DocumentVersion(number: baseline.number + 1, data: lastData),
        working: true)
      isShowingWorkingDiff = true
      selectedDiffVersionIndex = nil
    } else if versions.count > 1 {
      selectDiff(at: versions.count - 1)
    } else {
      presentedDiff = nil
      isShowingWorkingDiff = false
      selectedDiffVersionIndex = nil
    }
  }

  private func selectDiff(at index: Int) {
    presentedGitStatus = .untracked
    presentedDiff = DocumentDiffPresentation(
      from: versions[index - 1], to: versions[index], working: false)
    isShowingWorkingDiff = false
    selectedDiffVersionIndex = index
  }

  private var previousDiffIndex: Int? {
    guard let presentedDiff else { return nil }
    let number = presentedDiff.working ? presentedDiff.from.number : presentedDiff.to.number - 1
    return versions.indices.dropFirst().last { versions[$0].number <= number }
  }

  private var nextDiffIndex: Int? {
    let number = presentedDiff.map { $0.working ? $0.from.number : $0.to.number } ?? 0
    return versions.indices.dropFirst().first { versions[$0].number > number }
  }

  func selectPreviousDiff() {
    guard let index = previousDiffIndex else { return }
    selectDiff(at: index)
    render()
  }

  func selectNextDiff() {
    if let index = nextDiffIndex {
      selectDiff(at: index)
    } else if canSelectNextDiff {
      selectLatestDiff()
    } else {
      return
    }
    render()
  }

  var selectedDiffDescription: String? {
    if gitComparisonIssue != nil { return "Git comparison unavailable" }
    guard let presentedDiff else { return nil }
    if presentedGitStatus.tracked {
      return presentedDiff.from.isSyntheticBaseline ? "New file → Saved" : "HEAD → Saved"
    }
    let from =
      presentedDiff.from.isSyntheticBaseline
      ? "New file" : "Version \(presentedDiff.from.number)"
    if presentedDiff.working { return "\(from) → Working" }
    if presentedDiff.from.isSyntheticBaseline {
      return "\(from) → Version \(presentedDiff.to.number)"
    }
    return "\(from) → \(presentedDiff.to.number)"
  }

  var selectedDiffDate: Date? {
    guard let presentedDiff, !presentedDiff.working, !presentedGitStatus.tracked else { return nil }
    return presentedDiff.to.capturedAt
  }

  var canSelectPreviousDiff: Bool { previousDiffIndex != nil }

  var canSelectNextDiff: Bool {
    guard gitStatus == .untracked else { return false }
    if nextDiffIndex != nil { return true }
    guard isSessionActivityActive else { return false }
    return presentedDiff?.working != true || presentedDiff?.from.number != versions.last?.number
      || presentedDiff?.to.data != lastData
  }

  var currentPostingSnapshot: DraftPostingSnapshot? {
    guard let descriptor = DraftPostingDescriptor.parse(fileURL), let lastData else { return nil }
    return DraftPostingSnapshot(data: lastData, descriptor: descriptor)
  }

  var postingSnapshots: Set<DraftPostingSnapshot> {
    guard let descriptor = DraftPostingDescriptor.parse(fileURL) else { return [] }
    let allData = versions.map(\.data) + (lastData.map { [$0] } ?? [])
    return Set(allData.map { DraftPostingSnapshot(data: $0, descriptor: descriptor) })
  }

  func setPostingStatus(_ status: DraftPostingStatus?) {
    postingStatus = status
  }

  /// Retry captured version history, not the current file or an unsaved editor buffer.
  func retryHistoryPersistence() {
    historyRetryTask?.cancel()
    historyRetryTask = nil
    retryPendingHistoryMove()
    if historyPersistenceWarning != nil { persistHistory() }
    scheduleHistoryRetryIfNeeded()
  }

  private func scheduleHistoryRetryIfNeeded() {
    guard pendingHistoryMove != nil || historyPersistenceWarning != nil else {
      historyRetryDelay = .seconds(1)
      return
    }
    guard historyRetryTask == nil, !observationClosed else { return }
    let delay = historyRetryDelay
    historyRetryDelay = min(delay * 2, .seconds(60))
    historyRetryTask = Task { [weak self] in
      try? await Task.sleep(for: delay)
      guard !Task.isCancelled else { return }
      self?.retryHistoryPersistence()
    }
  }

  private func retryPendingHistoryMove() {
    guard let pendingHistoryMove, let historyStore else { return }
    let moved = IOActivity.measure(.persistence) {
      historyStore.moveHistory(from: pendingHistoryMove.oldURL, to: pendingHistoryMove.newURL)
    }
    if moved {
      self.pendingHistoryMove = nil
      historyMigrationWarning = nil
    } else if historyMigrationWarning == nil {
      historyMigrationWarning = "Version history could not be moved yet; the viewer will retry."
    }
  }

  private func appendVersion(_ data: Data) {
    let capture = (data, Date())
    if gitTracking.accepts(capture) { appendConfirmedVersions([capture]) }
  }

  private func appendConfirmedVersions(_ captures: [DocumentGitTracking.Capture]) {
    guard !captures.isEmpty else { return }
    for capture in captures {
      let number = (capturedVersions.last?.number ?? 0) + 1
      capturedVersions.append(
        DocumentVersion(number: number, capturedAt: capture.date, data: capture.data))
    }
    if let maximumVersionCount = historyStore?.maximumVersionCount,
      capturedVersions.count > maximumVersionCount
    {
      capturedVersions.removeFirst(capturedVersions.count - maximumVersionCount)
    }
    // The displayed comparison may outlive history retention. Never retarget it by index.
    if let presentedDiff, !presentedDiff.working {
      selectedDiffVersionIndex = versions.firstIndex { $0.id == presentedDiff.to.id }
    }
    // A pending save already retains the current versions; new captures must not defeat backoff.
    if historyPersistenceWarning == nil { persistHistory() }
    scheduleHistoryRetryIfNeeded()
  }

  private func persistHistory() {
    guard let historyStore else { return }
    if IOActivity.measure(.persistence, { historyStore.save(capturedVersions, for: fileURL) }) {
      historyPersistenceWarning = nil
    } else if historyPersistenceWarning == nil {
      historyPersistenceWarning =
        "Captured version history could not be saved and will be retried. The current file and editor buffer are unchanged. Keep this document open to preserve versions awaiting persistence."
    }
  }

  private func makeGitTracking() -> DocumentGitTracking {
    DocumentGitTracking(
      file: fileURL,
      limit: historyStore?.maximumVersionCount ?? DocumentHistoryStore.defaultMaximumVersionCount
    ) {
      [weak self] status, captures in
      self?.applyGitStatus(status, captures: captures)
    }
  }

  private func applyGitStatus(_ status: DocumentGitStatus, captures: [DocumentGitTracking.Capture])
  {
    let first = !receivedGitStatus
    receivedGitStatus = true
    let changed = status != gitStatus
    if changed { gitStatus = status }
    appendConfirmedVersions(captures)
    if status == .untracked, capturedVersions.last?.data != lastData, readError == nil,
      !isSessionActivityActive
    {
      documentDidChange()
    }
    guard changed || !captures.isEmpty else { return }
    updateChangesVisibility()
    if waitsForCheckpoint {
      if changed && !first && showsChangesMode { hasPendingPresentation = true }
      // Initial Git resolution describes the already presented bytes, not queued disk content.
      if hasPendingPresentation && !(first && status != .untracked) { return }
    }
    selectLatestDiff()
    if displayMode == .changes { render() }
  }

  private func updateChangesVisibility() {
    if displayMode == .changes && !showsChangesMode { applyDisplayMode(.preview) }
  }

  var showsChangesMode: Bool {
    guard let checkout = gitStatus.checkout, let codeReviewCheckout else { return true }
    return codeReviewCheckout.path != checkout.path
  }

  private func loadShell() {
    guard let shellURL = URL(string: "galley://document/index.html") else { return }
    webView.load(URLRequest(url: shellURL))
  }

  private func render(restoreEditor: Bool = false) {
    guard shellReady else { return }
    metadataTask?.cancel()
    defer {
      resetSelectionComment()
      if let presentedReadError { showReadError(presentedReadError) }
    }
    if displayMode == .changes {
      renderDiff()
      return
    }
    if displayMode == .raw || displayMode == .edit {
      // Only an explicit entry or new shell may replace the live editor value.
      if displayMode != .edit || restoreEditor {
        renderRawSource()
      } else if presentedReadError == nil {
        webView.evaluateJavaScript(
          "document.getElementById('render-error').hidden = true", completionHandler: nil)
      }
      return
    }
    localAssetObservation = nil
    localAssetVersion += 1
    let previewContent =
      editorText.flatMap {
        hasUnsavedEdits ? DocumentContent.parse(Data($0.utf8), fileURL: fileURL) : nil
      } ?? content
    var payload: [String: Any] = [
      "markdown": previewContent.markdown,
      "sourcePath": fileURL.path,
      "localAssetVersion": localAssetVersion,
    ]
    if let repository = DraftRepositoryParser.repository(for: fileURL) {
      payload["repository"] = [
        "host": repository.host,
        "owner": repository.owner,
        "repository": repository.repository,
      ]
    }
    guard
      let data = try? JSONSerialization.data(withJSONObject: payload),
      let json = String(data: data, encoding: .utf8)
    else {
      showReadError("Could not encode the document for rendering.")
      return
    }
    webView.evaluateJavaScript("window.renderDocument(\(json))", completionHandler: nil)
  }

  private func renderRawSource() {
    localAssetObservation = nil
    if displayMode == .edit {
      editorGeneration += 1
      latestEditorRevision = 0
    }
    let payload: [String: Any] = [
      "source": displayMode == .edit
        ? (editorText ?? "") : String(decoding: presentedData ?? Data(), as: UTF8.self),
      "sourcePath": fileURL.path,
      "editable": displayMode == .edit && canEditCurrentBuffer,
      "focus": focusEditorOnNextRender,
      "editorGeneration": editorGeneration,
    ]
    guard
      let data = try? JSONSerialization.data(withJSONObject: payload),
      let json = String(data: data, encoding: .utf8)
    else {
      showReadError("Could not encode the source for rendering.")
      return
    }
    focusEditorOnNextRender = false
    webView.evaluateJavaScript("window.renderSource(\(json))", completionHandler: nil)
  }

  private func renderDiff() {
    localAssetObservation = nil
    var payload: [String: Any] = [
      "sourcePath": fileURL.path
    ]
    let selectedDiff: SourceDiff?
    if let presentedDiff {
      selectedDiff = SourceDiff.between(presentedDiff.from.data, and: presentedDiff.to.data)
      payload["fromVersion"] = presentedDiff.from.number
      if presentedDiff.working {
        payload["working"] = true
      } else {
        payload["toVersion"] = presentedDiff.to.number
      }
    } else {
      selectedDiff = nil
    }
    if let selectedDiff {
      payload["additions"] = selectedDiff.additions
      payload["deletions"] = selectedDiff.deletions
      payload["lines"] = selectedDiff.lines.map { line in
        var encoded: [String: Any] = [
          "kind": line.kind.rawValue,
          "text": line.text,
        ]
        if let oldLine = line.oldLine { encoded["oldLine"] = oldLine }
        if let newLine = line.newLine { encoded["newLine"] = newLine }
        if let segments = line.segments {
          encoded["segments"] = segments.map { segment in
            [
              "text": segment.text,
              "changed": segment.changed,
            ]
          }
        }
        return encoded
      }
    } else {
      payload["lines"] = []
      payload["additions"] = 0
      payload["deletions"] = 0
    }
    guard
      let data = try? JSONSerialization.data(withJSONObject: payload),
      let json = String(data: data, encoding: .utf8)
    else {
      showReadError("Could not encode the source diff for rendering.")
      return
    }
    webView.evaluateJavaScript("window.renderDiff(\(json))", completionHandler: nil)
  }

  private func observeLocalAssets(_ urls: [String]) {
    guard displayMode == .preview else { return }
    let references = urls.compactMap { URL(string: $0).flatMap(assetSchemeHandler.reference(for:)) }
    localAssetObservation = LocalAssetMonitor.shared.observe(
      Set(references),
      isForeground: { [weak self] in
        guard let view = self?.webView else { return false }
        return view.window?.isKeyWindow == true && !view.isHiddenOrHasHiddenAncestor
      }, onChange: { [weak self] in self?.reloadLocalAssets() })
  }

  private func resolveGitHubReferences(
    renderID: String,
    references: [GitHubReference]
  ) {
    metadataTask?.cancel()
    let resolver = metadataResolver
    metadataTask = Task { [weak self, fileURL] in
      let metadata = await resolver.resolve(references, for: fileURL)
      guard !Task.isCancelled, !metadata.isEmpty else { return }
      self?.applyGitHubReferenceMetadata(metadata, renderID: renderID)
    }
  }

  private func applyGitHubReferenceMetadata(
    _ metadata: [GitHubReferenceMetadata],
    renderID: String
  ) {
    guard
      let metadataData = try? JSONEncoder().encode(metadata),
      let metadataJSON = String(data: metadataData, encoding: .utf8),
      let renderIDData = try? JSONSerialization.data(
        withJSONObject: renderID, options: .fragmentsAllowed),
      let renderIDJSON = String(data: renderIDData, encoding: .utf8)
    else { return }
    webView.evaluateJavaScript(
      "window.applyGitHubReferenceMetadata(\(renderIDJSON), \(metadataJSON))",
      completionHandler: nil
    )
  }

  private func showReadError(_ message: String) {
    guard shellReady,
      let data = try? JSONSerialization.data(withJSONObject: message, options: .fragmentsAllowed),
      let json = String(data: data, encoding: .utf8)
    else { return }
    webView.evaluateJavaScript("window.showReadError(\(json))", completionHandler: nil)
  }

  private func openLink(_ href: String) {
    guard !href.hasPrefix("#") else { return }
    guard
      let resolved = URL(string: href, relativeTo: fileURL.deletingLastPathComponent())?.absoluteURL
    else {
      return
    }
    openResolvedLink(resolved)
  }

  private func openResolvedLink(_ resolved: URL) {
    if resolved.isFileURL {
      let markdownExtensions = Set(["md", "markdown", "mdown", "mkd", "mkdn"])
      if markdownExtensions.contains(resolved.pathExtension.lowercased()) {
        onOpenDocument?(resolved)
      } else {
        NSWorkspace.shared.open(resolved)
      }
      return
    }

    guard let scheme = resolved.scheme?.lowercased(),
      ["http", "https", "mailto"].contains(scheme)
    else { return }
    NSWorkspace.shared.open(resolved)
  }

  private func isShellURL(_ url: URL) -> Bool {
    url.scheme == "galley"
      && url.host == "document"
      && url.path == "/index.html"
  }
}

extension DocumentTab: WKNavigationDelegate {
  func webView(
    _ webView: WKWebView,
    decidePolicyFor navigationAction: WKNavigationAction
  ) async -> WKNavigationActionPolicy {
    guard navigationAction.targetFrame?.isMainFrame != false,
      let url = navigationAction.request.url
    else {
      return .cancel
    }

    if isShellURL(url) {
      return .allow
    }
    if navigationAction.navigationType == .linkActivated {
      openResolvedLink(url)
    }
    return .cancel
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    shellReady = true
    render(restoreEditor: true)
  }
}

@MainActor
private final class WebMessageHandler: NSObject, WKScriptMessageHandler {
  var onLink: ((String) -> Void)?
  var onResolveGitHubReferences: ((String, [GitHubReference]) -> Void)?
  var onObserveLocalAssets: (([String]) -> Void)?
  var onEditorChanged: ((EditorSnapshot) -> Void)?
  var onSelectionComment: ((Int, DocumentSelectionQuote?) -> Void)?

  func userContentController(
    _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
  ) {
    let origin = message.frameInfo.securityOrigin
    guard message.frameInfo.isMainFrame,
      origin.protocol == "galley",
      origin.host == "document"
    else { return }

    if message.name == "selectionComment", let payload = message.body as? [String: Any],
      let context = payload["context"] as? Int
    {
      var margin: CGPoint?
      if let x = payload["x"] as? Double, let bottom = payload["bottom"] as? Double,
        x.isFinite, bottom.isFinite
      {
        margin = CGPoint(x: x, y: bottom)
      }
      onSelectionComment?(
        context,
        (payload["quote"] as? String).map { DocumentSelectionQuote(text: $0, margin: margin) })
      return
    }
    if message.name == "openLink", let href = message.body as? String {
      onLink?(href)
      return
    }
    if message.name == "observeLocalAssets", let urls = message.body as? [String] {
      onObserveLocalAssets?(urls)
      return
    }
    if message.name == "editorChanged", let snapshot = EditorSnapshot(message.body) {
      onEditorChanged?(snapshot)
      return
    }
    guard
      message.name == "resolveGitHubReferences",
      let payload = message.body as? [String: Any],
      let renderID = payload["renderID"] as? String,
      let rawReferences = payload["references"],
      let data = try? JSONSerialization.data(withJSONObject: rawReferences),
      let references = try? JSONDecoder().decode([GitHubReference].self, from: data)
    else { return }
    onResolveGitHubReferences?(renderID, references)
  }
}
