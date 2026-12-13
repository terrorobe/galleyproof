import AppKit
import CryptoKit
import Foundation
import WebKit

struct RepositoryReviewComparisonState {
  let selection: GitReviewSelection
  let endpoints: GitReviewEndpoints?
  let preference: ReviewComparisonPreference
  let agentComparison: AgentReviewResolvedComparison?
}

/// A rendered endpoint of the selected file, separate from the saved source/diff layout.
enum ReviewMarkdownSide: String {
  case old = "previewOld"
  case new = "previewNew"
}

struct ReviewMetadata: Codable {
  var selection = GitReviewSelection()
  var endpoints: GitReviewEndpoints?
  var selectedPath: String?
  var mode = "split"
  /// Nil or false: Split follows the reading width (Unified when narrow) until a mode is chosen.
  var explicitMode: Bool?
  var ignoreWhitespace: Bool?
  // Imported once into the agent ledger; preference saves do not own annotation edits.
  var notes: [ReviewNote] = []
  // Decode legacy review-only geometry; workspace sessions own new window frames.
  var windowFrame: String?
}

struct ReviewMetadataStore {
  let directory: URL

  init(directory: URL = ViewerProfile.supportDirectory.appendingPathComponent("Reviews")) {
    self.directory = directory
  }

  var agentStateURL: URL { directory.appendingPathComponent("AgentReview.sqlite") }

  func url(for root: String) -> URL {
    let key = SHA256.hash(data: Data(root.utf8)).map { String(format: "%02x", $0) }.joined()
    return directory.appendingPathComponent("\(key).json")
  }

  func load(root: String) throws -> ReviewMetadata {
    let url = url(for: root)
    guard FileManager.default.fileExists(atPath: url.path) else { return ReviewMetadata() }
    return try JSONDecoder().decode(ReviewMetadata.self, from: Data(contentsOf: url))
  }

  func save(_ metadata: ReviewMetadata, root: String) throws {
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let data = try JSONEncoder().encode(metadata)
    let url = url(for: root)
    try data.write(to: url, options: [.atomic])
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
  }
}

private struct ReviewRenderPayload: Encodable, Sendable {
  let id: String
  let path: String
  let oldPath: String?
  let oldContent: String?
  let newContent: String?
  let notice: String?
  let mode: String
  var ignoreWhitespace = false
  var loadOnRequest = false
  var allowLargeDiff = false
  let notes: [ReviewRenderNote]
  var notePhases: [String: ReviewFeedbackPhase] = [:]
  var provisional = false
  /// A card click belongs to this file selection, even if a later selection has the same ID.
  var fileGeneration = 0
  /// Keep the file's current scroll position although its rendered identity changed.
  var keepScroll = false
}

/// A note as the code view draws it. Outdated notes are listed above the diff, never at lines.
private struct ReviewRenderNote: Encodable, Sendable {
  let id: String
  let body: String
  let side: String
  let start: Int
  let end: Int
  var outdated = false
  var reveal = false
  let editorGeneration: Int?

  init(
    _ note: ReviewNote, outdated: Bool = false, reveal: Bool = false, editorGeneration: Int? = nil
  ) {
    id = note.id
    body = note.body
    side = note.side
    start = note.start
    end = note.end
    self.outdated = outdated
    self.reveal = reveal
    self.editorGeneration = editorGeneration
  }
}

private struct ReviewTreePayload: Encodable {
  let generation: Int
  let files: [GitReviewFile]
  let selectedPath: String?
  let loading: Bool
  let revealSelection: Bool
  /// Notes per path, shown in the tree.
  let noteCounts: [String: Int]
}

struct ReviewChangeObservation: Sendable {
  let fingerprint: String
  let untracked: [String]?
}

struct RepositoryReviewPreparedState: Sendable {
  let preparation: GitReviewPreparation
  let paths: [String]
  var history: [GitReviewCommit] = []
  /// The remembered base, or a first-use detection when none is remembered.
  var base: String? = nil
  var mergeBase: String? = nil
  /// The checked-out branch; nil when HEAD is detached.
  var branch: String? = nil
  /// The change fingerprint read before preparation, when automatic refresh is on.
  var fingerprint: String? = nil
}

/// Why an automatic refresh waits. The displayed comparison never changes under these.
enum AutoRefreshHold: Equatable, Sendable {
  case piWorking, editing, dialog, selecting
}

private struct ReviewComparisonPayload: Encodable {
  let generation: Int
  let identity: String
  let patch: String
}

