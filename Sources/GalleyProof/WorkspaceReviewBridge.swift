import AppKit
import Combine
import CryptoKit
import Foundation

/// Connects the review domain to retained presentations. The domain never owns windows or source caches.
@MainActor
final class WorkspaceReviewBridge {
  private struct Binding {
    let workspaceID: String
    let resourceID: String
  }
  private struct HumanDocumentState {
    var saved: String?
    var edited: String?
  }
  let controller: AgentReviewController
  private weak var workspace: WorkspaceController?
  private let clock: () -> Date
  private let metadataStore: ReviewMetadataStore
  private let automaticUpdates: Bool
  private var bindings: [UUID: Binding] = [:]
  private var humanDocuments: [UUID: HumanDocumentState] = [:]
  private var timer: Timer?
  private var tickTask: Task<Void, Never>?
  private var preparationTask: Task<RepositoryReviewPreparedState, Error>?
  /// One entry per suspended request: overlapping stages (including retries) finish independently.
  private var resolvingStages: [UUID: AgentReviewRequestScope] = [:]
  private var prepared:
    [String: (
      application: AgentReviewApplication, request: AgentReviewDisplayComparison,
      state: RepositoryReviewPreparedState
    )] = [:]
  private var failedApplications: [String: (checkpointID: String, message: String)] = [:]
  private var applying = false
  private var processing = false
  private var dirtyPresentations: Set<String> = []
  /// An editor can finish or a close transaction can end without changing a ledger revision.
  private var deferredPrunes: Set<String> = []
  /// Published checkpoints with healthy ownership and no durable human gate. Only these can
  /// become ready through a window interaction ending or an inactivity deadline passing.
  private var awaitingPresentation: Set<String> = []
  private var pendingBlockers: [String: ReviewUpdateBlocker] = [:]
  /// A retained unsaved revision may refer to a standalone editor, outside the window's
  /// document observations. Recheck only those availability gates, not the entire ledger.
  private var unsavedDocuments: [String: [ReviewChange]] = [:]
  private var changedEditorPaths: Set<String> = []
  private var editorObservations: [UUID: AnyCancellable] = [:]
  private var lastPersistenceError: String?
  /// Test probe at the boundary of the expensive per-window projection.
  var didRefreshPresentation: ((String) -> Void)?
  private var stopped = false
  private var submissionIDs: [String: (String, String)] = [:]
  private var forwardIDs: [String: String] = [:]
  private var feedbackAutosaves: [String: WorkspaceFeedbackAutosave] = [:]
  private var submissionTasks: [String: Task<Void, Never>] = [:]

  init(
    workspace: WorkspaceController, store: AgentReviewStore, metadataStore: ReviewMetadataStore,
    clock: @escaping () -> Date, automaticUpdates: Bool = true
  ) {
    self.workspace = workspace
    self.clock = clock
    self.metadataStore = metadataStore
    self.automaticUpdates = automaticUpdates
    controller = AgentReviewController(store: store, clock: clock)
    controller.validateApplication = { [weak self] application in try self?.validate(application) }
    controller.presentationBlocker = { [weak self] id in self?.presentationBlocker(id) }
    dirtyPresentations = Set(controller.readyWorkspaceIDs)
    controller.didChange = { [weak self] ids in self?.invalidate(ids) }
    deferredPrunes = controller.completedFeedbackWorkspaceIDs
    if automaticUpdates, !deferredPrunes.isEmpty { invalidate(deferredPrunes) }
  }

  func stop() {
    stopped = true
    timer?.invalidate()
    timer = nil
    tickTask?.cancel()
    tickTask = nil
    preparationTask?.cancel()
    preparationTask = nil
    for autosave in feedbackAutosaves.values { autosave.cancel() }
    feedbackAutosaves.removeAll()
    for task in submissionTasks.values { task.cancel() }
    submissionTasks.removeAll()
    editorObservations.removeAll()
    prepared = [:]
  }

  func hasPendingStage(workspaceID: String, sessionID: String, epoch: String) -> Bool {
    if let pending = controller.pendingApplication(workspaceID: workspaceID),
      pending.ownerSessionID == sessionID, pending.epoch == epoch
    {
      return true
    }
    return resolvingStages.values.contains { $0.workspaceID == workspaceID && $0.epoch == epoch }
  }

