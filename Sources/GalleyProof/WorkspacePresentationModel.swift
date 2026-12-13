import Combine
import Foundation

struct WorkspaceFeedbackDraft: Codable, Equatable {
  var text = ""
  var kind = "change"
  var path: String?
  /// A fresh composer can repeat the last submitted text and scope. Restored composers keep
  /// their identity; nil stays absent from the encoding (and exact revision) of legacy drafts.
  private let compositionID: UUID?

  init() { compositionID = UUID() }

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.compositionID == rhs.compositionID && equalUTF8(lhs.kind, rhs.kind)
      && equalUTF8(lhs.path, rhs.path) && equalUTF8(lhs.text, rhs.text)
  }
}

struct WorkspaceDocumentPresentation: Identifiable, Equatable {
  var id: String { path }
  let path: String
  let title: String
  let role: ReviewDraftRole
  var unsaved = false
  var conflicted = false
  var editing = false
  var updated = false
  var unavailable: String?
}

struct WorkspaceRecovery: Equatable, Identifiable {
  enum Actor: String {
    case you = "You"
    case pi = "Pi"
    case automatic = "Automatic"
  }
  enum Action: Equatable {
    case feedback, submitted, savedEdits
    case editor(String)
    case retrySaving, retryUpdate, none
  }
  let id: String
  let actor: Actor
  let message: String
  let tone: WorkspaceTone
  var detail: String? = nil
  var action: Action = .none
  var isError: Bool { tone == .negative }
  /// Held updates and connection problems show in the toolbar's status slot; other recoveries
  /// are listed in Details and Feedback.
  var prominent = false

  var actionTitle: String? {
    switch action {
    case .feedback: "Review drafts"
    case .submitted: "View submitted"
    case .savedEdits: "View saved edits"
    case .editor: "Go to editor"
    case .retrySaving: "Retry saving"
    case .retryUpdate: "Retry update"
    case .none: nil
    }
  }
}

/// Shared workspace presentation and interaction state, not a persistence authority.
@MainActor
final class WorkspacePresentationModel: ObservableObject {
  /// Submitted expands the Awaiting Pi line; the list and Send stay visible either way.
  enum Section: String, CaseIterable {
    case drafts = "Drafts"
    case submitted = "Submitted"
  }
  enum RemovalCandidate: Equatable {
    case general(WorkspaceFeedbackDraft)
    case note(ReviewNote)
    case recovered(RecoveredReviewAnnotation)
  }

  struct ForwardConfirmation: Identifiable {
    let batch: ReviewFeedbackBatch
    let recipient: String
    var id: String { batch.id + recipient }
  }

