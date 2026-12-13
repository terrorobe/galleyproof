import AppKit
import XCTest

@testable import GalleyProof

@MainActor
final class AnnotationPersistenceTests: XCTestCase {
  func testPreferenceWriteFailureDoesNotLoseAnAnnotationOnRestart() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let review = try await f.open()
    let model = try XCTUnwrap(review.model)
    let preferences = f.metadata.url(for: f.git.root.path)
    let oldPreferences = try Data(contentsOf: preferences)
    try FileManager.default.removeItem(at: preferences)
    try FileManager.default.createDirectory(at: preferences, withIntermediateDirectories: false)
    let note = f.note("Saved in the ledger")
    let before = f.fault.writes
    model.notes = [note]
    XCTAssertEqual(f.fault.writes, before + 1)
    model.save()
    XCTAssertNotNil(model.persistenceError)
    XCTAssertNil(review.presentationModel.error)
    XCTAssertTrue(review.confirmClosing())
    let restored = try await f.restart(preferences: oldPreferences)
    XCTAssertEqual(restored.model?.notes, [note])
    XCTAssertEqual(
      f.latest.reviewBridge.controller.privateFeedbackDraft(
        workspaceID: review.id, resourceID: note.resourceID), note.feedbackText)
    XCTAssertNil(restored.presentationModel.error)
  }

  func testUnreadablePreferencesDoNotEraseCanonicalAnnotations() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let review = try await f.open()
    let note = f.note("Private text survives a broken preferences file")
    review.model?.notes = [note]
    let restored = try await f.restart(preferences: Data("broken JSON".utf8))
    XCTAssertNotNil(restored.model?.persistenceError)
    XCTAssertNil(restored.model?.annotationLoadError)
    XCTAssertEqual(restored.model?.notes, [note])
    XCTAssertTrue(restored.presentationModel.canEditAnnotations)
    XCTAssertNil(restored.presentationModel.error)
    let publicData = try JSONEncoder().encode(f.latest.reviewBridge.controller.inspect())
    XCTAssertFalse(String(decoding: publicData, as: UTF8.self).contains(note.body))
  }

  func testFailedLedgerWriteKeepsLiveInputAndRequiresRetryBeforeClose() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let review = try await f.open()
    let note = f.note("Do not hide failed input")
    f.fault.fail = true
    review.model?.notes = [note]
    XCTAssertEqual(review.model?.notes, [note])
    XCTAssertNotNil(review.presentationModel.error)
    XCTAssertFalse(review.confirmClosing())
    XCTAssertEqual(
      f.latest.reviewBridge.controller.privateFeedbackDraft(
        workspaceID: review.id, resourceID: note.resourceID), note.feedbackText)
    f.fault.fail = false
    review.presentationModel.onRetry?()
    XCTAssertNil(review.presentationModel.error)
    XCTAssertEqual(review.model?.notes, [note])
    let restored = try await f.restart(
      preferences: try Data(contentsOf: f.metadata.url(for: review.id)))
    XCTAssertEqual(restored.model?.notes, [note])
  }

  func testLegacyDisagreementRetainsBothDraftsWithoutChangingOriginalReference() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let old = f.note("Metadata copy")
    var ledger = old
    ledger.body = "Ledger copy after metadata save failed"
    try f.seedLegacy(metadata: [old], ledger: [ledger])
    let review = try await f.open()
    let recovered = try XCTUnwrap(review.presentationModel.recoveredAnnotations.first)
    XCTAssertEqual(recovered.change.reference, try ledger.change().reference)
    XCTAssertEqual(recovered.text, ledger.feedbackText)
    let imported = try XCTUnwrap(review.model?.notes.first)
    XCTAssertEqual(imported.body, old.body)
    XCTAssertEqual(imported.location, old.location)
    XCTAssertNotEqual(imported.id, old.id)
    XCTAssertEqual(try f.metadata.load(root: review.id).notes, [])
    let state = try f.agent.load(profile: ViewerProfile.name ?? "default", now: Date())
    XCTAssertEqual(state.workspaces[review.id]?.annotations, [imported])
    let reopened = try await f.restart(
      preferences: try Data(contentsOf: f.metadata.url(for: review.id)))
    XCTAssertEqual(reopened.model?.notes, [imported])
    XCTAssertEqual(reopened.presentationModel.recoveredAnnotations, [recovered])

    try f.claim(f.latest.reviewBridge.controller)
    reopened.presentationModel.submit()
    try await f.wait { !reopened.presentationModel.isSubmitting }
    let batch = try XCTUnwrap(reopened.presentationModel.batches.first)
    XCTAssertTrue(batch.text.contains(ledger.feedbackText))
    XCTAssertTrue(batch.text.contains(imported.feedbackText))
    XCTAssertTrue(batch.changes.contains { $0.reference == recovered.change.reference })
    XCTAssertTrue(reopened.presentationModel.recoveredAnnotations.isEmpty)
  }

  func testLegacyImportPreservesByteDistinctPrivateTextEvenAtTheSameReference() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let metadata = f.note("\u{e9}")
    var retained = metadata
    retained.body = "e\u{301}"
    try f.seedLegacy(metadata: [metadata], ledger: [metadata])
    var state = try f.agent.load(profile: ViewerProfile.name ?? "default", now: Date())
    state.privateDrafts[f.git.root.path]?[metadata.resourceID] = retained.feedbackText
    try f.agent.save(state)
    let review = try await f.open()
    let imported = try XCTUnwrap(review.model?.notes.first)
    let recovered = try XCTUnwrap(review.presentationModel.recoveredAnnotations.first)
    XCTAssertNotEqual(imported.id, metadata.id)
    XCTAssertEqual(Data(imported.body.utf8), Data(metadata.body.utf8))
    XCTAssertEqual(Data(recovered.text.utf8), Data(retained.feedbackText.utf8))
    XCTAssertEqual(recovered.change.reference, try metadata.change().reference)
  }

  func testLegacyMatchingCopiesImportWithoutResubmittingAcknowledgedAnnotations() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let note = f.note("Already processed")
    let controller = try f.seedLegacy(metadata: [note], ledger: [note])
    try f.claim(controller)
    let owner = try XCTUnwrap(
      controller.publicState(sessionID: "session", clientID: "client").workspaces.first)
    let batch = try controller.submitFeedback(
      workspaceID: owner.id, expectedRecipient: "session",
      changes: [try note.change().reference], text: note.feedbackText)
    _ = try f.send(controller, .receipt(batchID: batch.id))
    _ = try f.send(
      controller,
      .acknowledge(
        workspaceID: owner.id, epoch: try XCTUnwrap(owner.epoch),
        changes: batch.changes.map(\.reference)))
    // A fully acknowledged batch and its unchanged note are pruned when the review opens; the
    // note is never resubmitted or recovered as a duplicate.
    let review = try await f.open()
    try await f.wait { review.model?.notes.isEmpty == true }
    XCTAssertTrue(review.presentationModel.recoveredAnnotations.isEmpty)
    XCTAssertFalse(review.presentationModel.canSubmit)
    XCTAssertTrue(review.presentationModel.batches.isEmpty)
  }

  func testLegacySubmittedNoteKeepsItsEncodedRevisionAndBatchOnRestore() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    // Frozen pre-raw-digest encoding: oldDigest, oldPath, object IDs and modes were absent.
    let data = Data(
      """
      {"body":"Previously sent","end":1,"id":"old-note","kind":"change","location":{
        "contentDigest":"ec40821a763fec5331b11682310bff13f79cb0e12b972c89e35f903635b8ea5c",
        "file":{"isUntracked":false,"path":"file.swift","status":"A"},
        "newDigest":"d59f767a54e9c72e2328574fe3e6d506d56e35778604fa21ef4792110fb2e9c9",
        "newEndpoint":{"kind":"commit","label":"Tip","revision":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},
        "oldEndpoint":{"kind":"empty","label":"Empty tree"}},"side":"additions","start":1}
      """.utf8)
    let note = try JSONDecoder().decode(ReviewNote.self, from: data)
    let reference = ReviewChangeReference(
      id: "annotation-old-note",
      revision: "8adcaa160d77dcf6e82e84b7f82abc1a8acb3ba17fb9cc0cdd0645e02f918f35")
    XCTAssertEqual(try note.change().reference, reference)
    let controller = try f.seedLegacy(metadata: [note], ledger: [note])
    try f.claim(controller)
    let sent = try controller.submitFeedback(
      workspaceID: f.git.root.path, expectedRecipient: "session", changes: [reference],
      text: note.feedbackText)
    let restored = try await f.open()
    let retained = try XCTUnwrap(restored.model?.notes.first)
    XCTAssertEqual(try retained.change().reference, reference)
    XCTAssertEqual(restored.presentationModel.batches, [sent])
    XCTAssertFalse(restored.presentationModel.canSubmit)
    XCTAssertTrue(restored.presentationModel.recoveredAnnotations.isEmpty)
  }

  func testUnreadableLegacyMetadataRetainsLedgerTextUntilExplicitRecovery() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let note = f.note("Recover even when metadata cannot load")
    try f.seedLegacy(metadata: [note], ledger: [note])
    try Data("broken JSON".utf8).write(to: f.metadata.url(for: f.git.root.path))
    let review = try await f.open()
    XCTAssertNotNil(review.model?.annotationLoadError)
    XCTAssertNotNil(review.presentationModel.error)
    XCTAssertFalse(review.presentationModel.canEditAnnotations)
    XCTAssertEqual(review.presentationModel.recoveredAnnotations.first?.text, note.feedbackText)
    XCTAssertEqual(
      f.latest.reviewBridge.controller.privateFeedbackDraft(
        workspaceID: review.id, resourceID: note.resourceID), note.feedbackText)
    var metadata = ReviewMetadata()
    metadata.notes = [note]
    try f.metadata.save(metadata, root: review.id)
    review.presentationModel.onRetry?()
    XCTAssertNil(review.model?.annotationLoadError)
    XCTAssertNil(review.presentationModel.error)
    XCTAssertEqual(review.model?.notes, [note])
    XCTAssertTrue(review.presentationModel.recoveredAnnotations.isEmpty)
  }

  func testExplicitRemovalCannotBeResurrectedByStalePreferenceNotes() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let note = f.note("Remove explicitly")
    try f.seedLegacy(metadata: [note], ledger: [note])
    let stalePreferences = try Data(contentsOf: f.metadata.url(for: f.git.root.path))
    let review = try await f.open()
    review.presentationModel.removeNote(note.id)
    XCTAssertEqual(review.model?.notes, [note])
    XCTAssertEqual(review.presentationModel.removalCandidate, .note(note))
    review.presentationModel.confirmRemoval()
    XCTAssertTrue(review.model?.notes.isEmpty == true)
    let restored = try await f.restart(preferences: stalePreferences)
    XCTAssertTrue(restored.model?.notes.isEmpty == true)
    XCTAssertTrue(restored.presentationModel.pendingChanges.isEmpty)
  }

  @MainActor
  private final class Fixture {
    final class Fault {
      var fail = false
      var writes = 0
    }
    let git: GitReviewFixture
    let metadata: ReviewMetadataStore
    let agent: AgentReviewStore
    let fault = Fault()
    private var workspaces: [WorkspaceController] = []
    var latest: WorkspaceController { workspaces.last! }

    init() throws {
      git = try GitReviewFixture()
      try git.write("file.swift", "let n = 1\n")
      try git.commit("Base")
      try git.write("file.swift", "let n = 2\n")
      metadata = ReviewMetadataStore(directory: git.root.appendingPathComponent(".git/annotations"))
      let fault = fault
      agent = AgentReviewStore(fileURL: metadata.agentStateURL) { _ in
        if fault.fail { throw AgentReviewError(message: "Injected ledger write failure") }
        fault.writes += 1
      }
    }

    func note(_ body: String) -> ReviewNote {
      ReviewNote(
        id: "note",
        location: ReviewLocation(
          file: GitReviewFile(path: "file.swift", oldPath: nil, status: "M"),
          oldEndpoint: GitReviewEndpoint(kind: .index, revision: nil, label: "Index"),
          newEndpoint: GitReviewEndpoint(kind: .workingTree, revision: nil, label: "Working tree"),
          contentDigest: "content"), side: "additions", start: 1, end: 1, body: body)
    }

    func open(metadata: ReviewMetadataStore? = nil, agent: AgentReviewStore? = nil) async throws
      -> ReviewWorkspaceWindow
    {
      let workspace = WorkspaceController(
        suppressWindowPresentation: true,
        reviewStore: metadata ?? self.metadata, agentStore: agent ?? self.agent)
      workspaces.append(workspace)
      let review = try await workspace.openReview(git.root, focus: false)
      try await wait { review.model?.isLoading == false && review.model?.isLoadingFile == false }
      return review
    }

    func restart(preferences: Data) async throws -> ReviewWorkspaceWindow {
      workspaces.removeLast().closeAllForShutdown()
      let directory = git.root.appendingPathComponent(".git/restart-" + UUID().uuidString)
      let metadata = ReviewMetadataStore(directory: directory)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try preferences.write(to: metadata.url(for: git.root.path))
      let store = AgentReviewStore(fileURL: agent.fileURL)
      return try await open(metadata: metadata, agent: store)
    }

    @discardableResult
    func seedLegacy(metadata notes: [ReviewNote], ledger: [ReviewNote]) throws
      -> AgentReviewController
    {
      var preferences = ReviewMetadata()
      preferences.notes = notes
      try metadata.save(preferences, root: git.root.path)
      let controller = AgentReviewController(store: agent)
      try controller.observeWorkspace(
        workspaceID: git.root.path, drafts: [], isOpen: true, root: git.root.path)
      for note in ledger {
        try controller.observeFeedbackDraft(
          workspaceID: git.root.path, resourceID: note.resourceID,
          revision: note.change().revision, kind: .annotation, path: note.location.file.path,
          text: note.feedbackText)
      }
      return controller
    }

    func claim(_ controller: AgentReviewController) throws {
      _ = try send(controller, .heartbeat(interactive: true, cwd: git.root.path))
      _ = try send(controller, .claim(workspaceID: git.root.path))
    }
    func send(_ controller: AgentReviewController, _ operation: ReviewControlOperation) throws
      -> ReviewControlResult
    {
      try controller.perform(
        ControlRequest(
          command: .review, sessionID: "session",
          protocolVersion: ControlEndpoint.protocolVersion, clientID: "client",
          requestID: UUID().uuidString, review: operation))
    }
    func wait(_ predicate: () -> Bool) async throws {
      for _ in 0..<200 {
        if predicate() { return }
        try await Task.sleep(for: .milliseconds(20))
      }
      XCTFail("Timed out waiting for fixture")
    }
    func dispose() {
      fault.fail = false
      for workspace in workspaces {
        try? workspace.reviewBridge.controller.retryPersistence()
        for review in workspace.orderedReviews { review.presentationModel.error = nil }
        workspace.closeAllForShutdown()
      }
      git.remove()
    }
  }
}