  func handle(_ request: ControlRequest) async -> ControlResponse {
    guard let workspace else { return failure("Viewer workspace is unavailable.") }
    guard !workspace.hasPendingRestoration else {
      return failure(
        workspace.restorationError ?? "Retry saved workspaces before updating reviews.")
    }
    do {
      guard request.command == .review, request.protocolVersion == ControlEndpoint.protocolVersion,
        request.profile == nil || request.profile == controller.profile,
        let sessionID = request.sessionID, let clientID = request.clientID
      else {
        return failure(
          "Review control requires the current protocol, profile, and session identity.")
      }
      if case .close(let id, _) = request.review {
        return try close(request, workspaceID: id, in: workspace)
      }
      var resolvedCheckout: String?
      var resolvedComparison: AgentReviewResolvedComparison?
      // Git subprocesses never run on the main actor. Pass their results directly to the domain.
      switch request.review {
      case .claim(_, let checkout?, _):
        guard try controller.needsGitInputs(session: sessionID, requestID: request.requestID) else {
          break
        }
        let path = URL(fileURLWithPath: checkout).canonicalFileURL.path
        resolvedCheckout = try await Task.detached {
          try GitReviewRepository.discover(at: URL(fileURLWithPath: path)).root.path
        }.value
      case .stage(let id, let epoch, let checkpoint):
        guard
          controller.activeOwnerEpoch(workspaceID: id, sessionID: sessionID, clientID: clientID)
            == epoch
        else { return failure("Workspace ownership or epoch is stale; claim again.") }
        guard try controller.needsGitInputs(session: sessionID, requestID: request.requestID) else {
          // Return the journaled outcome without consulting refs or rebinding old attachments.
          return .live(review: try controller.perform(request))
        }
        if let comparison = try controller.comparisonToResolve(
          workspaceID: id, checkpoint: checkpoint),
          let root = state(id)?.root
        {
          let token = UUID()
          resolvingStages[token] = AgentReviewRequestScope(workspaceID: id, epoch: epoch)
          defer { resolvingStages.removeValue(forKey: token) }
          resolvedComparison = try await Task.detached {
            let discovered = try GitReviewRepository.discover(at: URL(fileURLWithPath: root))
            guard discovered.root.path == root else {
              throw GitReviewError(message: "Checkout root changed; it was not reassociated.")
            }
            return try AgentReviewResolvedComparison.resolve(root: root, comparison: comparison)
          }.value
        }
      default: break
      }
      var reviewToReveal: ReviewWorkspaceWindow?
      var result = try controller.perform(
        request, resolvedCheckout: resolvedCheckout, resolvedComparison: resolvedComparison,
        prepareReveal: { id in
          guard !stopped, let review = workspace.reviews[id], !review.isClosing,
            review.window != nil
          else { throw AgentReviewError(message: "This review workspace is not open.") }
          if let blocker = workspace.reviewFocusBlocker(for: id) {
            throw AgentReviewError(message: blocker.message)
          }
          reviewToReveal = review
        })
      if let reviewToReveal { workspace.focusReview(reviewToReveal) }
      if case .stage(let id, let epoch, let checkpoint) = request.review,
        let staged = controller.pendingApplication(workspaceID: id), staged.epoch == epoch,
        staged.checkpoint.id == checkpoint.id
      {
        // A concurrent retry can already have published or superseded this checkpoint.
        for attachment in checkpoint.drafts ?? [] {
          if let document = workspace.controllers.first(where: {
            $0.fileURL == URL(fileURLWithPath: attachment.path).canonicalFileURL
          }), document.reviewWorkspace == nil || document.reviewWorkspace?.id == id {
            bind(document, workspaceID: id)
          }
        }
      }
      if case .claim = request.review {
        for record in result.workspaces {
          if workspace.reviews[record.id] == nil, let root = record.root {
            _ = try controller.loadAnnotations(
              workspaceID: record.id, legacy: (try? metadataStore.load(root: root))?.notes)
          }
        }
      }
      result.workspaces = result.workspaces.compactMap {
        controller.publicState(sessionID: sessionID, clientID: clientID, workspaceID: $0.id)
          .workspaces.first
      }
      if case .written(let path, _) = request.review,
        let sessionID = request.sessionID,
        let registration = workspace.registeredSessions[sessionID],
        registration.clientID == request.clientID,
        let document = workspace.controllers.first(where: {
          $0.fileURL == URL(fileURLWithPath: path).canonicalFileURL
        })
      {
        document.tab.associate(
          withSessionID: sessionID,
          activityActive: registration.activeGeneration != nil)
      }
      return .live(review: result)
    } catch {
      return failure(error.localizedDescription)
    }
  }

  private func close(
    _ request: ControlRequest, workspaceID id: String, in workspace: WorkspaceController
  )
    throws -> ControlResponse
  {
    var closing: (ReviewWorkspaceWindow, ReviewWorkspaceSession)?
    // Only a fresh authorized mutation may capture a teardown. Check the live editors,
    // commit the closed snapshot, and finish without prompts or yielding the main actor.
    func prepareClose(_ id: String) throws -> ReviewWorkspaceSession? {
      guard !stopped, !workspace.hasPendingClose, NSApplication.shared.modalWindow == nil,
        submissionTasks[id] == nil
      else {
        throw AgentReviewError(message: "A close, dialog or feedback submission is in progress.")
      }
      for document in workspace.controllers
      where document.reviewWorkspace?.id == id || bindings[document.tab.id]?.workspaceID == id {
        let tab = document.tab
        guard tab.displayMode != .edit, !tab.hasUnsavedEdits, !tab.editConflict,
          tab.identityConflict == nil, !tab.isSaving, !tab.isTransitioning,
          !tab.isTerminationPending,
          !tab.findContainer.isFindBarVisible
        else { throw AgentReviewError(message: "A Markdown editor is active or conflicted.") }
      }
      guard let review = workspace.reviews[id] else { return nil }
      let saved = try review.prepareOwnerClose()
      closing = (review, saved)
      return saved
    }
    _ = try controller.perform(request, prepareClose: prepareClose)
    if let (review, saved) = closing { workspace.finishOwnerClose(review, saved: saved) }
    guard workspace.reviews[id] == nil, let closed = state(id), !closed.isOpen,
      closed.ownerSessionID == nil, closed.pendingCheckpointID == nil, !closed.pendingReady
    else { throw AgentReviewError(message: "Could not verify the review workspace closed.") }
    // A standalone document may have been bound at stage before it was ever attached.
    bindings = bindings.filter { $0.value.workspaceID != id }
    return .live(review: ReviewControlResult(workspaces: [closed]))
  }

  private func failure(_ message: String) -> ControlResponse {
    ControlResponse(ok: false, running: true, tabs: [], closedPaths: [], error: message)
  }

  /// Recover a ledger commit that preceded window creation. The receipt is about the change,
  /// not the current target: a later human rebind or unbind must survive replay and reopen.
  private func applyCommittedTarget(to review: ReviewWorkspaceWindow) {
    guard let change = controller.committedTargetChange(workspaceID: review.id) else { return }
    review.targetStatus.bind(change.target, changeID: change.id)
  }