  @Published var connection: ReviewWorkspacePublicState?
  @Published var error: String? {
    didSet { if error != oldValue { onRecoveryInputChange?() } }
  }
  @Published var notice: String? {
    didSet { if notice != oldValue { onRecoveryInputChange?() } }
  }
  @Published var receipt: String?
  @Published var submitted: [ReviewSubmittedFeedback] = []
  @Published var notes: [ReviewNote] = []
  @Published var recoveredAnnotations: [RecoveredReviewAnnotation] = []
  @Published var canEditAnnotations = true
  @Published var notePhases: [String: ReviewFeedbackPhase] = [:]
  /// Each code note's place in the displayed comparison.
  @Published var noteStates: [String: ReviewNoteState] = [:]
  @Published var documents: [WorkspaceDocumentPresentation] = []
  @Published var selectedPath: String?
  @Published var canCloseDocuments = true
  @Published var closePending = false
  @Published var recovery: [WorkspaceRecovery] = []
  @Published var canSubmit = false
  @Published var recipient: String?
  @Published var recipientConnected = false
  @Published var isWorking = false
  @Published var isSubmitting = false {
    didSet { if isSubmitting != oldValue { onRecoveryInputChange?() } }
  }
  @Published var compact = false
  @Published var section: Section = .drafts
  @Published var showing = false {
    didSet {
      guard oldValue != showing else { return }
      if !showing { focusedEditor = nil }
      onVisibilityChange?(showing)
    }
  }
  @Published var focusedEditor: String? {
    didSet {
      if focusedEditor != oldValue { onRecoveryInputChange?() }
    }
  }
  @Published var focusToken = 0
  private(set) var requestedEditor: String?
  @Published var showingDetails = false
  @Published var showingGeneralEditor = false
  @Published var generalScopeNotice: String?
  @Published var removalCandidate: RemovalCandidate?
  @Published var forwardConfirmation: ForwardConfirmation?
  @Published var currentRecipientConfirmation: String?
  @Published var discardCandidate: ReviewChange?
  @Published var unavailableEdits: Set<ReviewChangeReference> = []
  private(set) var inputRevision = 0
  @Published var draft = WorkspaceFeedbackDraft() {
    didSet {
      guard draft != oldValue else { return }
      let scopeChanged = !equalUTF8(draft.path, oldValue.path)
      if scopeChanged { generalScopeNotice = nil }
      inputRevision += 1
      onEdit?(draft)
      if scopeChanged { _ = onFlushDraft?() }
    }
  }
  var onEdit: ((WorkspaceFeedbackDraft) -> Void)?
  var onFlushDraft: (() -> Bool)?
  var onDeleteGeneral: (() -> Bool)?
  var onRemoveNote: ((ReviewNote) -> Void)?
  var onRemoveRecoveredAnnotation: ((ReviewChange) -> Void)?
  var onSubmit: ((String) -> Void)?
  var onSubmitToCurrentOwner: ((String) -> Void)?
  var onForward: ((ForwardConfirmation) -> Void)?
  var onRetry: (() -> Void)?
  var onRetryUpdate: (() -> Void)?
  var onDiscardUnavailableEdit: ((ReviewChange) -> Void)?
  var onOpenDocument: ((String) -> Void)?
  var onOpenEditor: ((String) -> Void)?
  var onCopyCodeAnnotations: (() -> Void)?
  var onSelectDocument: ((String?) -> Void)?
  var onCloseDocument: ((String) -> Void)?
  var onShowLatest: ((String) -> Void)?
  var onShowNote: ((String) -> Void)?
  var onVisibilityChange: ((Bool) -> Void)?
  var onRecoveryInputChange: (() -> Void)?
  var onAnnounce: ((String) -> Void)?

  var batches: [ReviewFeedbackBatch] { submitted.map(\.batch) }

  var connectionStatus: (text: String, tone: WorkspaceTone) {
    guard connection?.ownerSessionID != nil else { return ("No Pi session", .neutral) }
    guard connection?.ownerActive == true else { return ("Pi disconnected", .attention) }
    return isWorking ? ("Pi working", .progress) : ("Pi connected", .positive)
  }
  var recipientTone: WorkspaceTone { recipientConnected ? .positive : .attention }
  var pendingUpdateSummary: String {
    guard connection?.pendingCheckpointID != nil else { return "No Pi update pending" }
    return connection?.pendingReady == true ? "Pi update ready" : "Pi update staged"
  }
  var pendingChanges: [ReviewChange] { connection?.changes.filter { !$0.acknowledged } ?? [] }
  var eligibleChanges: [ReviewChange] { pendingChanges.filter { !$0.submitted && $0.saved } }
  var privateNotes: [ReviewNote] {
    notes.filter { (notePhases[$0.id] ?? .draft) == .draft }
  }
  var savedEdits: [ReviewChange] { eligibleChanges.filter { $0.kind == .document } }
  var hasGeneralDraft: Bool {
    !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }
  var draftCount: Int { eligibleChanges.count }
  var canCopyCodeAnnotations: Bool {
    onCopyCodeAnnotations != nil && notes.contains { !$0.isEmpty }
  }
  /// The visible footer handles the shortcut with the same recipient as its button. A newer
  /// model projection may not have reached the screen yet.
  let sendFromMenu = PassthroughSubject<Void, Never>()
  var sendMenuTitle: String { showing ? "Send Feedback" : "Review and Send Feedback…" }
  func reviewAndSend() {
    guard !isSubmitting else { return }
    if showing { sendFromMenu.send() } else { showDrafts() }
  }
  var submissionEnabled: Bool {
    canSubmit && recipient != nil && error == nil && !isSubmitting && onSubmit != nil
  }
  var disabledSendStatus: (text: String, tone: WorkspaceTone)? {
    if isSubmitting { return ("Checking and saving feedback…", .progress) }
    if let error { return (error, .negative) }
    if let document = documents.first(where: \.conflicted) {
      return ("Resolve the saved-file conflict in \(document.title) before sending.", .attention)
    }
    if let document = documents.first(where: \.unsaved) {
      return ("Save or discard edits in \(document.title) before sending.", .attention)
    }
    if pendingChanges.contains(where: { !$0.saved }) {
      return ("Resolve the unsaved edit before sending.", .attention)
    }
    if recipient == nil { return ("Ask Pi to claim this review before sending.", .attention) }
    if !canSubmit { return ("Nothing new to send.", .neutral) }
    return nil
  }

