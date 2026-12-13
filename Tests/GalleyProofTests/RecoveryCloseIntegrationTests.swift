import AppKit
import SwiftUI
import XCTest

@testable import GalleyProof

@MainActor
final class RecoveryCloseIntegrationTests: XCTestCase {
  func testFailedLoadAndRetryRetainSessionUntilRepairedLedgerRestoresDocuments() async throws {
    let f = try Fixture()
    defer { f.close() }
    let original = f.savedSession()
    f.sessionStore.save(original)
    try Data("corrupt ledger".utf8).write(to: f.ledgerURL)
    let delegate = AppDelegate(sessionStore: f.sessionStore, workspace: f.workspace)
    delegate.restoreSessionIfNeeded()
    XCTAssertTrue(f.workspace.isEmpty)
    XCTAssertTrue(f.workspace.hasPendingRestoration)
    XCTAssertNotNil(f.workspace.restorationError)
    XCTAssertEqual(f.workspace.session(), original)
    let close = await f.workspace.reviewBridge.handle(
      ControlRequest(
        command: .review, sessionID: "session", protocolVersion: 3, clientID: "runtime",
        requestID: "close", review: .close(workspaceID: "review", epoch: "old")))
    XCTAssertFalse(close.ok)
    XCTAssertEqual(close.error, f.workspace.restorationError)
    delegate.startObservingSession()
    try await Task.sleep(for: .milliseconds(250))
    XCTAssertEqual(f.sessionStore.load(), original)
    f.workspace.retrySavedWorkspaces()
    XCTAssertTrue(f.workspace.hasPendingRestoration)
    delegate.prepareSessionForTermination()
    XCTAssertEqual(f.sessionStore.load(), original)

    // Repair to a newer committed composition, not the stale attachment in session metadata.
    try FileManager.default.removeItem(at: f.ledgerURL)
    let repaired = AgentReviewController(store: f.store)
    var current = original.reviews[0]
    current.drafts = [.init(path: f.second.path, role: .body)]
    current.selectedDraftPath = f.second.path
    try repaired.observePresentation(current)
    f.workspace.retrySavedWorkspaces()
    XCTAssertFalse(f.workspace.hasPendingRestoration)
    XCTAssertNil(f.workspace.restorationError)
    XCTAssertEqual(f.workspace.reviews["review"]?.drafts.map(\.document.fileURL), [f.second])
    XCTAssertEqual(f.workspace.controllers.filter(\.isStandalone).map(\.fileURL), [f.first])
    XCTAssertFalse(f.workspace.controllers.contains { $0.fileURL == f.obsolete })
    XCTAssertEqual(f.workspace.session().windows.first?.selectedFilePath, f.first.path)
    f.workspace.retrySavedWorkspaces()
    XCTAssertEqual(Set(f.workspace.controllers.map(\.fileURL)), [f.first, f.second])
  }

  func testFailedMigrationAndRetryNeverReplaceOriginalLayoutWithEmptySession() throws {
    let f = try Fixture()
    defer { f.close() }
    let original = f.savedSession()
    f.sessionStore.save(original)
    f.failWrites = true
    let delegate = AppDelegate(sessionStore: f.sessionStore, workspace: f.workspace)
    delegate.restoreSessionIfNeeded()
    f.workspace.retrySavedWorkspaces()
    XCTAssertTrue(f.workspace.isEmpty)
    XCTAssertNotNil(f.workspace.restorationError)
    delegate.prepareSessionForTermination()
    XCTAssertEqual(f.sessionStore.load(), original)
    f.failWrites = false
    f.workspace.retrySavedWorkspaces()
    XCTAssertFalse(f.workspace.hasPendingRestoration)
    XCTAssertEqual(f.workspace.controllers.filter(\.isStandalone).map(\.fileURL), [f.first])
    XCTAssertEqual(f.workspace.reviews["review"]?.drafts.map(\.document.fileURL), [f.obsolete])
  }