  func configure(_ review: ReviewWorkspaceWindow) {
    applyCommittedTarget(to: review)
    if !applying { observe(review) }
    review.onModelInstalled = { [weak self, weak review] model in
      guard let self, let review else { return }
      configure(model, in: review)
    }
    if let model = review.model { configure(model, in: review) }
    let feedback = review.presentationModel
    if let text = controller.privateFeedbackDraft(
      workspaceID: review.id, resourceID: "workspace-feedback"),
      let draft = try? JSONDecoder().decode(WorkspaceFeedbackDraft.self, from: Data(text.utf8))
    {
      feedback.draft = draft
    }
    let autosave = WorkspaceFeedbackAutosave { [weak self, weak review] in
      guard let self, let review, !review.isClosed, !stopped else { return }
      do { try await controller.flushWorkspaceFeedbackWhenIdle(workspaceID: review.id) } catch {
        // A synchronous retry may already have superseded the idle result.
        if let current = controller.persistenceError { review.presentationModel.error = current }
      }
    }
    feedbackAutosaves[review.id] = autosave
    feedback.onEdit = { [weak self, weak review] draft in
      guard let self, let review, !review.isClosed, !stopped else { return }
      do { try stageFeedback(draft, workspaceID: review.id) } catch {
        review.presentationModel.error = error.localizedDescription
      }
      // A rejected edit also stages a safety latch; save it on the same bounded schedule.
      autosave.edited()
    }
    feedback.onFlushDraft = { [weak self, weak review] in
      guard let self, let review else { return false }
      return flushFeedback(in: review)
    }
    feedback.onDeleteGeneral = { [weak self, weak review] in
      guard let self, let review else { return false }
      do {
        try controller.discardFeedbackDraft(
          workspaceID: review.id, resourceID: "workspace-feedback", deferPersistence: true)
        try flushFeedback(workspaceID: review.id)
        return true
      } catch {
        review.presentationModel.error = error.localizedDescription
        return false
      }
    }
    feedback.onSubmit = { [weak self, weak review] recipient in
      guard let self, let review else { return }
      submit(in: review, recipient: recipient)
    }
    feedback.onSubmitToCurrentOwner = { [weak self, weak review] recipient in
      guard let self, let review else { return }
      submit(in: review, recipient: recipient, toCurrentOwner: true)
    }
    feedback.onForward = { [weak self, weak review] confirmation in
      guard let self, let review else { return }
      let recipient = confirmation.recipient
      let key = confirmation.batch.id + ":" + recipient
      let submissionID = forwardIDs[key] ?? UUID().uuidString
      forwardIDs[key] = submissionID
      do {
        try controller.forwardFeedback(
          workspaceID: review.id, batchID: confirmation.batch.id,
          expectedRecipient: recipient, submissionID: submissionID)
        forwardIDs.removeValue(forKey: key)
        review.presentationModel.notice = nil
        invalidate([review.id])
      } catch { review.presentationModel.notice = error.localizedDescription }
    }
    feedback.onDiscardUnavailableEdit = { [weak self, weak review] change in
      guard let self, let review, canDiscardUnavailableEdit(change),
        state(review.id)?.changes.contains(where: { $0.reference == change.reference && !$0.saved })
          == true
      else { return }
      do {
        try controller.discardDocumentBuffer(workspaceID: review.id, resourceID: change.id)
      } catch { review.presentationModel.notice = error.localizedDescription }
    }
    feedback.onRetryUpdate = { [weak self, weak review] in
      guard let self, let review else { return }
      failedApplications.removeValue(forKey: review.id)
      review.presentationModel.notice = nil
      invalidate([review.id])
    }
    feedback.onRetry = { [weak self, weak review] in
      guard let self, let review else { return }
      do {
        try controller.retryPersistence()
        if let model = review.model {
          if model.annotationLoadError != nil {
            try model.retryAnnotationLoad {
              try controller.loadAnnotations(workspaceID: review.id, legacy: $0)
            }
          } else {
            try recordNotes(model.notes, workspaceID: review.id)
          }
        }
        for document in workspace?.controllers ?? [] {
          guard let binding = bindings[document.tab.id], binding.workspaceID == review.id,
            let human = humanDocuments[document.tab.id]
          else { continue }
          if let revision = human.edited ?? human.saved {
            try controller.observeDocument(
              workspaceID: review.id, resourceID: binding.resourceID,
              path: document.fileURL.path, revision: revision, saved: human.edited == nil)
          }
        }
        try stageFeedback(review.presentationModel.draft, workspaceID: review.id)
        try flushFeedback(workspaceID: review.id)
        try controller.blockHumanObservation(workspaceID: review.id, reason: nil)
        review.presentationModel.error = nil
        invalidate([review.id])
      } catch { review.presentationModel.error = error.localizedDescription }
    }
    feedback.onRecoveryInputChange = { [weak self, weak review] in
      guard let review else { return }
      self?.invalidate([review.id])
    }
    review.onDocumentPresentationChange = feedback.onRecoveryInputChange
    invalidate([review.id])
  }

  private func configure(_ model: RepositoryReviewModel, in review: ReviewWorkspaceWindow) {
    model.autoRefreshHold = { [weak self, weak review] in
      guard let review else { return nil }
      // The toolbar's projected activity can lag a registration or ownership change by a tick.
      if let owner = self?.controller.ownerSessionID(workspaceID: review.id),
        self?.workspace?.registeredSessions[owner]?.activeGeneration != nil
      {
        return .piWorking
      }
      return review.autoRefreshHold()
    }
    model.onComparisonPrepared = { [weak self, weak review] comparison, pinned, preference in
      guard let self, let review else { return }
      try controller.commitComparison(
        workspaceID: review.id, comparison: comparison, pinned: pinned, preference: preference)
    }
    // Window owns the interaction callback; only content changes enter the human-change ledger.
    model.onNotesChanged = { [weak self, weak review] notes in
      guard let self, let review else { return }
      do { try recordNotes(notes, workspaceID: review.id) } catch {
        showObservationError(review.id, error)
        throw error
      }
    }
    review.presentationModel.onRemoveNote = { [weak model, weak review] note in
      model?.removePrivateNote(note) { [weak review] message in
        review?.presentationModel.notice = message
      }
    }
    review.presentationModel.onCopyCodeAnnotations = { [weak model] in model?.copyFeedback() }
    // Keep the current tab and compact Feedback page until Show has verified the destination.
    review.presentationModel.onShowNote = { [weak review, weak model] id in
      guard let review, let model else { return }
      let tab = review.selectedDocument?.tab.id
      model.showNote(
        id,
        allowed: { [weak review] in
          guard let review else { return false }
          return !review.isClosed && !review.hasPendingClose
            && !review.presentationModel.isSubmitting
            && review.selectedDocument?.tab.id == tab
        },
        completion: { [weak review] failure in
          review?.presentationModel.notice = failure
          if failure == nil { review?.navigateToDraft(path: nil) }
        })
    }
    do {
      try model.loadAnnotations {
        try controller.loadAnnotations(workspaceID: review.id, legacy: $0)
      }
    } catch { showObservationError(review.id, error) }
    review.presentationModel.onRemoveRecoveredAnnotation = { [weak self, weak review] change in
      guard let self, let review,
        controller.recoveredAnnotations(workspaceID: review.id).contains(where: {
          $0.change.reference == change.reference
        })
      else { return }
      do {
        try controller.discardFeedbackDraft(workspaceID: review.id, resourceID: change.id)
      } catch { showObservationError(review.id, error) }
    }
    invalidate([review.id])
  }

  func workspaceChanged(_ review: ReviewWorkspaceWindow) {
    guard !applying, !review.isClosing, !review.isClosed else { return }
    observe(review)
  }

  func workspacesWillClose(_ saved: [ReviewWorkspaceSession]) throws {
    // Shutdown destroys windows, not the committed open presentations restored next launch.
    guard !applying, !stopped else { return }
    for session in saved { try flushFeedback(workspaceID: session.id) }
    try controller.closePresentations(saved)
  }

  func withoutPresentationObservation(_ body: () -> Void) {
    let previous = applying
    applying = true
    defer { applying = previous }
    body()
  }