  func showDrafts() {
    section = .drafts
    showing = true
  }
  func showSubmitted() {
    section = .submitted
    focusedEditor = nil
    showing = true
  }
  func beginGeneral(path: String? = nil, quote: String? = nil) {
    guard !isSubmitting else { return }
    generalScopeNotice = nil
    if !hasGeneralDraft {
      draft.path = path
    } else if let path, path != draft.path {
      let scope =
        draft.path.map { current in
          documents.first { $0.path == current }?.title
            ?? URL(fileURLWithPath: current).lastPathComponent
        } ?? "Whole review"
      let reason = quote == nil ? "" : "The passage wasn’t added. "
      generalScopeNotice =
        "\(reason)This draft is about \(scope). Use About to change its scope explicitly."
    }
    if let quote, path != nil, path == draft.path, !quote.isEmpty {
      let block = quote.components(separatedBy: "\n").map { "> " + $0 }.joined(separator: "\n")
      draft.text += (draft.text.isEmpty ? "" : "\n\n") + block + "\n\n"
    }
    showingGeneralEditor = true
    showDrafts()
    requestedEditor = "general"
    focusToken += 1
  }
  func removeNote(_ id: String) {
    guard canEditAnnotations, !isSubmitting, (notePhases[id] ?? .draft) == .draft,
      let note = notes.first(where: { $0.id == id })
    else { return }
    if note.isEmpty { deleteNote(note) } else { removalCandidate = .note(note) }
  }
  private func deleteNote(_ note: ReviewNote) {
    inputRevision += 1
    onRemoveNote?(note)
  }
  func removeRecoveredAnnotation(_ change: ReviewChange) {
    guard !isSubmitting,
      let recovered = recoveredAnnotations.first(where: { $0.change.reference == change.reference })
    else { return }
    removalCandidate = .recovered(recovered)
  }
  func removeGeneral() {
    guard !isSubmitting else { return }
    if hasGeneralDraft { removalCandidate = .general(draft) } else { deleteGeneral() }
  }
  private func deleteGeneral() {
    guard onDeleteGeneral?() != false else { return }
    draft = WorkspaceFeedbackDraft()
    generalScopeNotice = nil
    showingGeneralEditor = false
    focusedEditor = nil
  }
  var canConfirmRemoval: Bool {
    guard !isSubmitting else { return false }
    switch removalCandidate {
    case .general(let original): return draft == original
    case .note(let original):
      return canEditAnnotations && (notePhases[original.id] ?? .draft) == .draft
        && notes.contains(original)
    case .recovered(let original): return recoveredAnnotations.contains(original)
    case nil: return false
    }
  }
  func confirmRemoval() {
    guard let candidate = removalCandidate else { return }
    guard canConfirmRemoval else {
      removalCandidate = nil
      notice = "The draft changed. Review it before removing it."
      return
    }
    removalCandidate = nil
    switch candidate {
    case .general: deleteGeneral()
    case .note(let note): deleteNote(note)
    case .recovered(let recovered):
      inputRevision += 1
      onRemoveRecoveredAnnotation?(recovered.change)
    }
  }
  func submit(to displayedRecipient: String?) {
    guard submissionEnabled, let displayedRecipient else { return }
    onSubmit?(displayedRecipient)
  }