  func testRetryDoesNotStealStandaloneEditorOpenedDuringRecovery() async throws {
    let f = try Fixture()
    defer { f.close() }
    f.failWrites = true
    f.workspace.restore(f.savedSession())
    let opened = f.workspace.open(f.obsolete, focus: false)
    try await edit(opened.tab, source: "Private editor")
    let editor = opened.tab.webView
    XCTAssertEqual(
      Set(f.workspace.session().windows.flatMap(\.openFilePaths)), [f.first.path, f.obsolete.path])
    f.failWrites = false
    f.workspace.retrySavedWorkspaces()
    let review = try XCTUnwrap(f.workspace.reviews["review"])
    XCTAssertTrue(opened.isStandalone)
    XCTAssertTrue(opened.tab.webView === editor)
    XCTAssertTrue(opened.tab.hasUnsavedEdits)
    XCTAssertTrue(review.drafts.isEmpty)
    XCTAssertNotNil(review.state.drafts.first?.unavailableReason)
    XCTAssertEqual(f.workspace.controllers.filter { $0.fileURL == f.obsolete }.count, 1)
    XCTAssertTrue(f.workspace.controllers.contains { $0.fileURL == f.first && $0.isStandalone })
    try await assertEditor(opened.tab, source: "Private editor")
    let restarted = WorkspaceController(
      suppressWindowPresentation: true,
      reviewStore: ReviewMetadataStore(directory: f.root.appendingPathComponent("reviews")),
      agentStore: f.store)
    defer { restarted.closeAllForShutdown() }
    restarted.restore(f.workspace.session())
    XCTAssertEqual(
      Set(restarted.controllers.filter(\.isStandalone).map(\.fileURL)), [f.first, f.obsolete])
    XCTAssertTrue(try XCTUnwrap(restarted.reviews["review"]).drafts.isEmpty)
  }

  func testSingleWorkspaceCloseLedgerFailurePrecedesDiscardAndRetainsEditor() async throws {
    let f = try Fixture()
    defer { f.close() }
    let review = f.openReview("one", draft: f.first)
    let document = try XCTUnwrap(review.drafts.first?.document)
    try await edit(document.tab, source: "Private first")
    let coordinator = f.workspace.closeCoordinator
    let transaction = try XCTUnwrap(
      coordinator.begin(documents: [document], workspaceIDs: [review.id]))
    let prepared = await transaction.prepare { _ in .discard }
    XCTAssertTrue(prepared)
    f.failWrites = true
    XCTAssertFalse(transaction.commit(accept: { review.acceptClosing() }))
    coordinator.end(transaction)
    XCTAssertFalse(review.isClosed)
    XCTAssertFalse(document.isClosed)
    XCTAssertTrue(document.tab.hasUnsavedEdits)
    XCTAssertNotNil(review.presentationModel.error)
    XCTAssertEqual(
      f.workspace.reviewBridge.controller.presentation(workspaceID: review.id)?.isOpen, true)
    try await assertEditor(document.tab, source: "Private first")
    f.failWrites = false
    review.presentationModel.onRetry?()
    XCTAssertNil(review.presentationModel.error)
    XCTAssertEqual(try f.persisted().workspaces[review.id]?.isOpen, true)
    let retry = try XCTUnwrap(coordinator.begin(documents: [document], workspaceIDs: [review.id]))
    let retryPrepared = await retry.prepare { _ in .discard }
    XCTAssertTrue(retryPrepared)
    XCTAssertTrue(retry.commit(accept: { review.acceptClosing() }))
    review.finishClosing(accepted: true)
    coordinator.end(retry)
    XCTAssertTrue(review.isClosed)
    XCTAssertFalse(document.tab.hasUnsavedEdits)
    XCTAssertEqual(try f.store.loadWorkspace(id: review.id)?.isOpen, false)
  }

  func testCloseAllAcceptsEveryWorkspaceInOneWriteAndRollsBackOnFailure() throws {
    let f = try Fixture()
    defer { f.close() }
    let first = f.openReview("one", draft: f.first)
    let second = f.openReview("two", draft: f.second)
    let before = try f.database.rows()
    f.attempts = []
    f.failWrites = true
    f.workspace.closeAll()
    XCTAssertEqual(f.attempts.count, 1, "Close-all must issue one atomic ledger write")
    let attempted = try XCTUnwrap(f.attempts.first)
    XCTAssertEqual(Set(attempted.workspaces.keys), [first.id, second.id])
    XCTAssertEqual(Set(attempted.workspaces.values.map(\.isOpen)), [false])
    XCTAssertEqual(try f.database.rows(), before)
    XCTAssertFalse(first.isClosed)
    XCTAssertFalse(second.isClosed)
    XCTAssertEqual(
      f.workspace.reviewBridge.controller.presentation(workspaceID: first.id)?.isOpen, true)
    XCTAssertEqual(
      f.workspace.reviewBridge.controller.presentation(workspaceID: second.id)?.isOpen, true)
    XCTAssertFalse(f.workspace.hasPendingClose)
    f.failWrites = false
    first.presentationModel.onRetry?()
    second.presentationModel.onRetry?()
    f.attempts = []
    f.workspace.closeAll()
    XCTAssertEqual(f.attempts.count, 1)
    XCTAssertTrue(first.isClosed)
    XCTAssertTrue(second.isClosed)
    XCTAssertTrue(f.workspace.isEmpty)
    for review in [first, second] {
      XCTAssertEqual(try f.store.loadWorkspace(id: review.id)?.isOpen, false)
    }
  }

