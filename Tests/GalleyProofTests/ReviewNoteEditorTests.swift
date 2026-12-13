import AppKit
import WebKit
import XCTest

@testable import GalleyProof

@MainActor
final class ReviewNoteEditorTests: XCTestCase {
  private typealias Fixture = WorkspaceReviewBridgeTests.Fixture

  func testSendUsesFinalTextareaAndExactRevision() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let (review, model) = try await open(f)
    let feedback = review.presentationModel
    feedback.showDrafts()
    model.addNote()
    try await waitForTextarea(model)
    let before = "caf\u{e9}"
    let final = "cafe\u{301}"
    try await type(before, in: model)
    try await waitUntil { feedback.submissionEnabled && equalUTF8(model.notes.first?.body, before) }
    let previous = try XCTUnwrap(model.notes.first).change().reference
    // No input message: only the live textarea has the normalization-only final revision.
    try await type(final, in: model, postInput: false)
    let captured =
      try await script(model, "return document.querySelector('.review-composer textarea').value")
      as? String
    XCTAssertEqual(Data(try XCTUnwrap(captured).utf8), Data(final.utf8))
    feedback.reviewAndSend()
    try await waitUntil { !feedback.isSubmitting && !feedback.batches.isEmpty }
    let note = try XCTUnwrap(model.notes.first)
    let batch = try XCTUnwrap(feedback.batches.last)
    XCTAssertEqual(Data(note.body.utf8), Data(final.utf8))
    XCTAssertEqual(Data(batch.text.utf8), Data(note.feedbackText.utf8))
    XCTAssertEqual(batch.recipientSessionID, f.session)
    XCTAssertNotEqual(try note.change().reference, previous)
    XCTAssertEqual(batch.changes.map(\.reference), [try note.change().reference])
    let store = AgentReviewStore(fileURL: f.store.agentStateURL)
    let saved = try store.load(profile: ViewerProfile.name ?? "default", now: Date())
    let persisted = try XCTUnwrap(saved.workspaces[review.id]?.annotations?.first)
    XCTAssertEqual(Data(persisted.body.utf8), Data(final.utf8))
    XCTAssertEqual(try persisted.change().reference, batch.changes.first?.reference)
    XCTAssertNil(model.composingNoteID)
    XCTAssertTrue(feedback.eligibleChanges.isEmpty)
  }

  func testTakeoverDuringSendCaptureKeepsTheFinalNotePrivate() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let (review, model) = try await open(f)
    let feedback = review.presentationModel
    feedback.showDrafts()
    feedback.draft.text = "Private general note"
    let general = try XCTUnwrap(feedback.eligibleChanges.first)
    model.addNote()
    let id = try XCTUnwrap(model.composingNoteID)
    try await waitForTextarea(model)
    try await type("Only in the live textarea", in: model, postInput: false)
    // Hold the real, frozen snapshot across the ownership change.
    _ = try await script(
      model,
      """
      const capture = window.captureReviewNote;
      window.captureReviewNote = (...args) => {
        const text = capture(...args);
        return new Promise(resolve => { window.finishCapture = () => resolve(text); });
      };
      """)
    feedback.reviewAndSend()
    try await waitJS(model, "typeof window.finishCapture === 'function'")
    try await f.takeOver(review.id, as: "replacement")
    XCTAssertEqual(feedback.recipient, "replacement")
    XCTAssertTrue(feedback.isSubmitting)
    _ = try await script(model, "window.finishCapture()")
    try await waitUntil { !feedback.isSubmitting }
    XCTAssertTrue(feedback.notice?.contains("recipient changed") == true)
    XCTAssertTrue(feedback.showing)
    XCTAssertEqual(feedback.draft.text, "Private general note")
    XCTAssertEqual(model.composingNoteID, id)
    let note = try XCTUnwrap(
      f.bridge.controller.loadAnnotations(workspaceID: review.id, legacy: nil).first)
    XCTAssertEqual(note.body, "Only in the live textarea")
    XCTAssertEqual(
      Set(feedback.eligibleChanges.map(\.reference)),
      [general.reference, try note.change().reference])
    XCTAssertTrue(f.bridge.controller.submittedBatches(workspaceID: review.id).isEmpty)
  }

  func testFileSwitchAndCloseKeepPrivateTextareaText() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let (review, model) = try await open(f)
    model.addNote()
    try await waitForTextarea(model)
    try await type("on the first file", in: model, postInput: false)
    model.selectFile("b.txt")
    try await waitUntil { model.selectedPath == "b.txt" && model.location != nil }
    XCTAssertNil(model.composingNoteID)
    model.addNote()
    try await waitForTextarea(model)
    try await type("before closing the review", in: model, postInput: false)
    review.close()
    try await waitUntil { review.isClosed && !f.workspace.hasPendingClose }
    let saved = try f.bridge.controller.loadAnnotations(workspaceID: review.id, legacy: nil)
    XCTAssertEqual(saved.map(\.path), ["a.txt", "b.txt"])
    XCTAssertEqual(saved.map(\.body), ["on the first file", "before closing the review"])
    XCTAssertTrue(f.bridge.controller.submittedBatches(workspaceID: review.id).isEmpty)
  }

  func testFailedCaptureDoesNotNavigateSendOrAcceptClose() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let (review, model) = try await open(f)
    let feedback = review.presentationModel
    feedback.showDrafts()
    feedback.draft.text = "another private item"
    model.addNote()
    let id = try XCTUnwrap(model.composingNoteID)
    try await waitForTextarea(model)
    try await type("keep the live value", in: model, postInput: false)
    _ = try await script(
      model,
      """
      window.originalCapture = window.captureReviewNote;
      window.captureReviewNote = (...args) => { originalCapture(...args); throw Error('capture unavailable'); };
      """)
    model.selectFile("b.txt")
    try await waitUntil { model.error != nil }
    XCTAssertEqual(model.selectedPath, "a.txt")
    feedback.reviewAndSend()
    try await waitUntil { !feedback.isSubmitting && feedback.notice != nil }
    XCTAssertTrue(feedback.batches.isEmpty)
    review.close()
    try await waitUntil { !f.workspace.hasPendingClose }
    XCTAssertFalse(review.isClosed)
    XCTAssertEqual(model.composingNoteID, id)
    try await waitJS(model, "!document.querySelector('.review-composer textarea').readOnly")
    _ = try await script(model, "window.captureReviewNote = window.originalCapture;")
    try await model.finishLiveComposer()
    XCTAssertEqual(model.notes.first?.body, "keep the live value")
  }

  func testLedgerFailureKeepsTheEditorAndComparisonUntilRetry() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let (_, model) = try await open(f)
    model.addNote()
    let id = try XCTUnwrap(model.composingNoteID)
    try await waitForTextarea(model)
    let persist = model.onNotesChanged
    model.onNotesChanged = { _ in throw GitReviewError(message: "Simulated ledger write failure") }
    try await type("recover this snapshot", in: model, postInput: false)
    model.showView(.commits)
    try await waitUntil { model.error?.contains("Simulated ledger write failure") == true }
    XCTAssertEqual(model.comparisonView, .uncommitted)
    XCTAssertEqual(model.composingNoteID, id)
    try await waitJS(model, "!document.querySelector('.review-composer textarea').readOnly")
    model.onNotesChanged = persist
    model.showView(.commits)
    try await waitUntil { model.comparisonView == .commits && !model.isLoading }
    let saved = try f.bridge.controller.loadAnnotations(
      workspaceID: f.git.root.canonicalFileURL.path, legacy: nil)
    XCTAssertEqual(saved.first(where: { $0.id == id })?.body, "recover this snapshot")
  }

  func testQuitRechecksCodeOnlyPiActivityAndCapturesTheOpenNote() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let (review, model) = try await open(f)
    let suite = "GalleyProofTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let delegate = AppDelegate(
      sessionStore: ViewerSessionStore(defaults: defaults), workspace: f.workspace)
    model.addNote()
    try await waitForTextarea(model)
    try await type("save before Quit", in: model, postInput: false)
    var result: Bool?
    XCTAssertEqual(delegate.requestTermination { result = $0 }, .terminateLater)
    func activity(_ active: Bool) {
      XCTAssertTrue(
        f.workspace.handleControlRequest(
          ControlRequest(
            command: .sessionRegister, sessionID: f.session,
            protocolVersion: ControlEndpoint.protocolVersion, clientID: f.client,
            activityGeneration: 1, activityActive: active)
        ).ok)
    }
    activity(true)
    try await waitUntil { result != nil }
    XCTAssertEqual(result, false)
    XCTAssertFalse(review.isClosed)
    XCTAssertEqual(
      delegate.requestTermination { _ in XCTFail("Should refuse active work immediately") },
      .terminateCancel)
    activity(false)
    result = nil
    XCTAssertEqual(delegate.requestTermination { result = $0 }, .terminateLater)
    try await waitUntil { result == true }
    let notes = try f.bridge.controller.loadAnnotations(workspaceID: review.id, legacy: nil)
    XCTAssertEqual(notes.first?.body, "save before Quit")
    delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
  }

  func testInlineRemoveConfirmsOnlyTheTextItWasOpenedFor() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let (review, model) = try await open(f)
    model.addNote()
    let id = try XCTUnwrap(model.composingNoteID)
    try await waitForTextarea(model)
    try await type("first draft", in: model)
    let editor = "document.querySelector('.review-composer')"
    let remove = "\(editor).querySelector('footer button')"
    let confirm = "\(editor).querySelector('footer:last-child')"
    _ = try await script(model, "\(remove).click()")
    try await waitJS(model, "!\(confirm).hidden")
    try await type("new private text", in: model)
    try await waitJS(model, "\(confirm).hidden")
    // Even a queued click on the previous confirmation cannot delete the revision.
    _ = try await script(model, "\(confirm).lastElementChild.click()")
    try await waitUntil { model.notes.first?.body == "new private text" }
    XCTAssertEqual(model.composingNoteID, id)
    XCTAssertEqual(
      try f.bridge.controller.loadAnnotations(workspaceID: review.id, legacy: nil).first?.body,
      "new private text")
    _ = try await script(model, "\(remove).click(); \(confirm).lastElementChild.click()")
    try await waitUntil { model.composingNoteID == nil && model.notes.isEmpty }
    XCTAssertTrue(
      try f.bridge.controller.loadAnnotations(workspaceID: review.id, legacy: nil).isEmpty)
  }

  func testFeedbackRemovalVerifiesLiveTextAndReleasesEditingGate() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let (review, model) = try await open(f)
    let feedback = review.presentationModel
    feedback.showDrafts()
    model.addNote()
    let id = try XCTUnwrap(model.composingNoteID)
    try await waitForTextarea(model)
    let first = "\u{e9}"
    let revised = "e\u{301}"
    try await type(first, in: model)
    try await waitUntil { equalUTF8(feedback.notes.first?.body, first) }
    feedback.removeNote(id)
    XCTAssertTrue(feedback.canConfirmRemoval)
    try await type(revised, in: model, postInput: false)
    feedback.confirmRemoval()
    try await waitUntil {
      model.composingNoteID == nil && equalUTF8(feedback.notes.first?.body, revised)
    }
    let store = AgentReviewStore(fileURL: f.store.agentStateURL)
    let saved = try store.load(profile: ViewerProfile.name ?? "default", now: Date())
    let note = try XCTUnwrap(saved.workspaces[review.id]?.annotations?.first)
    XCTAssertEqual(Data(note.body.utf8), Data(revised.utf8))
    XCTAssertTrue(saved.batches.isEmpty)
    model.editNote(id)
    try await waitForTextarea(model)
    feedback.removeNote(id)
    // With an input echo, the projected confirmation must also reject the changed bytes.
    try await type(first, in: model)
    try await waitUntil { equalUTF8(feedback.notes.first?.body, first) }
    XCTAssertFalse(feedback.canConfirmRemoval)
    feedback.confirmRemoval()
    XCTAssertEqual(model.composingNoteID, id)
    feedback.removeNote(id)
    XCTAssertTrue(feedback.canConfirmRemoval)
    feedback.confirmRemoval()
    try await waitUntil { model.notes.isEmpty }
    XCTAssertNil(model.composingNoteID)
    XCTAssertFalse(review.hasOpenFeedbackEditor)
  }

  func testGutterStartsLineNoteAndRedrawKeepsItsFocusTextAndSelection() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let (_, model) = try await open(f)
    let number =
      "document.querySelector('diffs-container')?.shadowRoot?.querySelector('[data-deletions] [data-column-number=\"1\"]')"
    try await waitJS(model, "!!(\(number))")
    let clicked =
      try await script(
        model,
        """
        const n = \(number), rect = n.getBoundingClientRect();
        const event = {bubbles:true, cancelable:true, composed:true, pointerType:'mouse',
          pointerId:8, button:0, isPrimary:true, clientX:rect.left+5, clientY:rect.top+5};
        n.dispatchEvent(new PointerEvent('pointermove', event));
        const plus = n.querySelector('[data-gutter-utility-slot] button');
        if (!plus) return false;
        plus.dispatchEvent(new PointerEvent('pointerdown', {...event, buttons:1}));
        plus.dispatchEvent(new PointerEvent('pointerup', event));
        return true;
        """) as? Bool
    XCTAssertEqual(clicked, true)
    try await waitJS(model, "document.activeElement?.matches('.review-composer textarea')")
    XCTAssertEqual(model.notes.first?.start, 1)
    XCTAssertEqual(model.notes.first?.side, "deletions")
    _ = try await script(
      model,
      """
      window.originalEditor = document.activeElement;
      originalEditor.value = 'typing a line note';
      originalEditor.setSelectionRange(3, 5);
      originalEditor.dispatchEvent(new Event('input', {bubbles:true}));
      """)
    try await waitUntil { model.notes.first?.body == "typing a line note" }
    // Force a real native redraw in addition to the ledger echo.
    _ = try await script(
      model,
      "const render=window.renderReview; window.renderReview=p=>{render(p); window.didRender=true};"
    )
    model.notePhases = [:]
    model.notePhases = [try XCTUnwrap(model.composingNoteID): .draft]
    try await waitJS(model, "window.didRender === true")
    let retained =
      try await script(
        model,
        """
        return originalEditor === document.activeElement && originalEditor.isConnected &&
          originalEditor.value === 'typing a line note' && originalEditor.selectionStart === 3 && originalEditor.selectionEnd === 5;
        """) as? Bool
    XCTAssertEqual(retained, true)
    try await model.finishLiveComposer()
  }

  private func open(_ f: Fixture) async throws -> (ReviewWorkspaceWindow, RepositoryReviewModel) {
    try f.git.write("a.txt", "first\n")
    try f.git.write("b.txt", "second\n")
    try f.git.commit("base")
    try f.git.write("a.txt", "working\n")
    try f.git.write("b.txt", "also working\n")
    let review = try await f.workspace.openReview(f.git.root, focus: false)
    _ = try await f.send(.claim(workspaceID: review.id))
    review.window?.orderBack(nil)
    let model = try XCTUnwrap(review.model)
    try await waitUntil {
      !model.isLoading && model.selectedPath == "a.txt" && model.location != nil
    }
    try await waitJS(model, "window.reviewDiagnostics?.().diffPreparations > 0")
    return (review, model)
  }

  private func script(
    _ model: RepositoryReviewModel, _ code: String, _ arguments: [String: Any] = [:]
  ) async throws -> Any? {
    try await model.webView.callAsyncJavaScript(
      code, arguments: arguments, in: nil, contentWorld: .page)
  }

  private func waitJS(
    _ model: RepositoryReviewModel, _ expression: String, file: StaticString = #filePath,
    line: UInt = #line
  ) async throws {
    try await waitForJavaScript(model.webView, expression, file: file, line: line)
  }

  private func waitForTextarea(
    _ model: RepositoryReviewModel, file: StaticString = #filePath, line: UInt = #line
  ) async throws {
    let id = try XCTUnwrap(model.composingNoteID, file: file, line: line)
    try await waitJS(
      model, "!!document.querySelector('.review-composer[data-note-id=\"\(id)\"] textarea')",
      file: file, line: line)
  }
  private func type(_ text: String, in model: RepositoryReviewModel, postInput: Bool = true)
    async throws
  {
    _ = try await script(
      model,
      """
      const field = document.querySelector('.review-composer textarea');
      field.value = text;
      if (postInput) field.dispatchEvent(new Event('input',{bubbles:true}));
      """, ["text": text, "postInput": postInput])
  }
}