  /// Called only after persistence. Newer input must not be cleared or hidden.
  func submittedSuccessfully(
    _ batch: ReviewFeedbackBatch, draft sentDraft: WorkspaceFeedbackDraft,
    inputRevision sentRevision: Int
  ) {
    let unchanged = inputRevision == sentRevision
    if unchanged && draft == sentDraft
      && batch.changes.contains(where: { $0.id == "workspace-feedback" })
    {
      draft = WorkspaceFeedbackDraft()
      showingGeneralEditor = false
    }
    receipt = "Feedback submitted locally · waiting for Pi"
    notice = nil
    if unchanged && !hasGeneralDraft { showing = false }
    onAnnounce?("Feedback submitted locally. Waiting for Pi receipt.")
  }

  var canSubmitToCurrentOwner: Bool {
    canSubmit && error == nil && !isSubmitting && connection?.ownerActive == true
      && connection?.ownerSessionID != recipient && onSubmitToCurrentOwner != nil
  }
  func submitToCurrentOwner() {
    guard canSubmitToCurrentOwner else { return }
    currentRecipientConfirmation = connection?.ownerSessionID
  }
  func confirmCurrentRecipient() {
    guard let expected = currentRecipientConfirmation else { return }
    currentRecipientConfirmation = nil
    guard canSubmitToCurrentOwner, connection?.ownerSessionID == expected else {
      notice = "The current owner changed. Confirm the recipient again."
      return
    }
    onSubmitToCurrentOwner?(expected)
  }
  func canForward(_ batch: ReviewFeedbackBatch) -> Bool {
    guard let connection, connection.ownerActive, let owner = connection.ownerSessionID else {
      return false
    }
    let hasPendingRevision = connection.changes.contains { change in
      !change.acknowledged && batch.changes.contains { $0.reference == change.reference }
    }
    let alreadyQueued = batches.contains {
      $0.id != batch.id && $0.recipientSessionID == owner && !$0.delivered
        && $0.text == batch.text && $0.changes.map(\.reference) == batch.changes.map(\.reference)
    }
    return error == nil && !isSubmitting && onForward != nil && !alreadyQueued
      && (owner != batch.recipientSessionID || (batch.delivered && hasPendingRevision))
      && batch.workspaceID == connection.id && batches.contains(where: { $0.id == batch.id })
  }
  func forward(_ batch: ReviewFeedbackBatch) {
    guard canForward(batch), let recipient = connection?.ownerSessionID else { return }
    forwardConfirmation = ForwardConfirmation(batch: batch, recipient: recipient)
  }
  func confirmForward() {
    guard let confirmation = forwardConfirmation else { return }
    forwardConfirmation = nil
    guard canForward(confirmation.batch), connection?.ownerSessionID == confirmation.recipient
    else {
      notice = "The current owner changed. Confirm the recipient again."
      return
    }
    onForward?(confirmation)
  }
  func perform(_ recovery: WorkspaceRecovery) {
    switch recovery.action {
    case .feedback, .savedEdits: showDrafts()
    case .submitted: showSubmitted()
    case .editor(let path): onOpenEditor?(path)
    case .retrySaving: onRetry?()
    case .retryUpdate: onRetryUpdate?()
    case .none: break
    }
  }
}