  func testMultiWorkspaceCloseFailureKeepsEveryDeferredDiscard() async throws {
    let f = try Fixture()
    defer { f.close() }
    let first = f.openReview("one", draft: f.first)
    let second = f.openReview("two", draft: f.second)
    let firstTab = try XCTUnwrap(first.drafts.first?.document.tab)
    let secondTab = try XCTUnwrap(second.drafts.first?.document.tab)
    try await edit(firstTab, source: "Private first")
    try await edit(secondTab, source: "Private second")
    let coordinator = f.workspace.closeCoordinator
    let transaction = try XCTUnwrap(
      coordinator.begin(
        documents: f.workspace.controllers, workspaceIDs: Set(f.workspace.reviews.keys)))
    let prepared = await transaction.prepare { _ in .discard }
    XCTAssertTrue(prepared)
    let before = try f.database.rows()
    f.attempts = []
    f.failWrites = true
    XCTAssertFalse(transaction.commit(accept: { f.workspace.acceptClosingReviews() }))
    coordinator.end(transaction)
    XCTAssertEqual(f.attempts.count, 1)
    XCTAssertEqual(try f.database.rows(), before)
    XCTAssertTrue(firstTab.hasUnsavedEdits)
    XCTAssertTrue(secondTab.hasUnsavedEdits)
    try await assertEditor(firstTab, source: "Private first")
    try await assertEditor(secondTab, source: "Private second")
  }

  func testCancelledPromptAndFailedSaveDoNotReachAcceptanceOrDiscard() async throws {
    let f = try Fixture()
    defer { f.close() }
    let first = f.openReview("one", draft: f.first)
    let second = f.openReview("two", draft: f.second)
    let firstDoc = try XCTUnwrap(first.drafts.first?.document)
    let secondDoc = try XCTUnwrap(second.drafts.first?.document)
    try await edit(firstDoc.tab, source: "Private first")
    try await edit(secondDoc.tab, source: "Private second")
    let coordinator = f.workspace.closeCoordinator
    for decision in [DocumentController.CloseDecision.cancel, .save] {
      if decision == .save {
        try "External content".write(to: f.second, atomically: true, encoding: .utf8)
      }
      let transaction = try XCTUnwrap(coordinator.begin(documents: [firstDoc, secondDoc]))
      let prepared = await transaction.prepare { $0 === firstDoc ? .discard : decision }
      XCTAssertFalse(prepared)
      coordinator.end(transaction)
      XCTAssertEqual(
        f.workspace.reviewBridge.controller.presentation(workspaceID: first.id)?.isOpen, true)
      XCTAssertTrue(firstDoc.tab.hasUnsavedEdits)
      XCTAssertTrue(secondDoc.tab.hasUnsavedEdits)
      try await assertEditor(firstDoc.tab, source: "Private first")
    }
  }

  func testShutdownPreservesOpenPresentationWithoutCloseAcceptance() throws {
    let f = try Fixture()
    defer { f.close() }
    let review = f.openReview("one", draft: f.first)
    let before = try f.database.rows()
    let delegate = AppDelegate(sessionStore: f.sessionStore, workspace: f.workspace)
    delegate.prepareSessionForTermination()
    f.attempts = []
    f.failWrites = true
    review.presentationModel.error = "Storage is unavailable"
    f.workspace.closeAllForShutdown()
    XCTAssertTrue(review.isClosed)
    XCTAssertTrue(f.workspace.isEmpty)
    XCTAssertTrue(f.attempts.isEmpty)
    XCTAssertEqual(try f.database.rows(), before)
    XCTAssertEqual(f.sessionStore.load().reviews.first?.isOpen, true)
  }

  func testRetryMenuIsAvailableOnlyForPendingRecovery() throws {
    let f = try Fixture()
    defer { f.close() }
    let app = NSApplication.shared
    let originalMenu = app.mainMenu
    let originalWindows = app.windowsMenu
    let originalTabbing = NSWindow.allowsAutomaticWindowTabbing
    defer {
      app.mainMenu = originalMenu
      app.windowsMenu = originalWindows
      NSWindow.allowsAutomaticWindowTabbing = originalTabbing
    }
    let delegate = AppDelegate(sessionStore: f.sessionStore, workspace: f.workspace)
    delegate.applicationWillFinishLaunching(
      Notification(name: NSApplication.willFinishLaunchingNotification))
    let file = try XCTUnwrap(app.mainMenu?.items.first { $0.submenu?.title == "File" }?.submenu)
    let retry = try XCTUnwrap(file.item(withTitle: "Retry saved workspaces"))
    XCTAssertTrue(retry.target === delegate)
    XCTAssertFalse(delegate.validateMenuItem(retry))
    f.failWrites = true
    f.workspace.restore(f.savedSession())
    XCTAssertTrue(delegate.validateMenuItem(retry))
    let pending = try XCTUnwrap(f.workspace.closeCoordinator.begin(documents: []))
    XCTAssertFalse(delegate.validateMenuItem(retry))
    f.workspace.closeCoordinator.end(pending)
    f.failWrites = false
    // Send only the successful action: it must not create or present any recovery window.
    app.sendAction(try XCTUnwrap(retry.action), to: retry.target, from: retry)
    XCTAssertFalse(delegate.validateMenuItem(retry))
    XCTAssertFalse(f.workspace.hasPendingRestoration)
  }