  func workspaceClosed(_ review: ReviewWorkspaceWindow) {
    feedbackAutosaves.removeValue(forKey: review.id)?.cancel()
    invalidate([review.id])
  }

  private func observe(_ review: ReviewWorkspaceWindow) {
    guard !stopped else { return }
    do {
      try controller.observePresentation(review.session())
    } catch { review.presentationModel.error = error.localizedDescription }
  }

  private func editorChanged(at path: String) {
    if !unsavedDocuments.isEmpty { changedEditorPaths.insert(path) }
  }

  func documentCreated(_ document: DocumentController) {
    editorChanged(at: document.fileURL.path)
    editorObservations[document.tab.id] = document.tab.objectWillChange.sink {
      [weak self, weak document] _ in
      guard let self, !unsavedDocuments.isEmpty, let document else { return }
      editorChanged(at: document.fileURL.path)
    }
    document.tab.onHumanEdit = { [weak self, weak document] incoming in
      guard let self, let document else { return }
      let event: DocumentHumanEdit
      if case .edited(let revision) = incoming, !document.tab.hasUnsavedEdits,
        document.tab.currentSavedRevision == revision
      {
        // Undoing to the saved bytes still needs acknowledgment, but no hidden Save is required.
        event = .saved(revision: revision)
      } else {
        event = incoming
      }
      var value = humanDocuments[document.tab.id] ?? HumanDocumentState()
      switch event {
      case .edited(let revision): value.edited = revision
      case .saved(let revision):
        value.saved = revision
        value.edited = nil
      case .discarded: value.edited = nil
      }
      humanDocuments[document.tab.id] = value
      editorChanged(at: document.fileURL.path)
      guard let binding = bindings[document.tab.id] else { return }
      do {
        switch event {
        case .edited(let revision):
          try controller.observeDocument(
            workspaceID: binding.workspaceID, resourceID: binding.resourceID,
            path: document.fileURL.path, revision: revision, saved: false)
        case .saved(let revision):
          try controller.observeDocument(
            workspaceID: binding.workspaceID, resourceID: binding.resourceID,
            path: document.fileURL.path, revision: revision, saved: true)
        case .discarded:
          try controller.discardDocumentBuffer(
            workspaceID: binding.workspaceID, resourceID: binding.resourceID)
        }
      } catch { showObservationError(binding.workspaceID, error) }
    }
    document.tab.onExternalContentChange = { [weak self, weak document] revision in
      guard let self, let document, let binding = bindings[document.tab.id] else { return }
      do {
        try controller.observeExternalFileChange(
          workspaceID: binding.workspaceID, path: document.fileURL.path, revision: revision)
      } catch { showObservationError(binding.workspaceID, error) }
    }
    document.onMove = { [weak self] old, new in
      guard let self, workspace?.hasPendingRestoration != true else { return }
      editorChanged(at: old.path)
      editorChanged(at: new.path)
      do { try controller.renameResourcePaths(from: old.path, to: new.path) } catch {
        for review in workspace?.orderedReviews ?? [] {
          review.presentationModel.error = error.localizedDescription
        }
      }
    }
  }

  func documentAttached(_ document: DocumentController, to review: ReviewWorkspaceWindow) {
    bind(document, workspaceID: review.id)
    document.tab.managedPresentation = true
    if !applying { observe(review) }
  }

  private func bind(_ document: DocumentController, workspaceID: String) {
    if let binding = bindings[document.tab.id], binding.workspaceID == workspaceID { return }
    guard document.reviewWorkspace == nil || document.reviewWorkspace?.id == workspaceID else {
      return
    }
    let stored = document.reviewWorkspace?.state.drafts.first { $0.path == document.fileURL.path }?
      .resourceID
    let prior = state(workspaceID)?.changes.first {
      $0.kind == .document && $0.path == document.fileURL.path && !$0.id.hasPrefix("external-")
    }?.id
    let resourceID = prior ?? stored ?? "document-" + Self.digest(Data(document.fileURL.path.utf8))
    bindings[document.tab.id] = Binding(workspaceID: workspaceID, resourceID: resourceID)
    if prior == nil, let human = humanDocuments[document.tab.id] {
      do {
        if let saved = human.saved {
          try controller.observeDocument(
            workspaceID: workspaceID, resourceID: resourceID,
            path: document.fileURL.path, revision: saved, saved: true)
        }
        if let edited = human.edited {
          try controller.observeDocument(
            workspaceID: workspaceID, resourceID: resourceID,
            path: document.fileURL.path, revision: edited, saved: false)
        }
      } catch { showObservationError(workspaceID, error) }
    }
  }

  func documentDetached(_ document: DocumentController) {
    bindings.removeValue(forKey: document.tab.id)
    document.tab.managedPresentation = false
  }

  func documentWillClose(_ document: DocumentController) {
    editorChanged(at: document.fileURL.path)
    editorObservations.removeValue(forKey: document.tab.id)
    bindings.removeValue(forKey: document.tab.id)
    humanDocuments.removeValue(forKey: document.tab.id)
  }

  private func recordNotes(_ notes: [ReviewNote], workspaceID: String) throws {
    try controller.setAnnotations(workspaceID: workspaceID, notes: notes)
  }

  /// Accept a transition only after the latest staged revision has reached durable storage.
  func flushFeedback(in review: ReviewWorkspaceWindow) -> Bool {
    do {
      try flushFeedback(workspaceID: review.id)
      return review.presentationModel.error == nil
    } catch {
      review.presentationModel.error = error.localizedDescription
      return false
    }
  }

  private func flushFeedback(workspaceID: String) throws {
    feedbackAutosaves[workspaceID]?.cancel()
    try controller.flushWorkspaceFeedback(workspaceID: workspaceID)
  }

