import AppKit

/// Serializes draft, workspace, and application closure. Hosts supply prompts and final teardown.
@MainActor
final class CloseCoordinator {
  private(set) var active: CloseTransaction?
  var onPendingChange: ((Bool) -> Void)?
  var flushFeedback: ((Set<String>) -> Bool)?
  var isPending: Bool { active != nil }

  func begin(
    documents: [DocumentController], workspaceIDs: Set<String> = [],
    noteEditors: [RepositoryReviewModel] = []
  ) -> CloseTransaction? {
    guard active == nil,
      !documents.contains(where: { $0.isClosed || $0.tab.isSaving || $0.tab.isTransitioning })
    else { return nil }
    let transaction = CloseTransaction(
      documents: documents, workspaceIDs: workspaceIDs, noteEditors: noteEditors,
      flushFeedback: flushFeedback)
    active = transaction
    for document in documents { document.tab.setTerminationPending(true) }
    onPendingChange?(true)
    return transaction
  }

  func end(_ transaction: CloseTransaction) {
    guard active === transaction else { return }
    active = nil
    for document in transaction.documents where !document.isClosed {
      document.tab.setTerminationPending(false)
    }
    transaction.resumeCapturedNotes()
    onPendingChange?(false)
  }

  func request(
    documents: [DocumentController], workspaceIDs: Set<String> = [],
    noteEditors: [RepositoryReviewModel] = [],
    confirm: @escaping () -> Bool = { true }, commit: @escaping () -> Bool = { true },
    finish: @escaping () -> Void
  ) {
    guard
      let transaction = begin(
        documents: documents, workspaceIDs: workspaceIDs, noteEditors: noteEditors)
    else { return }
    if transaction.isPrepared {
      if confirm(), transaction.commit(accept: commit) { finish() }
      end(transaction)
      return
    }
    Task {
      if await transaction.prepare(decide: { await $0.promptForClose() }), confirm() {
        if transaction.commit(accept: commit) { finish() }
      } else {
        transaction.failedDocument?.focus()
      }
      end(transaction)
    }
  }
}

@MainActor
final class CloseTransaction {
  let documents: [DocumentController]
  let workspaceIDs: Set<String>
  private(set) var isPrepared: Bool
  private(set) var failedDocument: DocumentController?
  private var decisions: [(DocumentController, DocumentController.CloseDecision)] = []
  private var didPrepare = false
  private let noteEditors: [RepositoryReviewModel]
  private let flushFeedback: ((Set<String>) -> Bool)?
  private var capturedNotes: [(RepositoryReviewModel, String)] = []

  var dirtyDocuments: [DocumentController] { documents.filter { $0.tab.hasUnsavedEdits } }

  fileprivate init(
    documents: [DocumentController], workspaceIDs: Set<String>,
    noteEditors: [RepositoryReviewModel],
    flushFeedback: ((Set<String>) -> Bool)?
  ) {
    self.flushFeedback = flushFeedback
    self.documents = documents
    self.workspaceIDs = workspaceIDs
    self.noteEditors = noteEditors.filter { $0.composingNoteID != nil }
    isPrepared =
      self.noteEditors.isEmpty
      && !documents.contains { $0.tab.displayMode == .edit || $0.tab.hasUnsavedEdits }
  }

  /// Capture every editor and collect every decision before saving. Discards remain deferred
  /// until all saves and the host's final checks succeed; cancellation never retires a buffer.
  func prepare(decide: (DocumentController) async -> DocumentController.CloseDecision) async -> Bool
  {
    guard !didPrepare else { return false }
    didPrepare = true
    isPrepared = false
    do {
      for editor in noteEditors {
        guard let id = editor.composingNoteID else { continue }
        try await editor.finishLiveComposer()
        capturedNotes.append((editor, id))
      }
    } catch { return false }
    for document in documents {
      guard await document.tab.prepareEditorForClose() else {
        failedDocument = document
        return false
      }
    }
    for document in dirtyDocuments {
      let decision = await decide(document)
      guard decision != .cancel else { return false }
      decisions.append((document, decision))
    }
    for (document, decision) in decisions where decision == .save {
      guard await document.tab.saveEdits() else {
        failedDocument = document
        return false
      }
    }
    isPrepared = true
    return true
  }

  /// The host's fallible durable acceptance runs only after every prompt/save/final check.
  /// Failure leaves all deferred discards and editor identities untouched.
  func commit(accept: () -> Bool = { true }) -> Bool {
    precondition(isPrepared)
    let affected = workspaceIDs.union(documents.compactMap { $0.reviewWorkspace?.id })
    guard flushFeedback?(affected) != false, accept() else { return false }
    commitDiscards()
    return true
  }

  fileprivate func resumeCapturedNotes() {
    for (editor, id) in capturedNotes where editor.composingNoteID == nil { editor.editNote(id) }
    capturedNotes.removeAll()
  }

  func commitDiscards() {
    precondition(isPrepared)
    capturedNotes.removeAll()
    for (document, decision) in decisions where decision == .discard { document.tab.discardEdits() }
    isPrepared = false
  }
}