  private func edit(_ tab: DocumentTab, source: String) async throws {
    try await waitFor(tab, "typeof window.renderSource === 'function'")
    tab.setDisplayMode(.edit)
    try await waitFor(tab, "!document.getElementById('raw-source').readOnly")
    let literal = String(decoding: try JSONEncoder().encode(source), as: UTF8.self)
    _ = try await tab.webView.evaluateJavaScript(
      "window.retainedEditor = document.getElementById('raw-source'); window.retainedEditor.value = \(literal); true"
    )
    _ = try await tab.liveDirtyState()
    XCTAssertTrue(tab.hasUnsavedEdits)
  }

  private func assertEditor(_ tab: DocumentTab, source: String) async throws {
    let literal = String(decoding: try JSONEncoder().encode(source), as: UTF8.self)
    try await waitFor(
      tab,
      "window.retainedEditor === document.getElementById('raw-source') && window.retainedEditor.value === \(literal) && !window.retainedEditor.readOnly"
    )
    XCTAssertEqual(tab.displayMode, .edit)
  }

  private func waitFor(_ tab: DocumentTab, _ script: String) async throws {
    for _ in 0..<200 {
      if (try? await tab.webView.evaluateJavaScript(script)) as? Bool == true { return }
      try await Task.sleep(for: .milliseconds(25))
    }
    XCTFail("Editor condition timed out: \(script)")
    throw DocumentEditError.unavailable
  }

  @MainActor
  private final class Fixture {
    let root: URL
    let first: URL
    let second: URL
    let obsolete: URL
    let defaults: UserDefaults
    let suite = "GalleyProofRecoveryTests.\(UUID().uuidString)"
    let sessionStore: ViewerSessionStore
    var ledgerURL: URL { root.appendingPathComponent("ledger.sqlite") }
    var database: ReviewDatabaseFixture { .init(url: ledgerURL) }
    var failWrites = false
    var attempts: [AgentReviewPersistedState] = []
    lazy var store = AgentReviewStore(fileURL: ledgerURL) { [unowned self] state in
      attempts.append(state)
      if failWrites { throw AgentReviewError(message: "Injected close/recovery failure") }
    }
    lazy var workspace = WorkspaceController(
      suppressWindowPresentation: true,
      reviewStore: ReviewMetadataStore(directory: root.appendingPathComponent("reviews")),
      agentStore: store)

    init() throws {
      root =
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        .canonicalFileURL
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      first = root.appendingPathComponent("first.md")
      second = root.appendingPathComponent("second.md")
      obsolete = root.appendingPathComponent("obsolete.md")
      for file in [first, second, obsolete] {
        try "Saved content".write(to: file, atomically: true, encoding: .utf8)
      }
      defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
      sessionStore = ViewerSessionStore(defaults: defaults)
    }

    func savedSession() -> ViewerSession {
      ViewerSession(
        windows: [
          .init(
            openFilePaths: [first.path], selectedFilePath: first.path,
            frame: "10 20 900 700 0 0 1920 1080")
        ], frontmostFilePath: first.path,
        reviews: [
          .init(
            drafts: [.init(path: obsolete.path, role: .body)],
            selectedDraftPath: obsolete.path, frame: nil, id: "review")
        ],
        reviewWindows: [.init(reviewIDs: ["review"], selectedReviewID: "review")])
    }

    func openReview(_ id: String, draft: URL) -> ReviewWorkspaceWindow {
      workspace.openWorkspace(
        .init(
          drafts: [.init(path: draft.path, role: .body)], selectedDraftPath: draft.path,
          frame: nil, id: id))
    }

    func persisted() throws -> AgentReviewPersistedState {
      try store.load(profile: "default", now: Date())
    }

    func close() {
      if let transaction = workspace.closeCoordinator.active {
        workspace.closeCoordinator.end(transaction)
      }
      workspace.closeAllForShutdown()
      defaults.removePersistentDomain(forName: suite)
      try? FileManager.default.removeItem(at: root)
    }
  }
}