  private func stageFeedback(_ draft: WorkspaceFeedbackDraft, workspaceID: String) throws {
    if draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      try controller.discardFeedbackDraft(
        workspaceID: workspaceID, resourceID: "workspace-feedback", deferPersistence: true)
    } else {
      let data = try Self.encode(draft)
      try controller.observeFeedbackDraft(
        workspaceID: workspaceID, resourceID: "workspace-feedback",
        revision: Self.digest(data), kind: .feedback, path: draft.path,
        text: String(decoding: data, as: UTF8.self), deferPersistence: true)
    }
  }

  private func submit(
    in review: ReviewWorkspaceWindow, recipient: String, toCurrentOwner: Bool = false
  ) {
    guard !review.presentationModel.isSubmitting, workspace?.hasPendingClose == false else {
      return
    }
    let documents = review.drafts.map(\.document)
    guard
      !documents.contains(where: {
        $0.tab.isTerminationPending || $0.tab.isSaving || $0.tab.isTransitioning
      })
    else { return }
    review.window?.endEditing(for: nil)
    let draft = review.presentationModel.draft
    let inputRevision = review.presentationModel.inputRevision
    review.presentationModel.isSubmitting = true
    // Pause every affected editor while checking live WebKit state; do not let an earlier
    // checked editor change while another document is being inspected.
    for document in documents { document.tab.setTerminationPending(true) }
    submissionTasks[review.id] = Task { [weak self, weak review] in
      guard let self, let review else {
        for document in documents { document.tab.setTerminationPending(false) }
        return
      }
      var capturedNote: String?
      defer {
        for document in documents { document.tab.setTerminationPending(false) }
        review.presentationModel.isSubmitting = false
        if let capturedNote, !review.isClosed, !review.hasPendingClose,
          review.model?.composingNoteID == nil
        {
          review.model?.editNote(capturedNote)
        }
        submissionTasks.removeValue(forKey: review.id)
        invalidate([review.id])
      }
      do {
        // Seal the outgoing note before waiting on any Markdown editor. Later keystrokes may
        // not enter the batch while a slow document dirty-check is in flight.
        if let model = review.model {
          capturedNote = model.composingNoteID
          try await model.finishLiveComposer()
        }
        await Task.yield()
        for document in documents {
          if try await document.tab.liveDirtyState() {
            throw GitReviewError(
              message: "Save or discard edits in \(document.displayTitle) before sending feedback.")
          }
        }
        try Task.checkCancellation()
        guard !stopped, !review.isClosed, workspace?.hasPendingClose == false else {
          throw GitReviewError(message: "Submission paused while the review is closing.")
        }
        guard review.presentationModel.inputRevision == inputRevision,
          review.presentationModel.draft == draft
        else { throw GitReviewError(message: "Feedback changed. Review it before sending.") }
        if let model = review.model { try recordNotes(model.notes, workspaceID: review.id) }
        try stageFeedback(draft, workspaceID: review.id)
        guard flushFeedback(in: review) else {
          throw GitReviewError(message: review.presentationModel.error ?? "Feedback was not saved.")
        }
        guard let current = state(review.id),
          !current.changes.contains(where: { !$0.saved && !$0.acknowledged })
        else {
          throw GitReviewError(message: "Resolve the unsaved edit before sending feedback.")
        }
        let changes = current.changes.filter { !$0.acknowledged && !$0.submitted && $0.saved }
        let text = try submissionText(changes, workspaceID: review.id)
        let key = Self.digest(
          Data((recipient + "\n" + text + changes.map(\.revision).joined()).utf8))
        let submissionID =
          submissionIDs[review.id].flatMap { $0.0 == key ? $0.1 : nil } ?? UUID().uuidString
        submissionIDs[review.id] = (key, submissionID)
        let batch = try controller.submitFeedback(
          workspaceID: review.id, expectedRecipient: recipient,
          changes: changes.map(\.reference), text: text, submissionID: submissionID,
          allowCurrentOwner: toCurrentOwner)
        capturedNote = nil
        refreshDirtyPresentations()
        review.presentationModel.submittedSuccessfully(
          batch, draft: draft, inputRevision: inputRevision)
      } catch {
        review.presentationModel.notice = error.localizedDescription
        review.presentationModel.focusToken += 1
        review.presentationModel.onAnnounce?(
          "Feedback was not submitted. \(error.localizedDescription)")
      }
    }
  }

  private func submissionText(_ changes: [ReviewChange], workspaceID: String) throws -> String {
    try changes.map { change in
      if change.kind == .document {
        return
          "Human saved document edit: \(change.path ?? "")\nRevision (SHA-256): \(change.revision)\nRead the saved document before responding or changing it."
      }
      guard
        let text = controller.privateFeedbackDraft(workspaceID: workspaceID, resourceID: change.id)
      else {
        throw GitReviewError(
          message:
            "A feedback draft is unavailable; it was not silently omitted from the submission.")
      }
      if change.kind == .feedback {
        let draft = try JSONDecoder().decode(WorkspaceFeedbackDraft.self, from: Data(text.utf8))
        return "General note\(draft.path.map { " — " + $0 } ?? ""):\n\(draft.text)"
      }
      return text
    }.joined(separator: "\n\n")
  }

  private func showObservationError(_ id: String, _ error: Error) {
    workspace?.reviews[id]?.presentationModel.error = error.localizedDescription
    try? controller.blockHumanObservation(workspaceID: id, reason: error.localizedDescription)
  }

  private func state(_ id: String) -> ReviewWorkspacePublicState? {
    controller.inspect(id)
  }

  private func refreshDirtyPresentations() {
    guard let workspace else { return }
    if controller.persistenceError != lastPersistenceError {
      dirtyPresentations.formUnion(workspace.reviews.keys)
      dirtyPresentations.formUnion(controller.readyWorkspaceIDs)
      lastPersistenceError = controller.persistenceError
    }
    dirtyPresentations.formUnion(deferredPrunes.filter { !pruningHeld($0, in: workspace) })
    guard !dirtyPresentations.isEmpty else { return }
    let ids = dirtyPresentations
    dirtyPresentations.removeAll()
    for id in ids {
      let checkpoint = controller.pendingApplication(workspaceID: id)?.checkpoint.id
      if failedApplications[id]?.checkpointID != checkpoint {
        failedApplications.removeValue(forKey: id)
      }
      if prepared[id]?.application.checkpoint.id != checkpoint { prepared.removeValue(forKey: id) }
      if controller.needsPresentationCheck(id) {
        awaitingPresentation.insert(id)
        pendingBlockers[id] = controller.presentationBlocker(id)
      } else {
        awaitingPresentation.remove(id)
        pendingBlockers.removeValue(forKey: id)
      }
      pruneAcknowledgedFeedback(id, in: workspace)
      guard let review = workspace.reviews[id], let current = state(id) else {
        unsavedDocuments.removeValue(forKey: id)
        continue
      }
      didRefreshPresentation?(id)
      let feedback = review.presentationModel
      if feedback.connection != current { feedback.connection = current }
      let recipient = controller.feedbackRecipient(workspaceID: current.id)
      if feedback.recipient != recipient { feedback.recipient = recipient }
      let connected = recipient.map(controller.connectionIsActive(sessionID:)) ?? false
      if feedback.recipientConnected != connected { feedback.recipientConnected = connected }
      let submitted = controller.submittedFeedback(workspaceID: current.id)
      if feedback.submitted != submitted {
        feedback.submitted = submitted
      }
      if feedback.receipt != nil, let latest = feedback.submitted.last,
        feedback.receipt != latest.title
      {
        feedback.receipt = latest.title
      }
      let recovered = controller.recoveredAnnotations(workspaceID: current.id)
      if feedback.recoveredAnnotations != recovered { feedback.recoveredAnnotations = recovered }
      if let model = review.model {
        let canEditAnnotations = model.annotationLoadError == nil
        if feedback.canEditAnnotations != canEditAnnotations {
          feedback.canEditAnnotations = canEditAnnotations
        }
        if feedback.notes != model.notes { feedback.notes = model.notes }
        let phases = Dictionary(
          uniqueKeysWithValues: model.notes.map { note in
            let revision = (try? note.change().revision) ?? ""
            return (
              note.id,
              controller.feedbackPhase(
                workspaceID: current.id,
                reference: ReviewChangeReference(id: "annotation-" + note.id, revision: revision))
            )
          })
        if feedback.notePhases != phases { feedback.notePhases = phases }
        if model.notePhases != phases { model.notePhases = phases }
      }
      review.refreshDocumentPresentations(notify: false)
      let isWorking =
        current.ownerSessionID.flatMap { workspace.registeredSessions[$0]?.activeGeneration } != nil
      if feedback.isWorking != isWorking { feedback.isWorking = isWorking }
      let unsaved = current.changes.filter { $0.kind == .document && !$0.saved && !$0.submitted }
      unsavedDocuments[id] = unsaved.isEmpty ? nil : unsaved
      let unavailableEdits = Set(unsaved.filter(canDiscardUnavailableEdit).map(\.reference))
      if feedback.unavailableEdits != unavailableEdits {
        feedback.unavailableEdits = unavailableEdits
      }
      let canSubmit =
        current.changes.contains { !$0.acknowledged && !$0.submitted && $0.saved }
        && !current.changes.contains { !$0.acknowledged && !$0.saved }
        && !review.drafts.contains {
          $0.document.tab.hasUnsavedEdits || $0.document.tab.isSaving
            || $0.document.tab.editConflict
            || $0.document.tab.identityConflict != nil || $0.document.tab.isTransitioning
        }
      if feedback.canSubmit != canSubmit { feedback.canSubmit = canSubmit }
      if let error = controller.persistenceError, feedback.error != error { feedback.error = error }
      let recovery = recovery(for: current, in: review)
      if feedback.recovery != recovery { feedback.recovery = recovery }
      if let session = current.ownerSessionID, current.ownerActive {
        for draft in review.drafts where draft.document.tab.associatedSessionID != session {
          draft.document.tab.associate(withSessionID: session, activityActive: isWorking)
        }
      }
    }
  }

  private func pruningHeld(_ id: String, in workspace: WorkspaceController) -> Bool {
    let review = workspace.reviews[id]
    return workspace.hasPendingClose || workspace.hasPendingRestoration || review?.isClosing == true
      || review?.presentationModel.isSubmitting == true || review?.hasOpenFeedbackEditor == true
  }

  private func pruneAcknowledgedFeedback(_ id: String, in workspace: WorkspaceController) {
    guard !pruningHeld(id, in: workspace) else {
      deferredPrunes.insert(id)
      return
    }
    deferredPrunes.remove(id)
    let review = workspace.reviews[id]
    guard review?.model?.annotationLoadError == nil else { return }
    do {
      // A receipt or acknowledgment invalidates its workspace even if no window remains.
      let removed = try controller.pruneAcknowledgedFeedback(workspaceID: id)
      if !removed.isEmpty { review?.model?.dropPrunedNotes(removed) }
    } catch {
      review?.presentationModel.error = error.localizedDescription
    }
  }

  private func recovery(for current: ReviewWorkspacePublicState, in review: ReviewWorkspaceWindow)
    -> [WorkspaceRecovery]
  {
    let feedback = review.presentationModel
    var values: [WorkspaceRecovery] = []
    if let error = feedback.error {
      values.append(
        WorkspaceRecovery(
          id: "persistence", actor: .you, message: "Review data could not be saved.",
          tone: .negative, detail: error, action: .retrySaving))
    }
    if let failure = failedApplications[review.id],
      failure.checkpointID == current.pendingCheckpointID
    {
      values.append(
        WorkspaceRecovery(
          id: "preparation", actor: .you,
          message: "The review update could not be prepared. Your current view is kept.",
          tone: .negative, detail: failure.message, action: .retryUpdate))
    } else if let notice = feedback.notice {
      values.append(
        WorkspaceRecovery(
          id: "notice", actor: .you, message: notice, tone: .negative, action: .feedback))
    }
    let pending = current.changes.filter { !$0.acknowledged }
    let hasSubmitted = pending.contains { $0.saved && $0.submitted }
    let hasSavedEdits = pending.contains { $0.saved && !$0.submitted && $0.kind == .document }
    let hasPrivateDrafts = pending.contains { !$0.submitted && $0.kind != .document }
    if !current.ownerActive && (current.pendingReady || !pending.isEmpty) {
      values.append(
        WorkspaceRecovery(
          id: "owner", actor: .pi,
          message: "Pi is disconnected. Feedback is retained for its original recipient.",
          tone: .attention,
          action: hasPrivateDrafts
            ? .feedback : hasSubmitted ? .submitted : hasSavedEdits ? .savedEdits : .none,
          prominent: true))
    }
    for document in feedback.documents
    where document.unsaved || document.conflicted || (current.pendingReady && document.editing) {
      values.append(
        WorkspaceRecovery(
          id: document.path, actor: .you,
          message: document.conflicted
            ? "Resolve the saved-file conflict in \(document.title) before sending."
            : document.unsaved
              ? "Save or discard edits in \(document.title) before sending."
              : "Finish editing \(document.title) before the update can replace this view.",
          tone: .attention, action: .editor(document.path),
          prominent: !document.unsaved && !document.conflicted))
    }
    if pending.contains(where: { !$0.saved }), !feedback.documents.contains(where: \.unsaved) {
      values.append(
        WorkspaceRecovery(
          id: "unavailable-edit", actor: .you,
          message: "An unavailable unsaved edit still protects this review.", tone: .attention,
          action: .feedback))
    }
    if hasPrivateDrafts {
      values.append(
        WorkspaceRecovery(
          id: "private-drafts", actor: .you,
          message:
            "Private feedback is not submitted. Review and send it, or explicitly remove the draft.",
          tone: .neutral, action: .feedback))
    }
    if hasSubmitted {
      values.append(
        WorkspaceRecovery(
          id: "acknowledgment", actor: .pi,
          message: "Waiting for Pi to process and acknowledge your submitted feedback.",
          tone: .progress, action: .submitted))
    }
    if hasSavedEdits {
      values.append(
        WorkspaceRecovery(
          id: "saved-revisions", actor: .pi,
          message: "Waiting for Pi to process and acknowledge your saved document revisions.",
          tone: .progress,
          detail:
            "Saved document revisions may be read and acknowledged directly, without a feedback submission.",
          action: .savedEdits))
    }
    if current.pendingReady, values.isEmpty {
      if feedback.focusedEditor != nil || feedback.isSubmitting {
        values.append(
          WorkspaceRecovery(
            id: "composition", actor: .you,
            message: "The update waits while feedback is being edited or saved.",
            tone: .attention, prominent: true))
      } else if let reason = controller.updateBlocker(workspaceID: current.id) {
        let (actor, tone): (WorkspaceRecovery.Actor, WorkspaceTone) =
          switch reason.kind {
          case .reconnect, .restage: (.pi, .attention)
          case .human: (.you, .attention)
          case .failure: (.you, .negative)
          case .interaction: (.automatic, .progress)
          }
        values.append(
          WorkspaceRecovery(
            id: "held-update", actor: actor,
            message: reason.kind == .interaction
              ? "Pi update ready · shows when the review is idle" : reason.message,
            tone: tone, detail: reason.kind == .interaction ? reason.message : nil,
            prominent: true))
      }
    }
    return values
  }

  private func canDiscardUnavailableEdit(_ change: ReviewChange) -> Bool {
    guard change.kind == .document, !change.saved, !change.submitted else { return false }
    return
      !(workspace?.controllers.contains { document in
        document.fileURL.path == change.path
          && (document.tab.hasUnsavedEdits
            || document.tab.displayMode == .edit || document.tab.isTransitioning
            || document.tab.isSaving
            || humanDocuments[document.tab.id]?.edited != nil)
      } ?? false)
  }

  private func presentationBlocker(_ id: String) -> ReviewUpdateBlocker? {
    guard let workspace else {
      return ReviewUpdateBlocker(.failure, "Viewer workspace is unavailable.")
    }
    if workspace.hasPendingClose {
      return ReviewUpdateBlocker(.human, "A close operation is pending.")
    }
    if let failed = failedApplications[id],
      controller.pendingApplication(workspaceID: id)?.checkpoint.id == failed.checkpointID
    {
      return ReviewUpdateBlocker(
        .failure,
        "Review update failed: \(failed.message). Retry the update or present a new checkpoint.")
    }
    for document in workspace.controllers where bindings[document.tab.id]?.workspaceID == id {
      if document.tab.displayMode == .edit || document.tab.isSaving || document.tab.isTransitioning
      {
        return ReviewUpdateBlocker(.human, "A Markdown editor is active.")
      }
    }
    if workspace.reviews[id]?.model?.isLoading == true,
      let pending = controller.pendingApplication(workspaceID: id),
      pending.suppliedComparison != nil || controller.comparisonToPrepare(pending) != nil
    {
      // A GUI choice commits at installation. Don't race it with a checkpoint that may change
      // its base, unseen marker, or follow mode while it is reading.
      return ReviewUpdateBlocker(.interaction, "Waiting for the comparison to finish loading.")
    }
    let windowBlocker = workspace.reviews[id]?.automaticUpdateBlocker(now: clock())
    if let windowBlocker, windowBlocker.kind != .interaction { return windowBlocker }
    if let review = workspace.reviews[id], let selected = review.selectedDocument,
      let pending = controller.pendingApplication(workspaceID: id)
    {
      let removing = Set((pending.checkpoint.remove ?? []) + (pending.checkpoint.detach ?? []))
      if selected.tab.hasPendingPresentation || removing.contains(selected.fileURL.path),
        !review.canSelectAutomatically(now: clock())
      {
        return ReviewUpdateBlocker(
          .interaction, "Waiting for one minute of inactivity in the document review.")
      }
    }
    if let pending = controller.pendingApplication(workspaceID: id),
      pending.checkpoint.focus == true, let blocker = workspace.reviewFocusBlocker(for: id)
    {
      return blocker
    }
    return windowBlocker
  }

  private func validate(_ application: AgentReviewApplication) throws {
    guard let workspace else { throw GitReviewError(message: "Viewer workspace is unavailable.") }
    if workspace.hasPendingClose { throw GitReviewError(message: "A close operation is pending.") }
    for attachment in application.drafts {
      if let document = workspace.controllers.first(where: { $0.fileURL.path == attachment.path }),
        let owner = document.reviewWorkspace, owner.id != application.workspaceID
      {
        throw GitReviewError(
          message: "Draft is already attached to \(owner.workspaceTitle). Detach it there first.")
      }
    }
    if let review = workspace.reviews[application.workspaceID],
      review.state.drafts.map(Self.attachment) != application.baseDrafts
    {
      throw GitReviewError(message: "Workspace attachments changed after staging; stage again.")
    }
  }

  func sessionActivityChanged(_ sessionID: String) {
    invalidate(controller.ownedWorkspaceIDs(session: sessionID))
  }

  private func invalidate(_ ids: Set<String>) {
    guard !stopped else { return }
    dirtyPresentations.formUnion(ids)
    guard automaticUpdates else {
      refreshDirtyPresentations()
      return
    }
    // Lease reconciliation must keep ticking even without pending reviews: a registered Pi
    // session can still have an activeGeneration whose connection expires.
    if timer == nil {
      let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
        Task { @MainActor [weak self] in await self?.processReadyReviews() }
      }
      self.timer = timer
      RunLoop.main.add(timer, forMode: .common)
    }
    guard tickTask == nil else { return }
    tickTask = Task { [weak self] in
      await Task.yield()
      guard let self else { return }
      tickTask = nil
      await processReadyReviews()
    }
  }

  func processReadyReviews() async {
    guard !stopped, workspace?.hasPendingRestoration != true else { return }
    dirtyPresentations.formUnion(controller.reconcileLeaseDeadlines(at: clock()))
    workspace?.reconcileSessionActivity(using: controller)
    if !changedEditorPaths.isEmpty {
      for (id, changes) in unsavedDocuments where !dirtyPresentations.contains(id) {
        guard changes.contains(where: { $0.path.map(changedEditorPaths.contains) == true }) else {
          continue
        }
        let unavailable = Set(changes.filter(canDiscardUnavailableEdit).map(\.reference))
        if workspace?.reviews[id]?.presentationModel.unavailableEdits != unavailable {
          dirtyPresentations.insert(id)
        }
      }
      changedEditorPaths.removeAll()
    }
    // Expiry and delivery to open windows must not wait behind suspended Git preparation.
    refreshDirtyPresentations()
    guard !processing else { return }
    processing = true
    defer { processing = false }
    var candidates: [String] = []
    for id in awaitingPresentation.sorted() {
      let blocker = controller.presentationBlocker(id)
      if pendingBlockers[id] != blocker {
        pendingBlockers[id] = blocker
        dirtyPresentations.insert(id)
      }
      if blocker == nil { candidates.append(id) }
    }
    refreshDirtyPresentations()
    for id in candidates {
      guard let current = state(id) else { continue }
      do {
        guard let application = try controller.readyApplication(workspaceID: id) else {
          continue
        }
        var ready: RepositoryReviewPreparedState?
        let request = controller.comparisonToPrepare(application)
        if let request, let root = current.root {
          if let cached = prepared[current.id], cached.application == application,
            cached.request == request
          {
            ready = cached.state
          } else {
            let immutable = application.suppliedComparison?.provisional == false
            let watchesChanges =
              workspace?.reviews[current.id]?.model?.autoRefreshEnabled ?? automaticUpdates
            let fingerprint = watchesChanges && !immutable
            let task = Task.detached(priority: .userInitiated) {
              try RepositoryReviewModel.prepareComparison(
                repository: GitReviewRepository(root: URL(fileURLWithPath: root)),
                selection: request.selection, endpoints: request.endpoints, base: request.base,
                fingerprint: fingerprint)
            }
            preparationTask = task
            ready = try await task.value
            preparationTask = nil
            guard !stopped, !Task.isCancelled else { return }
            // Never reuse mutable bytes after a hold or a failed commit. Only immutable
            // checkpoints can keep their preparation for another attempt.
            if immutable, let ready {
              if prepared.count >= 2, prepared[current.id] == nil,
                let oldest = prepared.keys.sorted().first
              {
                prepared.removeValue(forKey: oldest)
              }
              prepared[current.id] = (application, request, ready)
            }
          }
        }
        guard try controller.readyApplication(workspaceID: current.id) == application,
          controller.comparisonToPrepare(application) == request
        else { continue }
        guard let workspace else { return }
        applying = true
        workspace.beginStateChange()
        defer {
          applying = false
          workspace.endStateChange()
        }
        let maySelect = workspace.reviews[current.id]?.canSelectAutomatically(now: clock()) ?? true
        let initial =
          application.suppliedComparison == nil
          ? ready.map { AgentReviewResolvedComparison($0.preparation.comparison) } : nil
        guard
          try controller.markApplied(
            application, retainingSelection: !maySelect, initialComparison: initial)
        else {
          continue
        }
        apply(application, state: current, prepared: ready, maySelect: maySelect, in: workspace)
        prepared.removeValue(forKey: current.id)
      } catch {
        preparationTask = nil
        if let checkpointID = current.pendingCheckpointID {
          failedApplications[current.id] = (checkpointID, error.localizedDescription)
        }
        workspace?.reviews[current.id]?.presentationModel.notice = error.localizedDescription
        dirtyPresentations.insert(current.id)
      }
    }
    refreshDirtyPresentations()
  }

  private func apply(
    _ application: AgentReviewApplication, state current: ReviewWorkspacePublicState,
    prepared: RepositoryReviewPreparedState?, maySelect: Bool, in workspace: WorkspaceController
  ) {
    let review = workspace.openWorkspace(
      controller.presentation(workspaceID: current.id)!,
      repository: current.root.map { GitReviewRepository(root: URL(fileURLWithPath: $0)) })
    applyCommittedTarget(to: review)
    let priorSelection = review.state.selectedDraftPath
    for path in application.checkpoint.remove ?? [] {
      if let document = review.drafts.first(where: { $0.document.fileURL.path == path })?.document {
        document.finishClosing()
      } else {
        review.removeUnavailableAttachment(path: path)
      }
    }
    for path in application.checkpoint.detach ?? [] {
      if let document = review.drafts.first(where: { $0.document.fileURL.path == path })?.document {
        workspace.detachDraft(document, focus: false)
      } else {
        review.removeUnavailableAttachment(path: path)
      }
    }
    // Demote before promoting so the single-body invariant holds throughout presentation updates.
    for attachment in application.drafts where attachment.role == .draft {
      review.setAttachmentRole(path: attachment.path, role: .draft)
    }
    for attachment in application.drafts {
      if review.drafts.contains(where: { $0.document.fileURL.path == attachment.path }) {
        review.setAttachmentRole(path: attachment.path, role: attachment.role)
      } else {
        if let saved = controller.presentation(workspaceID: current.id)?.drafts.first(where: {
          $0.path == attachment.path
        }) {
          review.state.attach(saved)
        }
        do {
          try workspace.attachDraft(
            URL(fileURLWithPath: attachment.path), to: review, role: attachment.role, focus: false)
        } catch {
          review.showUnavailableAttachment(
            ReviewDraftSession(path: attachment.path, role: attachment.role),
            error: error.localizedDescription)
        }
      }
    }
    review.setAttachmentOrder(application.drafts.map(\.path))
    review.setTitle(application.checkpoint.title ?? current.title)
    review.presentationModel.notice = nil
    if let resolved = application.suppliedComparison {
      review.model?.receiveAgentComparison(
        resolved, prepared: prepared,
        preference: controller.comparisonPreference(workspaceID: current.id))
    } else if let prepared {
      review.model?.applyPreparedComparison(
        prepared, selection: prepared.preparation.comparison.selection)
    }
    for draft in review.drafts { draft.document.tab.revealPendingPresentation() }
    if maySelect {
      let selected =
        application.checkpoint.selected
        ?? (current.root == nil ? application.drafts.first?.path : "code")
      review.selectDraft(path: selected == "code" ? nil : selected)
    } else {
      review.selectDraft(path: priorSelection)
    }
    if application.checkpoint.focus == true { workspace.focusReview(review) }
    observe(review)
  }

  private static func attachment(_ draft: ReviewDraftSession) -> ReviewAttachment {
    ReviewAttachment(path: draft.path, role: draft.role, unavailableReason: draft.unavailableReason)
  }
  private static func encode<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(value)
  }
  private static func digest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }
}
