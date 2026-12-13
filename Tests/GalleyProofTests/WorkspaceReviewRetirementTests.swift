import AppKit
import XCTest

@testable import GalleyProof

final class WorkspaceReviewRetirementTests: XCTestCase {
  @MainActor
  func testRetirementRemovesClosedSessionRowAndFencesStaleOpenAndClosedSnapshots() throws {
    let f = try Fixture()
    defer { f.remove() }
    let workspace = f.makeWorkspace()
    defer { workspace.closeAllForShutdown() }
    let saved = ReviewWorkspaceSession(
      drafts: [], selectedDraftPath: nil, frame: nil, isOpen: false, id: "completed", title: "Done")
    try workspace.reviewBridge.controller.observeWorkspace(
      workspaceID: saved.id, drafts: [], isOpen: false)
    let previous = ViewerSession(windows: [], frontmostFilePath: nil, reviews: [saved])
    workspace.restore(previous)
    XCTAssertEqual(workspace.session().reviews.map(\.id), [saved.id])
    let candidate = try XCTUnwrap(workspace.reviewRetirementCandidates().first)
    try workspace.retireReview(candidate)
    XCTAssertTrue(workspace.session().reviews.isEmpty)
    for isOpen in [false, true] {
      var stale = previous
      stale.reviews[0].isOpen = isOpen
      let restarted = f.makeWorkspace()
      defer { restarted.closeAllForShutdown() }
      restarted.restore(stale)
      XCTAssertTrue(restarted.isEmpty)
      XCTAssertTrue(restarted.session().reviews.isEmpty)
      XCTAssertTrue(restarted.reviewBridge.controller.isRetired(workspaceID: saved.id))
      XCTAssertThrowsError(
        try restarted.reviewBridge.controller.observeWorkspace(
          workspaceID: saved.id, drafts: [], isOpen: isOpen))
    }
  }

  @MainActor
  func testPersistenceFailureDoesNotForgetClosedSessionRow() throws {
    let f = try Fixture()
    defer { f.remove() }
    let workspace = f.makeWorkspace()
    defer { workspace.closeAllForShutdown() }
    let saved = ReviewWorkspaceSession(
      drafts: [], selectedDraftPath: nil, frame: nil, isOpen: false, id: "completed")
    try workspace.reviewBridge.controller.observeWorkspace(
      workspaceID: saved.id, drafts: [], isOpen: false)
    workspace.restore(ViewerSession(windows: [], frontmostFilePath: nil, reviews: [saved]))
    let candidate = try XCTUnwrap(workspace.reviewRetirementCandidates().first)
    f.failWrites = true
    XCTAssertThrowsError(try workspace.retireReview(candidate))
    XCTAssertEqual(workspace.session().reviews.map(\.id), [saved.id])
    XCTAssertFalse(workspace.reviewBridge.controller.isRetired(workspaceID: saved.id))
    f.failWrites = false
    try workspace.reviewBridge.controller.retryPersistence()
    XCTAssertThrowsError(try workspace.retireReview(candidate))
    try workspace.retireReview(try XCTUnwrap(workspace.reviewRetirementCandidates().first))
    XCTAssertTrue(workspace.session().reviews.isEmpty)
  }

  @MainActor
  func testLiveReviewOrDocumentAndPendingCloseExcludeOtherwiseEligibleLedger() throws {
    let f = try Fixture()
    defer { f.remove() }
    let workspace = f.makeWorkspace()
    defer { workspace.closeAllForShutdown() }
    let saved = ReviewWorkspaceSession(
      drafts: [], selectedDraftPath: nil, frame: nil, id: "live")
    let review = workspace.openWorkspace(saved)
    let domain = workspace.reviewBridge.controller
    try domain.observeWorkspace(workspaceID: saved.id, drafts: [], isOpen: false)
    XCTAssertTrue(workspace.reviewRetirementCandidates().isEmpty)
    review.finishClosing()
    let candidate = try XCTUnwrap(workspace.reviewRetirementCandidates().first)
    let transaction = try XCTUnwrap(workspace.closeCoordinator.begin(documents: []))
    XCTAssertTrue(workspace.reviewRetirementCandidates().isEmpty)
    XCTAssertThrowsError(try workspace.retireReview(candidate))
    workspace.closeCoordinator.end(transaction)
    let file = f.directory.appendingPathComponent("kept.md")
    try "Keep live document".write(to: file, atomically: true, encoding: .utf8)
    try domain.observeWorkspace(
      workspaceID: saved.id, drafts: [.init(path: file.path, role: .body)], isOpen: false)
    let fresh = try XCTUnwrap(workspace.reviewRetirementCandidates().first)
    let document = workspace.open(file, focus: false)
    XCTAssertTrue(workspace.reviewRetirementCandidates().isEmpty)
    XCTAssertThrowsError(try workspace.retireReview(fresh))
    document.finishClosing()
    try workspace.retireReview(try XCTUnwrap(workspace.reviewRetirementCandidates().first))
    XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "Keep live document")
  }

  @MainActor
  func testReviewMenuOffersRetirementWithoutAnOpenReviewOrSecondWindow() throws {
    let f = try Fixture()
    defer { f.remove() }
    let application = NSApplication.shared
    let mainMenu = application.mainMenu
    let windowsMenu = application.windowsMenu
    let tabbing = NSWindow.allowsAutomaticWindowTabbing
    defer {
      application.mainMenu = mainMenu
      application.windowsMenu = windowsMenu
      NSWindow.allowsAutomaticWindowTabbing = tabbing
    }
    let workspace = f.makeWorkspace()
    defer { workspace.closeAllForShutdown() }
    let delegate = AppDelegate(
      sessionStore: ViewerSessionStore(defaults: UserDefaults(suiteName: UUID().uuidString)!),
      workspace: workspace)
    delegate.applicationWillFinishLaunching(
      Notification(name: NSApplication.willFinishLaunchingNotification, object: application))
    let menu = try XCTUnwrap(
      application.mainMenu?.items.first { $0.submenu?.title == "Review" }?.submenu)
    let item = try XCTUnwrap(menu.item(withTitle: "Retire Completed Review History…"))
    XCTAssertTrue(item.target === delegate)
    XCTAssertEqual(item.action, NSSelectorFromString("retireCompletedReview:"))
    XCTAssertTrue(delegate.validateMenuItem(item))
    XCTAssertTrue(workspace.isEmpty)
    let transaction = try XCTUnwrap(workspace.closeCoordinator.begin(documents: []))
    XCTAssertFalse(delegate.validateMenuItem(item))
    workspace.closeCoordinator.end(transaction)
  }

  @MainActor
  private final class Fixture {
    let directory: URL
    var failWrites = false
    init() throws {
      directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    func makeWorkspace() -> WorkspaceController {
      let store = AgentReviewStore(fileURL: directory.appendingPathComponent("ledger.sqlite")) {
        [unowned self] _ in
        if failWrites { throw AgentReviewError(message: "Injected retirement failure") }
      }
      return WorkspaceController(
        suppressWindowPresentation: true,
        reviewStore: ReviewMetadataStore(directory: directory.appendingPathComponent("metadata")),
        agentStore: store)
    }
    func remove() { try? FileManager.default.removeItem(at: directory) }
  }
}