@MainActor
final class RepositoryReviewModel: NSObject, ObservableObject, WKNavigationDelegate,
  WKScriptMessageHandler
{
  let repository: GitReviewRepository
  let webView: WKWebView
  @Published private(set) var selection: GitReviewSelection
  @Published private(set) var endpoints: GitReviewEndpoints?
  @Published var mode: String {
    didSet {
      guard mode != oldValue else { return }
      invalidateSearch()
      selectedRange = nil
      save()
      render()
    }
  }
  /// A display mode the human chose. Otherwise Split shows as Unified while reading is narrow.
  private(set) var modeExplicit: Bool
  @Published private(set) var ignoreWhitespace: Bool
  /// Split or Unified, restored when a full-file display is turned off.
  private(set) var lastDiffMode = "split"
  /// Set by the code view when the reading area is narrower than the Files chooser threshold.
  @Published private(set) var narrowReading = false
  @Published var notes: [ReviewNote] {
    didSet {
      guard notes != oldValue else { return }
      if !receivingEditorText { render(debounce: true) }
      if notes.map(\.anchorKey) != oldValue.map(\.anchorKey) { classifyNotes(previous: oldValue) }
      guard !installingAnnotations else { return }
      recordInteraction()
      persistNotes()
    }
  }
  @Published var notePhases: [String: ReviewFeedbackPhase] = [:] {
    didSet { if notePhases != oldValue { render() } }
  }
  var onNotesChanged: (([ReviewNote]) throws -> Void)?
  private var noteSaveFailure: Error?

  private func persistNotes() {
    do {
      try onNotesChanged?(notes)
      noteSaveFailure = nil
    } catch { noteSaveFailure = error }
  }
  var onInteraction: (() -> Void)?
  /// Commit GUI choices (including a preference change for the same diff) before publishing them.
  /// Agent installation uses applyPreparedComparison after its own durable checkpoint transaction.
  var onComparisonPrepared:
    ((AgentReviewResolvedComparison, Bool, ReviewComparisonPreference) throws -> Void)?
  var onComparisonInstalled: (() -> Void)?
  /// The comparison bar's state; Pi's comparison is kept while another view is shown.
  @Published private(set) var preference: ReviewComparisonPreference
  @Published private(set) var agentComparison: AgentReviewResolvedComparison?
  @Published private(set) var history: [GitReviewCommit] = []
  private var reusableHistory: (limit: Int, rows: [GitReviewCommit])?
  private var checkoutEvent = 0
  @Published private(set) var mergeBase: String?
  /// The ref used to compute mergeBase. A later checkpoint may request a different workspace base.
  private(set) var historyBase: String?
  @Published var showingCommitList = false
  @Published var showingBaseChooser = false {
    didSet { if showingBaseChooser && !oldValue { baseDraft = preference.base?.ref ?? "" } }
  }
  @Published var baseDraft = ""
  private var historyLimit = 200
  @Published var showingComparisonEditor = false {
    didSet {
      guard showingComparisonEditor != oldValue else { return }
      if showingComparisonEditor {
        comparisonDraft = comparison?.selection ?? selection
        comparisonDraft.includeUntracked = preference.includeUntracked
        comparisonEditorError = nil
        comparisonDraftKeepsPins = true
      } else if isApplyingComparison {
        cancelComparisonPreparation()
      }
    }
  }
  @Published var comparisonDraft = GitReviewSelection()
  @Published var comparisonDraftKeepsPins = true
  /// Inclusion is a human preference, not a revision expression that releases endpoint pins.
  var canKeepComparisonDraftPins: Bool {
    var displayed = selection
    displayed.includeUntracked = comparisonDraft.includeUntracked
    return endpoints != nil && comparisonDraft == displayed
  }
  @Published private(set) var comparisonEditorError: String?
  @Published private(set) var isApplyingComparison = false
  @Published var showingRangeEditor = false {
    didSet {
      if showingRangeEditor && !oldValue {
        rangeLocationID = location?.id
        let oldSide =
          content?.newContent == nil
          || (effectiveDisplayMode == "old" && content?.oldContent != nil)
        rangeSide = selectedRange?.side ?? (oldSide ? "deletions" : "additions")
        rangeStart = String(selectedRange?.start ?? 1)
        rangeEnd = String(selectedRange?.end ?? 1)
      }
    }
  }
  @Published var rangeSide = "additions"
  @Published var rangeStart = "1"
  @Published var rangeEnd = "1"
  @Published var showingFind = false
  @Published private(set) var filesVisible = true
  @Published private(set) var isSelecting = false
  @Published private(set) var annotationLoadError: String?
  private var installingAnnotations = false
  private var legacyNotes: [ReviewNote]?
  @Published var showAllFiles = false {
    didSet { renderTree() }
  }
  @Published var findQuery = "" {
    didSet { if findQuery != oldValue { invalidateSearch() } }
  }
  @Published var findFocusToken = 0
  @Published private(set) var comparison: GitReviewComparison?
  @Published private(set) var paths: [String] = []
  @Published private(set) var selectedPath: String?
  @Published private(set) var error: String?
  @Published private(set) var persistenceError: String?
  @Published private(set) var isLoading = false
  @Published private(set) var isLoadingFile = false
  @Published private(set) var searchResult: String?
  @Published private(set) var selectedRange: (side: String, start: Int, end: Int)?
  @Published private var displayedFile: PreparedReviewFile?
  var location: ReviewLocation? { displayedFile?.location }
  private var content: GitReviewFileContent? { displayedFile?.content }
  @Published private(set) var markdownPreviewSide: ReviewMarkdownSide?
  /// Automatic refresh of mutable comparisons: file events, a debounce, and a fingerprint check.
  @Published private(set) var refreshHold: AutoRefreshHold?
  /// Window-level reasons to wait: Pi activity, feedback editing, and confirmations.
  var autoRefreshHold: (() -> AutoRefreshHold?)?
  private(set) var autoRefreshEnabled = false
  private var changeWatcher: RepositoryChangeWatcher?
  private let pathInventory = UntrackedPathInventory()
  // Without a subscribed watcher, only reuse a walk within a single preparation.
  private var watchedInventory: UntrackedPathInventory? {
    changeWatcher?.coversCheckout == true ? pathInventory : nil
  }
  private var changePending = false
  private var changeNoticedAt: ContinuousClock.Instant?
  /// One fingerprint read at a time, spaced by at least twice the debounce and three times the
  /// previous read's duration, so continuous churn in a large checkout cannot run Git back to back.
  private var fingerprinting = false
  private var changedWhileFingerprinting = false
  private var nextFingerprintAt: ContinuousClock.Instant?
  private(set) var fingerprintReads = 0
  private var appliedFingerprint: String?
  private var autoRefreshTask: Task<Void, Never>?
  private var autoRefreshGeneration = 0
  /// Debounce after the last file event, and the shortest interval between fingerprint reads.
  var autoRefreshDelay: Duration = .seconds(1)
  @Published private(set) var branchName: String?
  @Published private(set) var comparisonReadAt: Date?
  /// Added and deleted line counts of the selected file's diff, reported by the code view.
  @Published private(set) var lineCounts: ReviewLineCounts?
  @Published private(set) var canGoBack = false
  @Published private(set) var canGoForward = false
  private let store: ReviewMetadataStore
  private var canPersist = true
  private var selectedFile: GitReviewFile?
  private var ready = false
  private var generation = 0
  private var preparationGeneration = 0
  private var fileGeneration = 0
  private var confirmedLargeFile = false
  private var navigation: [String] = []
  private var navigationIndex = -1
  private var renderTask: Task<Void, Never>?
  private var preparationTask:
    Task<(RepositoryReviewPreparedState, ReviewComparisonPreference), Error>?
  private var fileTask: Task<PreparedReviewFile, Never>?
  private var warmTask: Task<Void, Never>?
  private var cachedFiles: [String: PreparedReviewFile] = [:]
  private var cachedBytes = 0
  private var patchID = ""
  private var rangeLocationID: String?
  private var searchGeneration = 0
  /// The path whose scroll position a refresh keeps in the next render.
  private var keepScrollPath: String?
  /// Each note's place in the displayed comparison.
  @Published private(set) var noteStates: [String: ReviewNoteState] = [:]
  private var classificationTask: Task<Void, Never>?
  private var noteFiles: [String: GitReviewFile] = [:]
  private var showNoteTask: Task<Void, Never>?
  /// Revealing or composing a line note may need the other side until the next file or mode choice.
  @Published private var revealedFileMode: String?
  /// A note to scroll to and highlight once its file renders.
  private var revealNoteID: String?
  /// The navigation cursor advances even past an unavailable note; it is not proof of a match.
  private var noteNavigationID: String?
  /// The note open in the inline editor. While one is open, comparison updates wait.
  @Published private(set) var composingNoteID: String?
  /// The inline editor has keyboard focus; code commands are then disabled.
  @Published private(set) var composerFocused = false
  /// Once a render has crossed the bridge, only that editor can supply its final text.
  private var composerGeneration = 0
  private var composerSentToPage = false
  private var capturingComposer = false
  private var receivingEditorText = false
  var noteInteractionBlocked: (() -> Bool)?
  private var canStartNoteAction: Bool {
    !capturingComposer && noteInteractionBlocked?() != true
  }
  private var searchMatchCount: Int?

  init(
    repository: GitReviewRepository, store: ReviewMetadataStore = ReviewMetadataStore(),
    restoredComparison: RepositoryReviewComparisonState? = nil
  ) {
    self.repository = repository
    self.store = store
    var loadError: String?
    let metadata: ReviewMetadata
    do {
      metadata = try store.load(root: repository.root.path)
    } catch {
      metadata = ReviewMetadata()
      loadError =
        "Cannot load review metadata; existing data will not be overwritten: \(error.localizedDescription)"
    }
    if let restoredComparison {
      selection = restoredComparison.selection
      endpoints = restoredComparison.endpoints
      preference = restoredComparison.preference
      agentComparison = restoredComparison.agentComparison
    } else {
      selection = metadata.selection
      endpoints = metadata.endpoints
      preference = .restored(
        from: metadata.selection, pinned: metadata.endpoints != nil, agent: false)
    }
    mode = metadata.mode
    ignoreWhitespace = metadata.ignoreWhitespace ?? false
    modeExplicit = metadata.explicitMode ?? false
    if metadata.mode == "unified" { lastDiffMode = "unified" }
    notes = metadata.notes
    legacyNotes = loadError == nil ? metadata.notes : nil
    selectedPath = metadata.selectedPath
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    webView = WKWebView(frame: .zero, configuration: configuration)
    super.init()
    persistenceError = loadError
    canPersist = loadError == nil
    classifyNotes()
    configuration.userContentController.add(self, name: "reviewEvent")
    webView.navigationDelegate = self
    do {
      webView.loadHTMLString(try WebAssets.reviewShell(), baseURL: nil)
    } catch {
      self.error = error.localizedDescription
    }
  }

  var visibleFiles: [GitReviewFile] {
    let changed = comparison?.files ?? []
    let all: [GitReviewFile]
    if showAllFiles {
      let byPath = Dictionary(
        changed.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
      all = Set(paths + changed.map(\.path)).sorted().map {
        byPath[$0] ?? GitReviewFile(path: $0, oldPath: nil, status: "=")
      }
    } else {
      all = changed
    }
    return all
  }

  /// The selected segment. Pi without a Pi comparison falls back to what is displayed.
  var comparisonView: ReviewComparisonView {
    guard preference.view == .pi, agentComparison == nil else { return preference.view }
    return ReviewComparisonPreference.inferred(from: selection, agent: false).view
  }

  /// An active base segment describes the installed selection, even if a checkpoint named a
  /// different base for the next explicit refresh or selection.
  private var barBase: String? {
    comparisonView == .base ? (comparison?.selection ?? selection).base : preference.base?.ref
  }

  var baseTitle: String { barBase.map { "vs \($0)" } ?? "vs base" }

  /// The checked-out branch, or the commit a detached HEAD points at.
  var branchTitle: String {
    if let branchName { return branchName }
    if let head = history.first?.revision { return "Detached at \(Self.short(head))" }
    return comparison == nil ? "Reading…" : "No commits yet"
  }

  /// The comparison's status for the toolbar slot, or nil.
  var status: WorkspaceStatus? {
    switch refreshHold {
    case .piWorking:
      return WorkspaceStatus(
        id: "refresh-held", text: "Pi working · diff updates when Pi settles", symbol: "ellipsis",
        tone: .progress)
    case .editing:
      return WorkspaceStatus(
        id: "refresh-held", text: "Files changed · updates after this note",
        symbol: "arrow.triangle.2.circlepath", tone: .attention)
    case .dialog:
      return WorkspaceStatus(
        id: "refresh-held", text: "Files changed · updates when the dialog closes",
        symbol: "arrow.triangle.2.circlepath", tone: .attention)
    case .selecting, nil:
      break
    }
    if preference.agentUnseen && comparisonView != .pi && agentComparison != nil {
      return WorkspaceStatus(
        id: "pi-checkpoint", text: "Pi checkpoint ready", symbol: "sparkles", tone: .progress,
        actionTitle: "Show", action: .showPi)
    }
    return nil
  }

  /// Views that reread local content. Explicit commit picks only watch for a new tip.
  var followsLocalChanges: Bool {
    guard let comparison else { return false }
    if [comparison.oldEndpoint.kind, comparison.newEndpoint.kind].contains(where: {
      $0 == .index || $0 == .workingTree
    }) {
      return true
    }
    switch comparisonView {
    case .commits: return endpoints == nil && preference.commits == nil
    case .other: return endpoints == nil
    case .pi, .uncommitted, .base: return endpoints == nil
    }
  }

  /// Starts watching the checkout. Changes refresh a mutable view after a debounce, once a
  /// fingerprint shows the change matters, and never while something holds the view.
  func startAutoRefresh() {
    guard !autoRefreshEnabled else { return }
    autoRefreshEnabled = true
    let repository = repository
    Task { [weak self] in
      let directories = await Task.detached(priority: .utility) { repository.gitDirectories() }
        .value
      guard let self, autoRefreshEnabled else { return }
      changeWatcher = RepositoryChangeWatcher(
        root: repository.root, gitDirectories: directories,
        queue: DispatchQueue(label: "GalleyProof.repository-watch", qos: .utility)
      ) { [weak self] change in
        Task { @MainActor [weak self] in self?.noticeLocalChange(change) }
      }
      // A ref or file may have moved between the initial read and FSEvents subscribing.
      noticeLocalChange()
    }
  }

  func noticeLocalChange(_ change: RepositoryChangeWatcher.Change = .membership) {
    guard autoRefreshEnabled else { return }
    if change == .membership { pathInventory.invalidate() }
    checkoutEvent += 1
    reusableHistory = nil
    let now = ContinuousClock.now
    if !changePending { changeNoticedAt = now }
    changePending = true
    if fingerprinting {
      // The running read may predate this change; it schedules the next one when it finishes.
      changedWhileFingerprinting = true
      return
    }
    // Debounce bursts, but evaluate continuous activity at least every few seconds.
    let latest = (changeNoticedAt ?? now) + autoRefreshDelay * 4
    scheduleAutoRefresh(after: rateLimited(max(.zero, min(autoRefreshDelay, latest - now))))
  }

  private func rateLimited(_ delay: Duration) -> Duration {
    guard let next = nextFingerprintAt else { return delay }
    return max(delay, next - ContinuousClock.now)
  }

  private func scheduleAutoRefresh(after delay: Duration? = nil) {
    autoRefreshGeneration += 1
    let request = autoRefreshGeneration
    autoRefreshTask?.cancel()
    autoRefreshTask = Task { [weak self, delay = delay ?? autoRefreshDelay] in
      try? await Task.sleep(for: delay)
      guard !Task.isCancelled, let self, request == autoRefreshGeneration else { return }
      await evaluateAutoRefresh()
    }
  }

  private func finishAutoRefresh() {
    changePending = false
    changeNoticedAt = nil
    if refreshHold != nil { refreshHold = nil }
  }

  private var localRefreshHold: AutoRefreshHold? {
    if composingNoteID != nil { return .editing }
    if showingComparisonEditor || showingRangeEditor || showingCommitList || showingBaseChooser {
      return .dialog
    }
    if isSelecting { return .selecting }
    return nil
  }

  /// Holds can begin during either asynchronous read. Keep the event, not the prepared bytes;
  /// when the hold ends, compare against the installed view and prepare again if needed.
  private func deferAutoRefreshIfHeld() -> Bool {
    guard let hold = autoRefreshHold?() ?? localRefreshHold else { return false }
    changePending = true
    if refreshHold != hold { refreshHold = hold }
    scheduleAutoRefresh(after: rateLimited(autoRefreshDelay))
    return true
  }

  private func evaluateAutoRefresh() async {
    guard changePending, autoRefreshEnabled else { return }
    guard !isLoading else {
      scheduleAutoRefresh()
      return
    }
    let pickedAt =
      comparisonView == .commits && endpoints == nil
      ? preference.commits?.head ?? comparison?.newEndpoint.revision : nil
    guard comparison != nil, followsLocalChanges || pickedAt != nil else {
      finishAutoRefresh()
      return
    }
    guard !deferAutoRefreshIfHeld(), !fingerprinting else { return }
    fingerprinting = true
    fingerprintReads += 1
    changedWhileFingerprinting = false
    let started = ContinuousClock.now
    let request = preparationGeneration
    let repository = repository
    let (changed, observation) = await Self.checkLocalChange(
      in: repository, pickedAt: pickedAt, selection: selection, endpoints: endpoints,
      applied: appliedFingerprint, inventory: watchedInventory)
    fingerprinting = false
    let elapsed = ContinuousClock.now - started
    nextFingerprintAt = ContinuousClock.now + max(autoRefreshDelay * 2, elapsed * 3)
    guard !Task.isCancelled, autoRefreshEnabled, changePending else { return }
    // A confirmed change starts a fresh preparation. Do not starve it by repeating the
    // fingerprint on every event in a busy checkout.
    if (!changed && changedWhileFingerprinting) || request != preparationGeneration {
      scheduleAutoRefresh(after: rateLimited(autoRefreshDelay))
      return
    }
    if changed && deferAutoRefreshIfHeld() { return }
    finishAutoRefresh()
    if changed {
      prepareAndApply(selection, endpoints: endpoints, automatic: true, observation: observation)
      if changedWhileFingerprinting { noticeLocalChange(.contentOrRefs) }
    }
  }

  /// Run off-main in the refresh task itself so canceling it also cancels its bounded Git reads.
  @concurrent private static func checkLocalChange(
    in repository: GitReviewRepository, pickedAt: String?, selection: GitReviewSelection,
    endpoints: GitReviewEndpoints?, applied: String?, inventory: UntrackedPathInventory?
  ) async -> (Bool, ReviewChangeObservation?) {
    if let pickedAt {
      // A pick needs only HEAD, not a status scan or another preparation on ordinary edits.
      return (repository.headRevision().map { $0 != pickedAt } ?? false, nil)
    }
    do {
      let paths = try repository.untrackedPaths(
        for: selection, endpoints: endpoints, inventory: inventory)
      let fingerprint = try repository.changeFingerprint(
        for: selection, endpoints: endpoints, untracked: paths)
      return (
        fingerprint != applied, ReviewChangeObservation(fingerprint: fingerprint, untracked: paths)
      )
    } catch { return (true, nil) }
  }

  var canShowCommits: Bool { !history.isEmpty }
  var displayedCommitRange: GitReviewCommitRange? {
    comparison?.commitRange(checkoutTip: history.first?.revision)
  }
  // Allow recovery from a failed initial base preparation, when there is no history yet.
  var canShowBase: Bool { comparison == nil || canShowCommits }

  /// The index of the single commit shown in Commits; nil for ranges and other views.
  var commitIndex: Int? {
    guard comparisonView == .commits, !history.isEmpty else { return nil }
    guard let pick = preference.commits else { return 0 }
    guard !pick.isRange else { return nil }
    return history.firstIndex { $0.revision == pick.newest }
  }

  var canStepOlderCommit: Bool {
    commitIndex.map { $0 + 1 < history.count } == true && !isLoading
  }

  var canStepNewerCommit: Bool { (commitIndex ?? 0) > 0 && !isLoading }

  /// First-parent commits since the base's merge base, when the base is related.
  var branchCommitCount: Int? {
    guard let mergeBase else { return nil }
    return history.firstIndex { $0.revision == mergeBase }
  }

  /// A one-line description of what the selected view compares.
  var comparisonContext: String {
    guard let comparison else { return "" }
    let count = comparison.files.count
    let files = "\(count) file\(count == 1 ? "" : "s")"
    switch comparisonView {
    case .commits:
      if let pick = preference.commits, pick.isRange {
        var commits = ""
        if let newest = history.firstIndex(where: { $0.revision == pick.newest }),
          let oldest = history.firstIndex(where: { $0.revision == pick.oldest })
        {
          commits = " · \(oldest - newest + 1) commits"
        }
        return "\(Self.short(pick.oldest)) … \(Self.short(pick.newest))\(commits) · \(files)"
      }
      let revision = comparison.newEndpoint.revision ?? ""
      let subject = history.first { $0.revision == revision }?.subject ?? ""
      if preference.commits == nil {
        return "Last commit · \(Self.short(revision)) \(subject) · \(files)"
      }
      var position = ""
      if let index = commitIndex, let total = branchCommitCount, index < total {
        position = " · \(index + 1) of \(total)"
      }
      return "\(Self.short(revision)) \(subject)\(position) · \(files)"
    case .base:
      if let head = history.first?.revision, comparison.oldEndpoint.revision == head,
        comparison.selection.includeUntracked == preference.includeUntracked
      {
        return "Same as Uncommitted · \(files)"
      }
      return "since \(endpointTitle(comparison.oldEndpoint)) · \(files)"
    case .uncommitted where comparison.oldEndpoint.kind == .empty && endpoints == nil:
      return "No commits yet · working tree · \(files)"
    case .pi, .uncommitted, .other:
      return
        "\(endpointTitle(comparison.oldEndpoint)) → \(endpointTitle(comparison.newEndpoint)) · \(files)"
    }
  }

  /// The empty-result message names the view; loading and failures have their own states.
  var emptyComparisonMessage: String {
    switch comparisonView {
    case .pi: "No changes in Pi's comparison"
    case .uncommitted: "No uncommitted changes"
    case .commits:
      preference.commits?.isRange == true
        ? "No changes in these commits" : "No changes in this commit"
    case .base: "No changes \(barBase.map { "since \($0)" } ?? "since the base")"
    case .other: "No changes in this comparison"
    }
  }

  var isEmptyComparison: Bool {
    comparison?.files.isEmpty == true && !isLoading && !showAllFiles
  }

  static func short(_ revision: String) -> String { String(revision.prefix(7)) }

  private func endpointTitle(_ endpoint: GitReviewEndpoint) -> String {
    switch endpoint.kind {
    case .commit: Self.short(endpoint.revision ?? endpoint.label)
    case .index: "index"
    case .workingTree: "working tree"
    case .empty: "empty tree"
    }
  }

  /// Unchanged files use the new side without replacing the remembered display preference.
  /// Split shows as Unified while reading is narrow, unless the human chose Split.
  var effectiveDisplayMode: String {
    if let markdownPreviewSide { return markdownPreviewSide.rawValue }
    if let revealedFileMode { return revealedFileMode }
    if selectedFile?.status == "=" { return "new" }
    if mode == "split", !modeExplicit, narrowReading { return "unified" }
    return mode
  }

  /// Split or Unified as displayed; full-file modes report nil.
  var diffStyle: String? {
    ["split", "unified"].contains(effectiveDisplayMode) ? effectiveDisplayMode : nil
  }

  /// Inspect the actual path and bytes of each side (they can differ across a rename).
  /// An empty blob is present; a missing, binary, or deferred blob is not. Last is the default:
  /// new when available, otherwise old.
  var markdownPreviewSides: [ReviewMarkdownSide] {
    guard let file = selectedFile, file.status != "=", let content, content.notice == nil else {
      return []
    }
    func eligible(_ path: String, mode: String?, text: String?) -> Bool {
      text != nil && mode != "120000" && mode != "160000"
        && ["md", "markdown", "mdown", "mkd", "mkdn"].contains(
          (path as NSString).pathExtension.lowercased())
    }
    var sides: [ReviewMarkdownSide] = []
    if eligible(file.oldPath ?? file.path, mode: file.oldMode, text: content.oldContent) {
      sides.append(.old)
    }
    if eligible(file.path, mode: file.newMode, text: content.newContent) { sides.append(.new) }
    return sides
  }

  func setMarkdownPreview(_ side: ReviewMarkdownSide?) {
    guard side != markdownPreviewSide else { return }
    if let side {
      guard canChangeDisplayMode, markdownPreviewSides.contains(side) else { return }
      if composingNoteID != nil {
        afterFinishingComposer { self.setMarkdownPreview(side) }
        return
      }
      showingFind = false
    }
    markdownPreviewSide = side
    displayModeChanged()
  }

  /// An explicit display choice; it is remembered and no longer follows the reading width.
  func chooseDisplayMode(_ next: String) {
    guard canChangeDisplayMode, ["split", "unified", "old", "new"].contains(next) else { return }
    if composingNoteID != nil {
      afterFinishingComposer { self.chooseDisplayMode(next) }
      return
    }
    let changed = next != effectiveDisplayMode
    markdownPreviewSide = nil
    revealedFileMode = nil
    modeExplicit = true
    if next == "split" || next == "unified" { lastDiffMode = next }
    if mode == next {
      save()
      if changed { displayModeChanged() }
    } else {
      mode = next
    }
  }

  func setIgnoreWhitespace(_ ignore: Bool) {
    guard ignore != ignoreWhitespace else { return }
    if composingNoteID != nil {
      afterFinishingComposer { self.setIgnoreWhitespace(ignore) }
      return
    }
    ignoreWhitespace = ignore
    lineCounts = nil
    save()
    displayModeChanged()
  }

  func setNarrowReading(_ narrow: Bool) {
    guard narrow != narrowReading else { return }
    let previous = effectiveDisplayMode
    narrowReading = narrow
    if effectiveDisplayMode != previous { displayModeChanged() }
  }

  private func displayModeChanged() {
    invalidateSearch()
    selectedRange = nil
    render()
  }

  /// The selected file's Git status as a word, with rename and mode details when present.
  var fileStatusTitle: String? {
    guard let selectedFile else { return nil }
    if selectedFile.isUntracked { return "Untracked" }
    return switch selectedFile.status {
    case "A": "Added"
    case "D": "Deleted"
    case "M": "Modified"
    case "R": "Renamed"
    case "C": "Copied"
    case "T": "Type changed"
    case "U": "Unmerged"
    case "=": "Unchanged"
    default: nil
    }
  }

  var canChangeDisplayMode: Bool {
    location != nil && content?.notice == nil && selectedFile?.status != "="
      && !isLoading && !isLoadingFile
  }

  var canNavigateChanges: Bool {
    canChangeDisplayMode && ["split", "unified"].contains(effectiveDisplayMode)
      && location?.oldDigest != location?.newDigest
      && !(ignoreWhitespace && lineCounts == ReviewLineCounts())
  }

  /// A new query can be searched before its first result, but a known empty result cannot advance.
  var canFind: Bool {
    ready && location != nil && content?.notice == nil && !isLoading && !isLoadingFile
      && markdownPreviewSide == nil && !findQuery.isEmpty && searchMatchCount != 0
  }

  var annotationActionTitle: String {
    selectedRange == nil ? "Comment on file" : "Comment on selected lines"
  }

  var canAnnotate: Bool {
    markdownPreviewSide == nil && canStartNoteAction && annotationLoadError == nil
      && location != nil && content?.notice == nil && !isLoading && !isLoadingFile
  }

  /// Hydration is not a human edit. The ledger owns annotations even when preferences cannot load/save.
  func loadAnnotations(using load: ([ReviewNote]?) throws -> [ReviewNote]) throws {
    do {
      let loaded = try load(legacyNotes)
      installingAnnotations = true
      notes = loaded
      installingAnnotations = false
      legacyNotes = []
      annotationLoadError = nil
      save()
    } catch {
      annotationLoadError = error.localizedDescription
      throw error
    }
  }

  func retryAnnotationLoad(using load: ([ReviewNote]?) throws -> [ReviewNote]) throws {
    if legacyNotes == nil {
      // Failure leaves the original preferences file untouched and every ledger draft retained.
      if let metadata = try? store.load(root: repository.root.path) {
        legacyNotes = metadata.notes
        canPersist = true
      }
    }
    try loadAnnotations(using: load)
  }

  func lineCount(side: String) -> Int {
    ReviewLineCounts.lines(in: side == "deletions" ? content?.oldContent : content?.newContent)
  }

  var rangeValidationError: String? {
    guard canAnnotate, location?.id == rangeLocationID else {
      return "The selected file or comparison changed. Cancel and choose a range again."
    }
    let count = lineCount(side: rangeSide)
    guard ["additions", "deletions"].contains(rangeSide), count > 0 else {
      return "The selected side has no lines to annotate."
    }
    guard let start = Int(rangeStart), let end = Int(rangeEnd), start > 0, end >= start else {
      return "Enter positive line numbers with the end at or after the start."
    }
    guard end <= count else {
      return "The selected side has \(count) lines."
    }
    return nil
  }

  var changeDetails: String? {
    guard let selectedFile else { return nil }
    var details: [String] = []
    if let oldPath = selectedFile.oldPath { details.append("\(oldPath) → \(selectedFile.path)") }
    if let oldMode = selectedFile.oldMode, let newMode = selectedFile.newMode, oldMode != newMode {
      details.append("Mode \(oldMode) → \(newMode)")
    }
    return details.isEmpty ? nil : details.joined(separator: " · ")
  }

  /// Refresh once without reporting interaction. Named/human choices omit endpoints to clear pins.
  func applyComparison(_ selection: GitReviewSelection, endpoints: GitReviewEndpoints? = nil) {
    prepareAndApply(selection, endpoints: endpoints)
  }

  /// One click shows a view; the old view stays if preparation fails. Choosing Commits while it is
  /// shown returns to the newest commit, as does a pick made before HEAD moved.
  func showView(_ view: ReviewComparisonView) {
    var next = preference
    switch view {
    case .pi:
      guard let agentComparison else { return }
      next.view = .pi
      next.agentUnseen = false
      prepareAndApply(
        agentComparison.selection, endpoints: agentComparison.endpoints, preference: next)
      return
    case .commits:
      guard canShowCommits else { return }
      if comparisonView == .commits { next.commits = nil }
    case .base:
      guard canShowBase else { return }
      guard next.base != nil else {
        showingBaseChooser = true
        return
      }
    case .uncommitted:
      break
    case .other:
      return
    }
    next.view = view
    guard let selection = next.selection(for: view) else { return }
    prepareAndApply(selection, endpoints: nil, preference: next, choosingBase: view == .base)
  }

  func showCommits(_ pick: ReviewCommitPick?) {
    var next = preference
    next.view = .commits
    next.commits = pick
    prepareAndApply(
      next.selection(for: .commits)!, endpoints: nil, preference: next, pickingCommits: pick != nil)
  }

  /// The commit list shows one commit, or the contiguous range spanning the selected commits.
  func selectCommits(_ revisions: Set<String>, in candidates: [GitReviewCommit]? = nil) {
    let rows = candidates ?? history
    let chosen = rows.filter { revisions.contains($0.revision) }
    guard chosen.count == revisions.count, let newest = chosen.first?.revision,
      let oldest = chosen.last?.revision
    else { return }
    guard let head = history.first?.revision else {
      // A pinned diff can have commits even when the checkout has no HEAD to follow.
      var next = preference
      next.view = .other
      prepareAndApply(
        GitReviewSelection(
          scope: .custom, base: oldest + "^", target: newest,
          includeUntracked: false), endpoints: nil, preference: next)
      return
    }
    let pick = ReviewCommitPick(oldest: oldest, newest: newest, head: head)
    guard comparisonView != .commits || pick != preference.commits else { return }
    showCommits(pick)
  }

  /// The commit-list selection that matches the shown commit or range.
  func selectedCommitIDs(in rows: [GitReviewCommit]) -> Set<String> {
    guard comparisonView == .commits, let target = comparison?.newEndpoint.revision else {
      return []
    }
    guard let pick = preference.commits, pick.isRange else {
      return rows.contains(where: { $0.revision == target }) ? [target] : []
    }
    guard let newest = rows.firstIndex(where: { $0.revision == pick.newest }),
      let oldest = rows.firstIndex(where: { $0.revision == pick.oldest }), newest <= oldest
    else { return [] }
    return Set(rows[newest...oldest].map(\.revision))
  }

  func stepCommit(older: Bool) {
    guard older ? canStepOlderCommit : canStepNewerCommit, let index = commitIndex,
      let head = history.first?.revision
    else { return }
    let next = index + (older ? 1 : -1)
    showCommits(
      next == 0
        ? nil
        : ReviewCommitPick(
          oldest: history[next].revision, newest: history[next].revision, head: head))
  }

  /// A human base replaces a detected or Pi-supplied one and shows the base view.
  func chooseBase(_ ref: String) {
    let ref = ref.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !ref.isEmpty else { return }
    var next = preference
    next.view = .base
    next.base = ReviewBaseChoice(ref: ref, source: .human)
    showingBaseChooser = false
    prepareAndApply(
      next.selection(for: .base)!, endpoints: nil, preference: next, choosingBase: true)
  }

  /// Staged or unstaged changes from More; no segment is selected.
  func showOther(_ scope: GitReviewScope) {
    var next = preference
    next.view = .other
    prepareAndApply(
      GitReviewSelection(scope: scope, includeUntracked: preference.includeUntracked),
      endpoints: nil, preference: next)
  }

  var canSetIncludeUntracked: Bool {
    comparison != nil && !isLoading && noteInteractionBlocked?() != true
  }

  /// A pending choice owns its preference until it installs or fails. Only an unpinned human
  /// working-tree view needs new Git data; Pi's explicit comparison keeps its own inclusion flag.
  func setIncludeUntracked(_ include: Bool) {
    guard canSetIncludeUntracked, let comparison, include != preference.includeUntracked else {
      return
    }
    if endpoints == nil, comparisonView != .pi, comparison.newEndpoint.kind == .workingTree {
      // Editing the displayed fallback is also an explicit Uncommitted choice.
      var next = preference
      next.view = comparisonView
      var updated = comparison.selection
      updated.includeUntracked = include
      prepareAndApply(updated, endpoints: nil, preference: next)
    } else {
      do { try commitIncludeUntracked(include, for: comparison) } catch {
        self.error = error.localizedDescription
      }
    }
  }

  /// Reuse the comparison transaction without preparing or installing a different view.
  private func commitIncludeUntracked(_ include: Bool, for comparison: GitReviewComparison) throws {
    guard let onComparisonPrepared else {
      throw GitReviewError(message: "Could not save the preference: review ledger unavailable.")
    }
    let displayed = AgentReviewResolvedComparison(
      selection: comparison.selection, oldEndpoint: endpoints?.old ?? comparison.oldEndpoint,
      newEndpoint: endpoints?.new ?? comparison.newEndpoint)
    var next = preference
    next.includeUntracked = include
    try onComparisonPrepared(displayed, endpoints != nil, next)
    preference = next
    error = nil
  }

  func loadMoreHistory() {
    historyLimit += 200
    let repository = repository
    let limit = historyLimit
    Task {
      let history = await Task.detached(priority: .userInitiated) {
        (try? repository.history(limit: limit)) ?? []
      }.value
      if history.first == self.history.first, history.count > self.history.count {
        self.history = history
      }
    }
  }

  /// Pi's newest comparison. It replaces the displayed comparison only while Pi is followed;
  /// the ledger's preference marks it unseen otherwise.
  func receiveAgentComparison(
    _ resolved: AgentReviewResolvedComparison, prepared: RepositoryReviewPreparedState?,
    preference committed: ReviewComparisonPreference?
  ) {
    agentComparison = resolved
    var next = committed ?? preference
    if let current = preference.base, committed?.base == nil { next.base = current }
    preference = next
    guard next.view == .pi, let prepared else { return }
    applyPreparedComparison(prepared, selection: resolved.selection, endpoints: resolved.endpoints)
  }

  func applyComparisonDraft() {
    guard showingComparisonEditor, !isLoading, noteInteractionBlocked?() != true else { return }
    comparisonEditorError = nil
    let pins = canKeepComparisonDraftPins && comparisonDraftKeepsPins ? endpoints : nil
    if pins != nil, comparisonDraft.scope.hasWorkingTree, let comparison,
      comparisonDraft.includeUntracked != preference.includeUntracked
    {
      do {
        try commitIncludeUntracked(comparisonDraft.includeUntracked, for: comparison)
        showingComparisonEditor = false
      } catch { comparisonEditorError = error.localizedDescription }
      return
    }
    var next = preference
    if pins == nil {
      // Revisions that match a fixed view select its segment; anything else shows as Other.
      let inferred = ReviewComparisonPreference.inferred(from: comparisonDraft, agent: false)
      next.view = inferred.view
      if next.view == .base { next.base = inferred.base }
      if next.view == .commits { next.commits = nil }
    }
    isApplyingComparison = true
    prepareAndApply(pins == nil ? comparisonDraft : selection, endpoints: pins, preference: next)
  }

  func cancelComparisonEditor() {
    showingComparisonEditor = false
  }

  private func cancelComparisonPreparation() {
    preparationGeneration += 1
    preparationTask?.cancel()
    preparationTask = nil
    isApplyingComparison = false
    isLoading = false
    renderTree()
  }

  /// Performs all fallible comparison preparation without changing a rendered model.
  nonisolated static func prepareComparison(
    repository: GitReviewRepository, selection: GitReviewSelection,
    endpoints: GitReviewEndpoints? = nil, base: String? = nil, historyLimit: Int = 200,
    fingerprint: Bool = false, inventory: UntrackedPathInventory? = nil,
    observation: ReviewChangeObservation? = nil, reusingHistory: [GitReviewCommit] = []
  ) throws -> RepositoryReviewPreparedState {
    let discovered = try GitReviewRepository.discover(at: repository.root)
    guard equalUTF8(discovered.root.path, repository.root.path) else {
      throw GitReviewError(
        message:
          "Checkout unavailable: the saved path is no longer a repository root. It was not reassociated."
      )
    }
    // Read before preparation, so changes made during it are noticed next time.
    let paths =
      try observation?.untracked
      ?? repository.untrackedPaths(
        for: selection, endpoints: endpoints, inventory: inventory)
    let changeFingerprint =
      observation?.fingerprint
      ?? (fingerprint
        ? try? repository.changeFingerprint(for: selection, endpoints: endpoints, untracked: paths)
        : nil)
    let preparation = try repository.prepare(selection, endpoints: endpoints, untracked: paths)
    let comparison = preparation.comparison
    // Bar metadata only: a remembered base is never silently replaced by detection.
    let effectiveBase = base ?? repository.detectBase()
    return RepositoryReviewPreparedState(
      preparation: preparation,
      paths: try repository.trackedPaths(at: comparison.newEndpoint, alongside: comparison.files),
      history: (try? repository.history(limit: historyLimit, reusing: reusingHistory)) ?? [],
      base: effectiveBase,
      mergeBase: endpoints == nil && selection.scope == .branchAndLocal && selection.sinceDivergence
        && effectiveBase == selection.base
        ? comparison.oldEndpoint.revision : effectiveBase.flatMap { repository.mergeBase($0) },
      branch: repository.currentBranch(), fingerprint: changeFingerprint)
  }

  /// Install a result prepared for this repository and the same selection/endpoints. The caller
  /// can recheck its gates and persist acceptance immediately before this call, without suspending.
  /// This does not prepare again or report human interaction.
  func applyPreparedComparison(
    _ prepared: RepositoryReviewPreparedState, selection: GitReviewSelection,
    endpoints: GitReviewEndpoints? = nil, preference next: ReviewComparisonPreference? = nil,
    selecting verified: PreparedReviewFile? = nil
  ) {
    // Human actions capture first; automatic and Pi installs recheck their editing gate.
    guard composingNoteID == nil else {
      error = "Finish the open note before changing comparisons."
      return
    }
    preparationGeneration += 1
    preparationTask?.cancel()
    preparationTask = nil
    generation += 1
    fileGeneration += 1
    fileTask?.cancel()
    fileTask = nil
    warmTask?.cancel()
    renderTask?.cancel()
    let initialComparison = comparison == nil
    let previousLocation = location
    let previousRange = selectedRange
    self.selection = selection
    self.endpoints = endpoints
    comparison = prepared.preparation.comparison
    paths = prepared.paths
    if prepared.history.count >= history.count || prepared.history.first != history.first {
      history = prepared.history
    }
    historyBase = prepared.base
    mergeBase = prepared.mergeBase
    branchName = prepared.branch
    comparisonReadAt = Date()
    appliedFingerprint = prepared.fingerprint
    if let next { preference = next }
    if preference.base == nil, let detected = prepared.base {
      preference.base = ReviewBaseChoice(ref: detected, source: .detected)
    }
    displayedFile = nil
    cachedFiles = prepared.preparation.preloaded
    cachedBytes = cachedFiles.values.reduce(0) { $0 + $1.content.byteCount }
    patchID = prepared.preparation.patchID
    if isApplyingComparison {
      isApplyingComparison = false
      showingComparisonEditor = false
    }
    error = nil
    isLoading = false
    isLoadingFile = false
    selectedRange = nil
    invalidateSearch()
    // beginComparison invalidates the previous WebKit cache and worker queue only on installation.
    beginComparison()
    classifyNotes()
    if verified?.location.file.status == "=" { showAllFiles = true }
    let available = Set(visibleFiles.map(\.path))
    func stillAvailable(_ path: String) -> Bool {
      guard let index = available.firstIndex(of: path) else { return false }
      return equalUTF8(available[index], path)
    }
    let target =
      verified?.location.file.path ?? selectedPath.flatMap { stillAvailable($0) ? $0 : nil }
      ?? visibleFiles.first?.path
    let retainedIndex = navigation.prefix(navigationIndex + 1).filter(stillAvailable).count - 1
    navigation = navigation.filter(stillAvailable)
    navigationIndex = retainedIndex
    if let target {
      // Reading the same file again keeps its place, also when its content changed.
      keepScrollPath = equalUTF8(target, previousLocation?.file.path) ? target : nil
      let recordHistory =
        !navigation.indices.contains(navigationIndex)
        || !equalUTF8(navigation[navigationIndex], target)
      selectFile(
        target, recordHistory: recordHistory, revealInTree: initialComparison || verified != nil,
        verified: verified)
      if location != nil, location == previousLocation { selectedRange = previousRange }
    } else {
      selectedPath = nil
      selectedFile = nil
      markdownPreviewSide = nil
      updateNavigation()
      renderTree()
      render()
      save()
    }
    startWarming()
    onComparisonInstalled?()
  }

  func recordInteraction() {
    onInteraction?()
  }

  /// Native mouse-up and window resignation also end gestures when WebKit misses their end.
  func cancelSelectionGesture() { isSelecting = false }

  func refresh() {
    pathInventory.invalidate()
    reusableHistory = nil
    var updated = selection
    let updateBase = preference.view == .base && endpoints == nil
    if updateBase, let base = preference.base { updated.base = base.ref }
    prepareAndApply(updated, endpoints: endpoints, choosingBase: updateBase)
  }

  private func prepareAndApply(
    _ selection: GitReviewSelection, endpoints: GitReviewEndpoints?,
    preference next: ReviewComparisonPreference? = nil, automatic: Bool = false,
    choosingBase: Bool = false, pickingCommits: Bool = false,
    observation: ReviewChangeObservation? = nil
  ) {
    if automatic && deferAutoRefreshIfHeld() { return }
    preparationGeneration += 1
    preparationTask?.cancel()
    let request = preparationGeneration
    let repository = repository
    let next = next ?? preference
    let base = next.view == .base ? selection.base : next.base?.ref
    let limit = historyLimit
    let fingerprint = autoRefreshEnabled && next.view != .commits
    let inventory = watchedInventory
    let event = checkoutEvent
    let history = reusableHistory.flatMap { $0.limit == limit ? $0.rows : nil } ?? []
    showNoteTask?.cancel()
    isLoading = true
    error = nil
    renderTree()
    let work = Task.detached(priority: .userInitiated) {
      var choice = next
      var selected = selection
      if choice.view == .commits, endpoints == nil, var pick = choice.commits,
        let head = repository.headRevision(), head != pick.head
      {
        if pickingCommits {
          // A fresh click names exact rows. Follow HEAD movement only after this pick.
          pick.head = head
          choice.commits = pick
        } else {
          choice.commits = nil
          selected = choice.selection(for: .commits)!
        }
      }
      let prepared = try Self.prepareComparison(
        repository: repository, selection: selected, endpoints: endpoints, base: base,
        historyLimit: limit, fingerprint: fingerprint, inventory: inventory,
        observation: observation,
        reusingHistory: history)
      return (prepared, choice)
    }
    preparationTask = work
    Task {
      let read = await work.result
      guard request == preparationGeneration else { return }
      if automatic && deferAutoRefreshIfHeld() {
        preparationTask = nil
        isLoading = false
        renderTree()
        return
      }
      do {
        let (result, choice) = try read.get()
        // Invalid or canceled Git choices leave the current editor untouched. For an explicit
        // choice, capture only after preparation succeeds, before committing that choice.
        if !automatic, composingNoteID != nil, noteInteractionBlocked?() != true {
          try await finishLiveComposer()
          guard request == preparationGeneration else { return }
        }
        guard noteInteractionBlocked?() != true else {
          cancelComparisonPreparation()
          return
        }
        try installPreparedChoice(result, endpoints: endpoints, preference: choice)
        if inventory != nil, event == checkoutEvent { reusableHistory = (limit, result.history) }
      } catch {
        guard request == preparationGeneration else { return }
        preparationTask = nil
        if isApplyingComparison {
          comparisonEditorError = error.localizedDescription
          isApplyingComparison = false
        } else {
          self.error = error.localizedDescription
          if choosingBase, case .failure = read {
            showingBaseChooser = true
            baseDraft = selection.base
          }
        }
        isLoading = false
        renderTree()
      }
    }
  }

  /// Both a comparison choice and Show in a note's original comparison commit only after all
  /// reads and checks have succeeded. Neither changes the current selection on failure.
  private func installPreparedChoice(
    _ result: RepositoryReviewPreparedState, endpoints: GitReviewEndpoints?,
    preference next: ReviewComparisonPreference,
    selecting verified: PreparedReviewFile? = nil
  ) throws {
    guard composingNoteID == nil else {
      throw GitReviewError(message: "Finish the open note before changing comparisons.")
    }
    let comparison = result.preparation.comparison
    var committed = next
    // More, Compare Revisions, and restoration all commit the inclusion actually prepared for
    // a human working-tree view. A pinned comparison has its own independent selection.
    if endpoints == nil, comparison.newEndpoint.kind == .workingTree {
      committed.includeUntracked = comparison.selection.includeUntracked
    }
    if committed.base == nil, let detected = result.base {
      committed.base = ReviewBaseChoice(ref: detected, source: .detected)
    }
    try onComparisonPrepared?(
      AgentReviewResolvedComparison(comparison), endpoints != nil, committed)
    applyPreparedComparison(
      result, selection: comparison.selection, endpoints: endpoints, preference: committed,
      selecting: verified)
  }

  func selectFile(
    _ path: String, recordHistory: Bool = true, revealInTree: Bool = true,
    verified: PreparedReviewFile? = nil
  ) {
    guard let comparison, verified == nil || equalUTF8(verified?.location.file.path, path) else {
      return
    }
    let file: GitReviewFile
    if let changed = comparison.files.first(where: { equalUTF8($0.path, path) }) {
      file = changed
    } else if paths.contains(where: { equalUTF8($0, path) }) {
      file = GitReviewFile(path: path, oldPath: nil, status: "=")
    } else {
      return
    }
    if composingNoteID != nil {
      afterFinishingComposer {
        self.selectFile(
          path, recordHistory: recordHistory, revealInTree: revealInTree,
          verified: verified)
      }
      return
    }
    showNoteTask?.cancel()
    revealNoteID = nil
    revealedFileMode = nil
    fileGeneration += 1
    fileTask?.cancel()
    fileTask = nil
    confirmedLargeFile = false
    if !equalUTF8(path, selectedPath) { markdownPreviewSide = nil }
    selectedPath = path
    invalidateSearch()
    selectedFile = file
    selectedRange = nil
    displayedFile = nil
    lineCounts = nil
    let loaded = verified ?? loadedFile(at: path)
    isLoadingFile = loaded == nil
    renderTree(revealSelection: revealInTree)
    if recordHistory, !equalUTF8(navigation.last, path) || navigationIndex != navigation.count - 1 {
      navigation = Array(navigation.prefix(navigationIndex + 1)) + [path]
      navigationIndex = navigation.count - 1
    } else if navigation.isEmpty {
      navigation = [path]
      navigationIndex = 0
    }
    updateNavigation()
    save()
    if let loaded {
      showContent(loaded)
      return
    }
    if comparison.patchOmitted, file.status != "U" {
      showContent(
        PreparedReviewFile(
          file: file,
          content: GitReviewFileContent(
            oldContent: nil,
            newContent: nil,
            notice: "Comparison exceeds the 64 MiB patch limit. Load this file separately.",
            loadOnRequest: true), comparison: comparison))
      return
    }
    loadSelectedFile(file, in: comparison)
  }

  private func loadAnyway(id: String, request: Int) {
    guard request == fileGeneration, id == location?.id, !isLoading, !isLoadingFile,
      !confirmedLargeFile, let file = selectedFile, let comparison, let content,
      content.loadOnRequest == true || content.notice == nil
    else { return }
    if composingNoteID != nil {
      afterFinishingComposer { self.loadAnyway(id: id, request: request) }
      return
    }
    recordInteraction()
    confirmedLargeFile = true
    if content.loadOnRequest == true { loadSelectedFile(file, in: comparison) } else { render() }
  }

  private func loadSelectedFile(_ file: GitReviewFile, in comparison: GitReviewComparison) {
    let request = fileGeneration
    let allowLarge = confirmedLargeFile
    isLoadingFile = true
    render()
    let repository = repository
    let work = Task.detached {
      (try? repository.prepareFile(file, in: comparison, allowLargeFile: allowLarge))
        ?? PreparedReviewFile(
          file: file,
          content: GitReviewFileContent(
            oldContent: nil, newContent: nil, notice: "Cannot load this file."),
          comparison: comparison)
    }
    fileTask = work
    Task {
      let prepared = await work.value
      guard request == fileGeneration else { return }
      fileTask = nil
      showContent(prepared)
    }
  }

  /// The selected file remains available even when it didn't fit in the comparison cache.
  private func loadedFile(at path: String) -> PreparedReviewFile? {
    if let displayedFile, equalUTF8(displayedFile.location.file.path, path) { return displayedFile }
    guard let cached = cachedFiles[path], equalUTF8(cached.location.file.path, path) else {
      return nil
    }
    return cached
  }

  private func showContent(_ prepared: PreparedReviewFile) {
    let path = prepared.location.file.path
    displayedFile = prepared
    if let markdownPreviewSide, !markdownPreviewSides.contains(markdownPreviewSide) {
      self.markdownPreviewSide = markdownPreviewSides.last
    }
    isLoadingFile = false
    if cachedFiles[path]?.location != prepared.location {
      cachedBytes -= cachedFiles.removeValue(forKey: path)?.content.byteCount ?? 0
      let bytes = prepared.content.byteCount
      if !confirmedLargeFile && cachedBytes + bytes <= GitReviewRepository.preloadByteLimit {
        cachedFiles[path] = prepared
        cachedBytes += bytes
      }
      if noteFiles.values.contains(where: { equalUTF8($0.path, path) }) { classifyNotes() }
    }
    renderTree()
    render()
  }

  func selectTreeFile(_ path: String, generation requestedGeneration: Int) {
    guard !isLoading, requestedGeneration == generation,
      visibleFiles.contains(where: { equalUTF8($0.path, path) }), !equalUTF8(path, selectedPath)
    else { return }
    selectFile(path)
  }

  func navigate(backwards: Bool) {
    if composingNoteID != nil {
      afterFinishingComposer { self.navigate(backwards: backwards) }
      return
    }
    let next = navigationIndex + (backwards ? -1 : 1)
    guard navigation.indices.contains(next) else { return }
    navigationIndex = next
    selectFile(navigation[next], recordHistory: false)
  }

  private func updateNavigation() {
    canGoBack = navigationIndex > 0
    canGoForward = navigationIndex >= 0 && navigationIndex < navigation.count - 1
  }

  /// Notes shown or outdated in this comparison, counted on their file's tree row.
  private var noteCounts: [String: Int] {
    var counts: [String: Int] = [:]
    for note in notes where (noteStates[note.id] ?? .elsewhere) != .elsewhere {
      if let file = noteFiles[note.id] { counts[file.path, default: 0] += 1 }
    }
    return counts
  }

  /// The selected file's notes: those whose anchored content is shown here, at their lines, and
  /// outdated ones above the diff with their original lines.
  private func renderedNotes(consumeReveal: Bool = false) -> [ReviewRenderNote] {
    guard let location, let selectedFile else { return [] }
    let reveal = revealNoteID
    if consumeReveal { revealNoteID = nil }
    var rendered = notes.filter { $0.shows(in: location) }.map {
      ReviewRenderNote(
        $0, reveal: $0.id == reveal,
        editorGeneration: $0.id == composingNoteID ? composerGeneration : nil)
    }
    for note in notes
    where noteStates[note.id] == .outdated && !note.shows(in: location)
      && equalUTF8(note.path, location.path(side: note.side))
      && equalUTF8(noteFiles[note.id]?.path, selectedFile.path)
    {
      rendered.append(
        ReviewRenderNote(
          note, outdated: true, reveal: note.id == reveal,
          editorGeneration: note.id == composingNoteID ? composerGeneration : nil))
    }
    return rendered
  }

  /// Invalidate previous claims immediately. For files outside the preload budget or unchanged
  /// context, read just the files that have notes, not the entire tracked tree.
  private func classifyNotes(previous: [ReviewNote]? = nil) {
    classificationTask?.cancel()
    // Outdated describes the original mutable side, independent of the displayed comparison.
    // Keep that warning for the same anchor until a fresh read supersedes it.
    let outdated = Set(
      (previous ?? notes).compactMap {
        noteStates[$0.id] == .outdated ? $0.anchorKey : nil
      })
    var files: [String: GitReviewFile] = [:]
    var states: [String: ReviewNoteState] = [:]
    var unresolved: [(note: ReviewNote, unreadFile: GitReviewFile?)] = []
    for note in notes {
      let file = comparison.flatMap { note.file(in: $0, trackedPaths: paths) }
      files[note.id] = file
      let location = file.flatMap { loadedFile(at: $0.path)?.location }
      if let location, note.shows(in: location) {
        states[note.id] = .shown
      } else {
        states[note.id] = outdated.contains(note.anchorKey) ? .outdated : .elsewhere
        if (file != nil && location == nil) || note.mutableAnchorDigest != nil {
          unresolved.append((note, location == nil ? file : nil))
        }
      }
    }
    let pathsChanged = files != noteFiles
    noteFiles = files
    publishNoteStates(states, pathsChanged: pathsChanged)
    guard let comparison, !unresolved.isEmpty else { return }
    let repository = repository
    classificationTask = Task(priority: .utility) { [weak self] in
      let resolved = await Self.classify(
        unresolved, comparison: comparison, repository: repository, states: states)
      guard !Task.isCancelled else { return }
      self?.publishNoteStates(resolved)
    }
  }

  private func publishNoteStates(_ states: [String: ReviewNoteState], pathsChanged: Bool = false) {
    guard noteStates != states || pathsChanged else { return }
    noteStates = states
    renderTree()
    render()
  }

  @concurrent private static func classify(
    _ unresolved: [(note: ReviewNote, unreadFile: GitReviewFile?)], comparison: GitReviewComparison,
    repository: GitReviewRepository, states: [String: ReviewNoteState]
  ) async -> [String: ReviewNoteState] {
    var states = states
    var locations: [String: ReviewLocation] = [:]
    var current: [Data: Result<String?, Error>] = [:]
    for (note, unreadFile) in unresolved {
      guard !Task.isCancelled else { break }
      if let file = unreadFile {
        if locations[file.path] == nil {
          locations[file.path] = try? repository.prepareFile(file, in: comparison).location
        }
        if let location = locations[file.path], note.shows(in: location) {
          states[note.id] = .shown
          continue
        }
      }
      if let anchored = note.mutableAnchorDigest {
        let anchor = note.location.endpoint(side: note.side)
        let key = Data("\(anchor.kind.rawValue):\(note.path)".utf8)
        if current[key] == nil {
          current[key] = Result {
            ReviewLocation.digest(try repository.readFile(path: note.path, at: anchor))
          }
        }
        switch current[key] {
        case .success(let digest): states[note.id] = digest == anchored ? .elsewhere : .outdated
        case .failure(let error as GitReviewError) where error.canLoadLargeFile:
          // Waiting for permission is not new evidence about the anchored bytes.
          break
        default: states[note.id] = .outdated
        }
      }
    }
    return states
  }

  private struct NoteDestination: Sendable {
    let file: PreparedReviewFile
    var comparison: RepositoryReviewPreparedState?
  }

  /// Read and verify before changing the displayed file, comparison preference or workspace tab.
  /// Use the verified bytes for the render: the index or working tree can change between reads.
  func showNote(
    _ id: String, allowed: @escaping () -> Bool = { true }, completion: ((String?) -> Void)? = nil
  ) {
    showNoteTask?.cancel()
    guard let note = notes.first(where: { $0.id == id }), allowed() else { return }
    if composingNoteID != nil {
      afterFinishingComposer(reporting: completion) {
        self.showNote(id, allowed: allowed, completion: completion)
      }
      return
    }
    guard let comparison, !isLoading else {
      reportNoteFailure("Cannot show the note until the comparison is ready.", completion)
      return
    }
    recordInteraction()
    noteNavigationID = id
    let file = noteFiles[id]
    let loaded = file.flatMap { loadedFile(at: $0.path) }
    if let loaded, note.shows(in: loaded.location) {
      showVerified(note, at: NoteDestination(file: loaded), completion: completion)
      return
    }
    let repository = repository
    let base = preference.base?.ref
    let limit = historyLimit
    let fingerprint = autoRefreshEnabled
    let request = preparationGeneration
    let fileRequest = fileGeneration
    showNoteTask = Task { [weak self] in
      let result = await Self.resolveNote(
        note, unreadFile: loaded == nil ? file : nil, comparison: comparison,
        repository: repository, base: base, limit: limit, fingerprint: fingerprint)
      guard let self, !Task.isCancelled, request == preparationGeneration,
        fileRequest == fileGeneration, allowed(),
        notes.contains(where: { $0.anchorKey == note.anchorKey })
      else { return }
      switch result {
      case .success(let destination):
        showVerified(note, at: destination, completion: completion)
      case .failure(let error):
        // An uncached file may have changed since classification.
        classifyNotes()
        reportNoteFailure(error.localizedDescription, completion)
      }
    }
  }

  private func reportNoteFailure(_ message: String, _ completion: ((String?) -> Void)?) {
    if let completion { completion(message) } else { error = message }
  }

  private func showVerified(
    _ note: ReviewNote, at destination: NoteDestination, completion: ((String?) -> Void)?
  ) {
    if let prepared = destination.comparison {
      var next = preference
      next.view = .other
      do {
        try installPreparedChoice(
          prepared, endpoints: note.location.originalComparison.endpoints, preference: next,
          selecting: destination.file)
      } catch {
        reportNoteFailure(error.localizedDescription, completion)
        return
      }
    } else {
      let file = destination.file.location.file
      if file.status == "=" && !showAllFiles { showAllFiles = true }
      if !equalUTF8(file.path, selectedPath) || location.map(note.shows(in:)) != true {
        selectFile(file.path, verified: destination.file)
      }
    }
    guard let location, note.shows(in: location) else {
      reportNoteFailure("The note's anchor in \(note.path) is unavailable.", completion)
      return
    }
    setMarkdownPreview(nil)
    if note.start > 0 { revealLineSide(note.side) }
    error = nil
    revealNoteID = note.id
    renderTree(revealSelection: true)
    render()
    completion?(nil)
  }

  /// A line anchor must be on screen in full-file mode. Do not change the stored preference.
  private func revealLineSide(_ side: String) {
    let needed = side == "deletions" ? "old" : "new"
    // A whitespace-only diff has no rows. Reveal its line notes against the exact source side.
    guard
      diffStyle == nil
        || (ignoreWhitespace && (lineCounts == nil || lineCounts == ReviewLineCounts())),
      effectiveDisplayMode != needed
    else { return }
    revealedFileMode = needed
    invalidateSearch()
    selectedRange = nil
  }

  @concurrent private static func resolveNote(
    _ note: ReviewNote, unreadFile: GitReviewFile?, comparison: GitReviewComparison,
    repository: GitReviewRepository, base: String?, limit: Int, fingerprint: Bool
  ) async -> Result<NoteDestination, Error> {
    Result {
      if let unreadFile, let prepared = try? repository.prepareFile(unreadFile, in: comparison),
        note.shows(in: prepared.location)
      {
        return NoteDestination(file: prepared)
      }

      try Task.checkCancellation()
      if let digest = note.mutableAnchorDigest {
        let side = note.location.endpoint(side: note.side)
        let text: String?
        do { text = try repository.readFile(path: note.path, at: side) } catch let error
          as GitReviewError where error.canLoadLargeFile
        {
          throw GitReviewError(
            message: "Select \(note.path) and click Load Anyway to verify this note.")
        } catch { text = nil }
        if ReviewLocation.digest(text) != digest {
          throw GitReviewError(
            message:
              "Outdated: \(note.path) changed or is no longer available. The note keeps its original anchor."
          )
        }
      }
      let original = note.location.originalComparison
      let prepared: RepositoryReviewPreparedState
      do {
        prepared = try prepareComparison(
          repository: repository, selection: original.selection, endpoints: original.endpoints,
          base: base, historyLimit: limit, fingerprint: fingerprint)
      } catch {
        throw GitReviewError(
          message: "Original comparison for \(note.path) unavailable: \(error.localizedDescription)"
        )
      }
      let pinned = prepared.preparation.comparison
      if let file = note.file(in: pinned, trackedPaths: prepared.paths) {
        let anchored =
          try prepared.preparation.preloaded[file.path] ?? repository.prepareFile(file, in: pinned)
        if anchored.content.loadOnRequest == true {
          throw GitReviewError(
            message:
              "Select \(note.path) in the original comparison and click Load Anyway to verify this note."
          )
        }
        if note.shows(in: anchored.location) {
          return NoteDestination(file: anchored, comparison: prepared)
        }
      }
      throw GitReviewError(
        message:
          "The original anchor in \(note.path) is unavailable. The note and current view are unchanged."
      )
    }
  }

  /// Notes in this comparison, in file and line order.
  var notesInView: [ReviewNote] {
    notes.filter { (noteStates[$0.id] ?? .elsewhere) != .elsewhere }
      .compactMap { note in noteFiles[note.id].map { (note, $0.path) } }
      .sorted { ($0.1, $0.0.start, $0.0.side) < ($1.1, $1.0.start, $1.0.side) }
      .map(\.0)
  }

  var canNavigateNotes: Bool { !notesInView.isEmpty && !isLoading }

  /// Steps through the notes in this comparison, across files.
  func nextNote(backwards: Bool = false) {
    let list = notesInView
    guard !list.isEmpty else { return }
    let current = noteNavigationID.flatMap { id in list.firstIndex { $0.id == id } }
    let index =
      current.map { ($0 + (backwards ? list.count - 1 : 1)) % list.count }
      ?? (backwards ? list.count - 1 : 0)
    showNote(list[index].id)
  }

  /// Opens a note shown in the selected file in the inline editor.
  func editNote(_ id: String) {
    guard notes.contains(where: { $0.id == id }), canAnnotate else { return }
    recordInteraction()
    beginComposing(id)
  }

  /// Opens the inline editor; comparison updates wait until it closes.
  func beginComposing(_ id: String) {
    guard canAnnotate, composingNoteID != id,
      let note = renderedNotes().first(where: { $0.id == id })
    else { return }
    if composingNoteID != nil {
      afterFinishingComposer { self.beginComposing(id) }
      return
    }
    showNoteTask?.cancel()
    if note.start > 0, !note.outdated { revealLineSide(note.side) }
    composerGeneration += 1
    composingNoteID = id
    recordInteraction()
    render()
  }

  /// A native echo is for the ledger and Feedback. The live textarea already has this text.
  func updateComposedText(_ id: String, _ body: String) {
    guard composingNoteID == id, body.utf8.count <= AgentReviewLimits().feedbackBytes,
      let index = notes.firstIndex(where: { $0.id == id }), !equalUTF8(notes[index].body, body)
    else { return }
    receivingEditorText = true
    notes[index].body = body
    receivingEditorText = false
  }

  private func clearComposer() {
    composingNoteID = nil
    composerSentToPage = false
    composerFocused = false
    recordInteraction()
    render()
  }

  /// Commit a frozen editor snapshot before releasing any update or navigation gate.
  func endComposing(_ id: String, captured text: String, removing: Bool = false) throws {
    guard composingNoteID == id, var note = notes.first(where: { $0.id == id }) else {
      throw GitReviewError(message: "The note changed before it could be saved.")
    }
    guard !removing || (notePhases[id] ?? .draft) == .draft else {
      throw GitReviewError(message: "Sent notes cannot be removed.")
    }
    guard removing || text.utf8.count <= AgentReviewLimits().feedbackBytes else {
      throw GitReviewError(
        message: "The note exceeds the feedback size limit. Shorten it before continuing.")
    }
    note.body = text
    let before = notes
    if removing || (note.isEmpty && (notePhases[id] ?? .draft) == .draft) {
      notes.removeAll { $0.id == id }
    } else if let index = notes.firstIndex(where: { $0.id == id }), notes[index] != note {
      notes[index] = note
    } else if noteSaveFailure != nil {
      persistNotes()
    }
    if let failure = noteSaveFailure {
      // A failed deletion must not dismantle the live editor. Keep captured edits for Retry.
      if notes.count < before.count {
        installingAnnotations = true
        notes = before.map { $0.id == id ? note : $0 }
        installingAnnotations = false
      }
      throw failure
    }
    clearComposer()
  }

  private func resumeComposer(_ id: String, generation: Int) {
    guard composingNoteID == id, composerGeneration == generation else { return }
    call(
      "window.resumeReviewNote(id, generation)", arguments: ["id": id, "generation": generation])
  }

  /// Send, navigation and close read the textarea itself, not the last debounced input message.
  func finishLiveComposer() async throws {
    guard let id = composingNoteID else { return }
    guard !capturingComposer else {
      throw GitReviewError(message: "The note is being saved. Try again.")
    }
    capturingComposer = true
    defer { capturingComposer = false }
    let generation = composerGeneration
    do {
      let text: String
      if composerSentToPage {
        let result = try await webView.callAsyncJavaScript(
          "return window.captureReviewNote(id, generation)",
          arguments: ["id": id, "generation": generation],
          in: nil, contentWorld: .page)
        guard composingNoteID == id, composerGeneration == generation, let body = result as? String
        else {
          throw GitReviewError(
            message: "Could not capture the active code note. The view was kept.")
        }
        try Task.checkCancellation()
        text = body
      } else {
        // No render for this opening reached WebKit, so it cannot have accepted input yet.
        text = notes.first { $0.id == id }?.body ?? ""
      }
      try endComposing(id, captured: text)
    } catch {
      resumeComposer(id, generation: generation)
      let failure = GitReviewError(
        message: "Could not save the code note. The editor was kept. \(error.localizedDescription)")
      self.error = failure.localizedDescription
      throw failure
    }
  }

  /// Commands remain synchronous without a live editor. While capturing one, coalesce rapid
  /// commands by accepting only the first; never navigate after a failed capture.
  private func afterFinishingComposer(
    reporting failure: ((String?) -> Void)? = nil, _ action: @escaping () -> Void
  ) {
    guard canStartNoteAction, let id = composingNoteID else { return }
    let generation = composerGeneration
    if !composerSentToPage {
      do {
        try endComposing(id, captured: notes.first { $0.id == id }?.body ?? "")
        action()
      } catch { reportNoteFailure(error.localizedDescription, failure) }
      return
    }
    Task {
      guard canStartNoteAction, composingNoteID == id, composerGeneration == generation else {
        return
      }
      do {
        try await finishLiveComposer()
        if canStartNoteAction, composingNoteID == nil, composerGeneration == generation { action() }
      } catch { reportNoteFailure(error.localizedDescription, failure) }
    }
  }

  /// Feedback confirms a specific revision. If the editor has since changed, keep the captured
  /// draft and let the human confirm that revision instead.
  func removePrivateNote(_ expected: ReviewNote, reporting failure: ((String?) -> Void)? = nil) {
    guard canStartNoteAction else { return }
    if composingNoteID == expected.id {
      afterFinishingComposer(reporting: failure) {
        if self.notes.contains(where: { $0.id == expected.id }) {
          self.removePrivateNote(expected, reporting: failure)
        }
      }
      return
    }
    guard notes.contains(expected), (notePhases[expected.id] ?? .draft) == .draft else {
      reportNoteFailure("The note changed. Review it before removing it.", failure)
      return
    }
    let before = notes
    notes.removeAll { $0.id == expected.id }
    if let saveError = noteSaveFailure {
      installingAnnotations = true
      notes = before
      installingAnnotations = false
      reportNoteFailure(saveError.localizedDescription, failure)
    } else {
      failure?(nil)
    }
  }

  /// Notes the ledger pruned after Pi acknowledged them; not a human edit.
  func dropPrunedNotes(_ ids: Set<String>) {
    guard notes.contains(where: { ids.contains($0.id) }) else { return }
    if let open = composingNoteID, ids.contains(open) {
      clearComposer()
    }
    installingAnnotations = true
    notes.removeAll { ids.contains($0.id) }
    installingAnnotations = false
  }

  func addNote() {
    createNote(range: selectedRange)
  }

  func addRangeNote() {
    guard showingRangeEditor, rangeValidationError == nil,
      let start = Int(rangeStart), let end = Int(rangeEnd)
    else {
      return
    }
    showingRangeEditor = false
    createNote(range: (rangeSide, start, end))
  }

  private func createNote(range: (side: String, start: Int, end: Int)?) {
    guard let location, canAnnotate else { return }
    if composingNoteID != nil {
      let source = fileGeneration
      afterFinishingComposer {
        if self.fileGeneration == source { self.createNote(range: range) }
      }
      return
    }
    let note = ReviewNote(
      location: location,
      side: range?.side ?? (content?.newContent == nil ? "deletions" : "additions"),
      start: range?.start ?? 0, end: range?.end ?? 0)
    notes.append(note)
    recordInteraction()
    beginComposing(note.id)
  }

  func toggleFiles() {
    call("window.reviewToggleFiles()", arguments: [:])
  }

  private func invalidateSearch() {
    searchGeneration += 1
    searchMatchCount = nil
    searchResult = nil
  }

  func find(backwards: Bool = false) {
    guard canFind, let location else { return }
    let request = searchGeneration
    let query = findQuery
    let mode = effectiveDisplayMode
    let pendingRender = renderTask
    Task { [weak self] in
      // A display change can schedule rendering in the same turn as Return or a menu action.
      await pendingRender?.value
      guard let self, request == searchGeneration, canFind else { return }
      call(
        "window.reviewFind(query, backwards, id, mode, request)",
        arguments: [
          "query": query, "backwards": backwards, "id": location.id,
          "mode": mode, "request": request,
        ])
    }
  }

  func nextChange(backwards: Bool = false) {
    guard canNavigateChanges else { return }
    call("window.reviewNextChange(backwards)", arguments: ["backwards": backwards])
  }

  func revealInFinder() {
    guard let selectedPath else { return }
    NSWorkspace.shared.activateFileViewerSelecting([
      repository.root.appendingPathComponent(selectedPath)
    ])
  }

  var canCopyCodeAnnotations: Bool { notes.contains { !$0.isEmpty } }

  /// All nonempty code annotations, across files; excludes general feedback and document changes.
  var codeAnnotationsExportText: String {
    notes.filter { !$0.isEmpty }.map { note in
      let range = note.start == 0 ? "file" : "\(note.side) lines \(note.start)–\(note.end)"
      let anchor = note.location
      return """
        ## \(anchor.file.path) (\(range))
        Comparison: \(anchor.oldEndpoint.label) → \(anchor.newEndpoint.label)
        \(anchor.isProvisional ? "Provisional working/index content; verify location before changing code.\n" : "")\(note.body)
        """
    }.joined(separator: "\n\n")
  }

  func copyFeedback() {
    let text = codeAnnotationsExportText
    guard !text.isEmpty else { return }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
  }

  func save() {
    guard canPersist else { return }
    do {
      try store.save(
        ReviewMetadata(
          selection: selection, endpoints: endpoints, selectedPath: selectedPath, mode: mode,
          explicitMode: modeExplicit, ignoreWhitespace: ignoreWhitespace, notes: legacyNotes ?? []),
        root: repository.root.path)
      persistenceError = nil
    } catch {
      persistenceError = "Could not save review metadata: \(error.localizedDescription)"
    }
  }

  func close() {
    autoRefreshEnabled = false
    classificationTask?.cancel()
    showNoteTask?.cancel()
    changeWatcher = nil
    autoRefreshTask?.cancel()
    autoRefreshTask = nil
    invalidateSearch()
    composingNoteID = nil
    composerFocused = false
    isSelecting = false
    generation += 1
    preparationGeneration += 1
    fileGeneration += 1
    renderTask?.cancel()
    preparationTask?.cancel()
    fileTask?.cancel()
    warmTask?.cancel()
    webView.evaluateJavaScript("window.closeReview?.()", completionHandler: nil)
    save()
    webView.configuration.userContentController.removeScriptMessageHandler(forName: "reviewEvent")
    webView.navigationDelegate = nil
    webView.stopLoading()
  }

  private func beginComparison() {
    guard ready, let comparison else { return }
    let payload = ReviewComparisonPayload(
      generation: generation,
      identity: "\(comparison.identity):\(patchID)", patch: comparison.patch)
    guard let data = try? JSONEncoder().encode(payload),
      let json = String(data: data, encoding: .utf8)
    else { return }
    call("window.prepareReviewComparison(JSON.parse(payload))", arguments: ["payload": json])
  }

  private func startWarming() {
    warmTask?.cancel()
    guard ready, let comparison else { return }
    let request = generation
    let files = cachedFiles
    let selected = selectedPath
    warmTask = Task(priority: .utility) { [weak self] in
      for file in comparison.files where !equalUTF8(file.path, selected) {
        guard !Task.isCancelled, let self, request == generation else { return }
        guard let prepared = files[file.path], prepared.content.notice == nil else { continue }
        do {
          let json = try await Task.detached(priority: .utility) {
            let payload = ReviewRenderPayload(
              id: prepared.location.id, path: file.path, oldPath: file.oldPath,
              oldContent: prepared.content.oldContent, newContent: prepared.content.newContent,
              notice: nil,
              mode: "split", notes: [])
            return String(data: try JSONEncoder().encode(payload), encoding: .utf8)!
          }.value
          guard !Task.isCancelled, request == generation else { return }
          try await callAndWait(
            "window.cacheReviewFile(JSON.parse(payload), generation)",
            arguments: ["payload": json, "generation": request])
        } catch {
          if !Task.isCancelled, request == generation {
            self.error = "Background preparation failed: \(error.localizedDescription)"
          }
          return
        }
      }
    }
  }

  private func callAndWait(_ code: String, arguments: [String: Any]) async throws {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      webView.callAsyncJavaScript(code, arguments: arguments, in: nil, in: .page) { result in
        continuation.resume(with: result.map { _ in () })
      }
    }
  }

  private func renderTree(revealSelection: Bool = false) {
    guard ready else { return }
    let payload = ReviewTreePayload(
      generation: generation, files: visibleFiles, selectedPath: selectedPath, loading: isLoading,
      revealSelection: revealSelection, noteCounts: noteCounts)
    guard let data = try? JSONEncoder().encode(payload),
      let json = String(data: data, encoding: .utf8)
    else { return }
    call("window.renderReviewTree(JSON.parse(payload))", arguments: ["payload": json])
  }

  private func render(debounce: Bool = false) {
    guard ready else { return }
    renderTask?.cancel()
    renderTask = Task { [weak self] in
      if debounce { try? await Task.sleep(for: .milliseconds(80)) }
      guard !Task.isCancelled, let self else { return }
      let keepScroll =
        location != nil && keepScrollPath != nil && equalUTF8(keepScrollPath, selectedPath)
      if location != nil { keepScrollPath = nil }
      let payload = ReviewRenderPayload(
        id: location?.id ?? "loading", path: selectedPath ?? "", oldPath: selectedFile?.oldPath,
        oldContent: content?.oldContent, newContent: content?.newContent,
        notice: isLoadingFile
          ? "Loading…"
          : content?.notice
            ?? (content != nil
              ? nil
              : comparison?.files.isEmpty == true ? emptyComparisonMessage : "No file selected."),
        mode: effectiveDisplayMode, ignoreWhitespace: ignoreWhitespace,
        loadOnRequest: !isLoadingFile && content?.loadOnRequest == true,
        allowLargeDiff: confirmedLargeFile,
        notes: markdownPreviewSide == nil ? renderedNotes(consumeReveal: location != nil) : [],
        notePhases: notePhases,
        provisional: location?.isProvisional ?? false, fileGeneration: fileGeneration,
        keepScroll: keepScroll)
      guard let data = try? JSONEncoder().encode(payload),
        let json = String(data: data, encoding: .utf8)
      else { return }
      if payload.notes.contains(where: { $0.editorGeneration != nil }) { composerSentToPage = true }
      call("window.renderReview(JSON.parse(payload))", arguments: ["payload": json])
    }
  }

  private func call(_ code: String, arguments: [String: Any]) {
    guard ready else { return }
    let request = generation
    self.webView.callAsyncJavaScript(code, arguments: arguments, in: nil, in: .page) {
      [weak self] result in
      guard let self, request == generation else { return }
      if case .failure(let error) = result { self.error = error.localizedDescription }
    }
  }

  func userContentController(
    _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
  ) {
    guard message.name == "reviewEvent", message.frameInfo.isMainFrame,
      message.frameInfo.request.url?.absoluteString == "about:blank",
      let body = message.body as? [String: Any], let type = body["type"] as? String
    else { return }
    switch type {
    case "interaction":
      recordInteraction()
    case "gesture":
      guard let selecting = body["selecting"] as? Bool else { return }
      isSelecting = selecting
    case "ready":
      ready = true
      beginComparison()
      renderTree(revealSelection: true)
      render()
      startWarming()
    case "file":
      guard let path = body["path"] as? String, let generation = body["generation"] as? Int else {
        return
      }
      selectTreeFile(path, generation: generation)
    case "loadAnyway":
      guard let id = body["id"] as? String, let request = body["fileGeneration"] as? Int else {
        return
      }
      loadAnyway(id: id, request: request)
    case "filesVisibility":
      if let visible = body["visible"] as? Bool { filesVisible = visible }
    case "layout":
      if let compact = body["compact"] as? Bool { setNarrowReading(compact) }
    case "rendered":
      guard let id = body["id"] as? String, id == location?.id,
        (body["ignoreWhitespace"] as? Bool ?? false) == ignoreWhitespace
      else { return }
      if let additions = body["additions"] as? Int, let deletions = body["deletions"] as? Int {
        lineCounts = ReviewLineCounts(additions: additions, deletions: deletions)
      } else {
        lineCounts = nil
      }
    case "editNote":
      guard let location, body["id"] as? String == location.id,
        body["fileGeneration"] as? Int == fileGeneration, let id = body["noteID"] as? String,
        renderedNotes().contains(where: { $0.id == id })
      else { return }
      editNote(id)
    case "search":
      guard let location, body["id"] as? String == location.id,
        body["mode"] as? String == effectiveDisplayMode, body["query"] as? String == findQuery,
        body["request"] as? Int == searchGeneration, let matches = body["matches"] as? Int,
        matches >= 0
      else { return }
      searchMatchCount = matches
      searchResult = "\(matches) matching lines"
    case "selection", "comment":
      guard markdownPreviewSide == nil, let location, body["id"] as? String == location.id,
        body["mode"] == nil || body["mode"] as? String == effectiveDisplayMode
      else { return }
      var range: (side: String, start: Int, end: Int)?
      if let value = body["range"] as? [String: Any], let start = value["start"] as? Int,
        let end = value["end"] as? Int, let side = value["side"] as? String,
        ["additions", "deletions"].contains(side), start > 0, end > 0,
        max(start, end) <= lineCount(side: side),
        value["endSide"] == nil || value["endSide"] as? String == side
      {
        range = (side, min(start, end), max(start, end))
      }
      if type == "comment" {
        recordInteraction()
        if let range, canAnnotate { createNote(range: range) }
      } else {
        selectedRange = range
      }
    case "noteText":
      guard body["generation"] as? Int == composerGeneration, !capturingComposer,
        let id = body["noteID"] as? String, let text = body["body"] as? String
      else { return }
      updateComposedText(id, text)
    case "composer":
      guard let id = body["noteID"] as? String, composingNoteID == id,
        body["generation"] as? Int == composerGeneration
      else { return }
      switch body["action"] as? String {
      case "done", "remove":
        guard !capturingComposer, let text = body["body"] as? String else { return }
        do {
          try endComposing(id, captured: text, removing: body["action"] as? String == "remove")
        } catch {
          self.error = error.localizedDescription
          resumeComposer(id, generation: composerGeneration)
        }
      case "focus":
        composerFocused = true
        recordInteraction()
      case "blur": composerFocused = false
      default: break
      }
    case "error": error = body["message"] as? String
    default: break
    }
  }

  func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async
    -> WKNavigationActionPolicy
  {
    // The review shell has no external links or file/network resource access.
    navigationAction.targetFrame?.isMainFrame == true
      && navigationAction.request.url?.absoluteString == "about:blank" ? .allow : .cancel
  }
}
