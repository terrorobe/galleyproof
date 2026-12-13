import AppKit
import XCTest

@testable import GalleyProof

@MainActor
final class ReviewPresentationRecoveryTests: XCTestCase {
  func testAppliedCheckpointRestoresWithoutSessionOrWithPrecedingComposition() async throws {
    let f = try Fixture()
    defer { f.close() }
    let original = f.makeWorkspace()
    let application = try await f.stage(
      in: original, drafts: [f.first, f.second], title: "Applied")
    let domain = original.reviewBridge.controller
    // Crash before bridge application/session save.
    XCTAssertTrue(try domain.markApplied(application))
    XCTAssertTrue(original.isEmpty)
    let committed = try XCTUnwrap(domain.presentation(workspaceID: application.workspaceID))
    XCTAssertEqual(Set(committed.drafts.compactMap(\.resourceID)).count, committed.drafts.count)
    let stale = ReviewWorkspaceSession(
      drafts: [.init(path: f.obsolete.path, role: .body)], selectedDraftPath: f.obsolete.path,
      frame: nil, isOpen: false, id: application.workspaceID, title: "Preceding")
    for session in [
      ViewerSession.empty, ViewerSession(windows: [], frontmostFilePath: nil, reviews: [stale]),
    ] {
      let restored = f.makeWorkspace()
      restored.restore(session)
      let review = try XCTUnwrap(restored.reviews[application.workspaceID])
      XCTAssertEqual(review.workspaceTitle, "Applied")
      XCTAssertEqual(review.state.drafts, committed.drafts)
      XCTAssertEqual(review.state.selectedDraftPath, f.second.path)
      XCTAssertFalse(review.window?.isVisible ?? true)
      restored.closeAllForShutdown()
      XCTAssertEqual(
        restored.reviewBridge.controller.presentation(workspaceID: review.id)?.isOpen, true)
    }
  }

  func testCommittedTargetRecoversOnceAndOnlyAnExplicitNewCheckpointReplacesHumanBinding()
    async throws
  {
    let f = try Fixture()
    defer { f.close() }
    let original = f.makeWorkspace()
    let first = try XCTUnwrap(
      GitHubWorkspaceTarget(url: XCTUnwrap(URL(string: "https://hub.invalid/o/r/issues/3"))))
    let human = try XCTUnwrap(
      GitHubWorkspaceTarget(url: XCTUnwrap(URL(string: "https://hub.invalid/o/r/pull/42"))))
    let application = try await f.stage(
      in: original, drafts: [], targetURL: first.url.absoluteString)
    let id = application.workspaceID
    XCTAssertTrue(try original.reviewBridge.controller.markApplied(application))
    // Crash between accepting the checkpoint and updating the window's local target state.
    let restored = f.makeWorkspace()
    restored.restore(.empty)
    let review = try XCTUnwrap(restored.reviews[id])
    XCTAssertEqual(review.targetStatus.target, first)
    review.targetStatus.bind(human)
    restored.closeAllForShutdown()

    let reopened = f.makeWorkspace()
    reopened.restore(.empty)
    let window = try XCTUnwrap(reopened.reviews[id])
    XCTAssertEqual(window.targetStatus.target, human)
    _ = try await f.stage(in: reopened, drafts: [], workspaceID: id)
    await reopened.reviewBridge.processReadyReviews()
    XCTAssertEqual(window.targetStatus.target, human)
    let update = try await f.stage(
      in: reopened, drafts: [], workspaceID: id, targetURL: first.url.absoluteString)
    XCTAssertEqual(
      window.targetStatus.target, human, "Staging and publication do not apply the change")
    await reopened.reviewBridge.processReadyReviews()
    XCTAssertEqual(window.targetStatus.target, first)
    window.targetStatus.bind(human)
    _ = try await f.send(
      .publish(workspaceID: id, epoch: update.epoch, checkpointID: update.checkpoint.id),
      to: reopened)
    await reopened.reviewBridge.processReadyReviews()
    XCTAssertEqual(window.targetStatus.target, human, "Publication replay must not rebind")
  }

  func testOfflineCloseOnlyRemovesStandaloneTabsAndPreservesCommittedAttachments() async throws {
    let f = try Fixture()
    defer { f.close() }
    let workspace = f.makeWorkspace()
    let application = try await f.stage(in: workspace, drafts: [f.first])
    XCTAssertTrue(try workspace.reviewBridge.controller.markApplied(application))
    // The pre-checkpoint snapshot still calls both documents standalone.
    let saved = ViewerSession(
      windows: [
        .init(openFilePaths: [f.first.path, f.second.path], selectedFilePath: f.first.path)
      ],
      frontmostFilePath: f.first.path)
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = ViewerSessionStore(defaults: defaults)
    store.save(saved)
    for request in [ControlRequest(command: .close, path: f.first.path), .init(command: .closeAll)]
    {
      let reply = try ControlCLI.handleWithoutRunningApp(request, store: store, agentStore: f.store)
      XCTAssertFalse(reply.ok)
      XCTAssertTrue(reply.error?.contains("requires the running Galley Proof") == true)
      XCTAssertTrue(reply.closedPaths.isEmpty)
      XCTAssertEqual(store.load(), saved)
    }
    let reply = try ControlCLI.handleWithoutRunningApp(
      .init(command: .close, path: f.second.path), store: store, agentStore: f.store)
    XCTAssertTrue(reply.ok)
    XCTAssertEqual(reply.closedPaths, [f.second.path])
    let restored = f.makeWorkspace()
    restored.restore(store.load())
    XCTAssertEqual(restored.controllers.map(\.fileURL), [f.first])
    XCTAssertEqual(
      restored.reviews[application.workspaceID]?.state.drafts.map(\.path), [f.first.path])
  }

  func testHumanRemovalDetachUnavailableIdentityAndCloseOverrideStaleSession() async throws {
    let f = try Fixture()
    defer { f.close() }
    let workspace = f.makeWorkspace()
    let application = try await f.stage(in: workspace, drafts: [f.first, f.second, f.obsolete])
    await workspace.reviewBridge.processReadyReviews()
    let review = try XCTUnwrap(workspace.reviews[application.workspaceID])
    review.showUnavailableAttachment(
      .init(path: f.missing.path, role: .draft, resourceID: "unavailable-resource"),
      error: "Volume offline")
    let stale = workspace.session()
    let ids = Dictionary(uniqueKeysWithValues: review.state.drafts.map { ($0.path, $0.resourceID) })
    review.setAttachmentOrder([f.missing.path, f.obsolete.path, f.second.path, f.first.path])
    XCTAssertEqual(
      Dictionary(uniqueKeysWithValues: review.state.drafts.map { ($0.path, $0.resourceID) }), ids)
    let removed = try XCTUnwrap(review.drafts.first { $0.document.fileURL == f.first }?.document)
    removed.finishClosing()
    let detached = try XCTUnwrap(review.drafts.first { $0.document.fileURL == f.second }?.document)
    workspace.detachDraft(detached, focus: false)
    XCTAssertTrue(detached.isStandalone)
    review.setTitle("Human title")
    review.selectDraft(path: f.missing.path)
    let expected = review.state.drafts
    let restored = f.makeWorkspace()
    restored.restore(stale)
    let recovered = try XCTUnwrap(restored.reviews[review.id])
    XCTAssertEqual(recovered.state.drafts, expected)
    XCTAssertEqual(recovered.workspaceTitle, "Human title")
    XCTAssertEqual(recovered.state.selectedDraftPath, f.missing.path)
    XCTAssertEqual(recovered.state.drafts.first?.unavailableReason, "Volume offline")
    recovered.finishClosing()
    XCTAssertNil(restored.reviews[review.id])
    let closed = f.makeWorkspace()
    closed.restore(stale)
    XCTAssertTrue(closed.isEmpty)
    XCTAssertEqual(closed.session().reviews.first?.drafts, expected)
    XCTAssertEqual(closed.session().reviews.first?.isOpen, false)
  }

  func testMatchingSessionLayoutAndGroupingSurviveWithoutOwningComposition() throws {
    let f = try Fixture()
    defer { f.close() }
    let workspace = f.makeWorkspace()
    for id in ["one", "two"] {
      _ = workspace.openWorkspace(.init(drafts: [], selectedDraftPath: nil, frame: nil, id: id))
    }
    let origin = NSScreen.main?.visibleFrame.origin ?? .zero
    for review in workspace.orderedReviews {
      review.window?.setContentSize(NSSize(width: 1100, height: 720))
      review.window?.setFrameOrigin(NSPoint(x: origin.x + 80, y: origin.y + 80))
    }
    let frame = try XCTUnwrap(workspace.reviews["one"]?.window?.frameDescriptor)
    var saved = workspace.session()
    saved.reviewWindows = [.init(reviewIDs: ["two", "one"], selectedReviewID: "two")]
    saved.frontmostReviewID = "two"
    for index in saved.reviews.indices { saved.reviews[index].frame = frame }
    saved.reviews[0].title = "Stale title cannot win even with a matching revision"
    let restored = f.makeWorkspace()
    restored.restore(saved)
    XCTAssertEqual(restored.reviewGroups.map { $0.map(\.id) }, [["two", "one"]])
    XCTAssertEqual(restored.activeReview?.id, "two")
    XCTAssertEqual(restored.reviews["one"]?.window?.frameDescriptor, frame)
    XCTAssertEqual(restored.reviews["one"]?.workspaceTitle, "Document review")
  }

  func testNewerHumanSelectionWinsOverLaggingSessionWithoutCompositionChange() async throws {
    let f = try Fixture()
    defer { f.close() }
    let workspace = f.makeWorkspace()
    let application = try await f.stage(in: workspace, drafts: [f.first, f.second])
    await workspace.reviewBridge.processReadyReviews()
    let review = try XCTUnwrap(workspace.reviews[application.workspaceID])
    let stale = workspace.session()
    review.selectDraft(path: f.first.path)
    XCTAssertNotEqual(
      workspace.session().reviews.first?.presentationRevision,
      stale.reviews.first?.presentationRevision)
    let restored = f.makeWorkspace()
    restored.restore(stale)
    XCTAssertEqual(restored.reviews[review.id]?.state.selectedDraftPath, f.first.path)
  }

  func testClaimAndPublishedPendingIntentAreNotAppliedPresentations() async throws {
    let f = try Fixture()
    defer { f.close() }
    let workspace = f.makeWorkspace()
    let application = try await f.stage(in: workspace, drafts: [f.first])
    let claim = try await f.send(.claim(title: "Claim only"), to: workspace)
    let claimedID = try XCTUnwrap(claim.workspaces.first?.id)
    let forged = [application.workspaceID, claimedID].map {
      ReviewWorkspaceSession(
        drafts: [.init(path: f.obsolete.path, role: .body)], selectedDraftPath: nil,
        frame: nil, id: $0)
    }
    let restarted = f.makeWorkspace()
    restarted.restore(.init(windows: [], frontmostFilePath: nil, reviews: forged))
    XCTAssertTrue(restarted.isEmpty)
    XCTAssertTrue(restarted.session().reviews.isEmpty)
    XCTAssertNotNil(
      restarted.reviewBridge.controller.pendingApplication(workspaceID: application.workspaceID))
  }

  func testClaimDoesNotReconcileStaleLiveCompositionBackOverAppliedCheckpoint() async throws {
    let f = try Fixture()
    defer { f.close() }
    let workspace = f.makeWorkspace()
    let first = try await f.stage(in: workspace, drafts: [f.first])
    await workspace.reviewBridge.processReadyReviews()
    // Simulate a durable commit followed by a missing UI step in the same process.
    workspace.reviewBridge.controller.presentationBlocker = { _ in nil }
    let second = try await f.stage(
      in: workspace, drafts: [f.second], workspaceID: first.workspaceID, title: "New")
    XCTAssertTrue(try workspace.reviewBridge.controller.markApplied(second))
    XCTAssertEqual(workspace.reviews[first.workspaceID]?.state.drafts.map(\.path), [f.first.path])
    _ = try await f.send(
      .claim(workspaceID: first.workspaceID, title: "Ownership only"), to: workspace)
    let committed = try XCTUnwrap(
      workspace.reviewBridge.controller.presentation(workspaceID: first.workspaceID))
    XCTAssertEqual(committed.title, "New")
    XCTAssertEqual(committed.drafts.map(\.path), [f.second.path])
  }

  func testFixedComparisonRecoversBeforeUIInstallDespiteMovedHEADAndStaleMetadata() async throws {
    let f = try Fixture()
    defer { f.close() }
    let workspace = f.makeWorkspace()
    let application = try await f.stage(
      in: workspace, drafts: [], checkout: true,
      comparison: .init(scope: .custom, base: "HEAD~1", target: "HEAD", sinceDivergence: false))
    XCTAssertTrue(try workspace.reviewBridge.controller.markApplied(application))
    let resolved = try XCTUnwrap(application.resolvedComparison)
    try f.git.write("a.swift", "third\n")
    try f.git.commit("Moved HEAD")
    try f.metadata.save(ReviewMetadata(selection: .init(scope: .staged)), root: f.git.root.path)
    let restored = f.makeWorkspace()
    restored.restore(.empty)
    let review = try XCTUnwrap(restored.reviews[f.git.root.path])
    try await waitUntil { review.model?.comparison != nil && review.model?.isLoading == false }
    XCTAssertEqual(review.model?.comparison?.oldEndpoint.revision, resolved.oldEndpoint.revision)
    XCTAssertEqual(review.model?.comparison?.newEndpoint.revision, resolved.newEndpoint.revision)
    XCTAssertEqual(review.model?.selection, resolved.selection)
  }

  func testManualOpenWithoutAComparisonChoiceFollowsTheFirstPiComparisonAfterRestart() async throws
  {
    let f = try Fixture()
    defer { f.close() }
    let original = f.makeWorkspace()
    let opened = try await original.openReview(f.git.root, focus: false)
    let fallback = try XCTUnwrap(opened.model)
    try await waitUntil { !fallback.isLoading && fallback.comparison != nil }
    XCTAssertEqual(fallback.comparisonView, .uncommitted)
    XCTAssertNil(fallback.agentComparison)
    original.closeAllForShutdown()

    let workspace = f.makeWorkspace()
    workspace.restore(.empty)
    let review = try XCTUnwrap(workspace.reviews[opened.id])
    try await waitUntil { review.model?.comparison != nil && review.model?.isLoading == false }
    let model = try XCTUnwrap(review.model)
    XCTAssertEqual(model.comparisonView, .uncommitted)
    XCTAssertNil(model.agentComparison)
    let firstPi = try await f.stage(
      in: workspace, drafts: [], workspaceID: review.id,
      comparison: .init(scope: .custom, base: "HEAD^", target: "HEAD"))
    await workspace.reviewBridge.processReadyReviews()
    XCTAssertEqual(model.agentComparison, firstPi.resolvedComparison)
    XCTAssertEqual(model.comparisonView, .pi)
    XCTAssertFalse(model.preference.agentUnseen)
    XCTAssertEqual(model.endpoints, firstPi.resolvedComparison?.endpoints)
  }

  func testUnpreparableInitialFallbackDoesNotCommitOrOpenTheCheckpoint() async throws {
    let f = try Fixture()
    defer { f.close() }
    let workspace = f.makeWorkspace()
    let first = try await f.stage(in: workspace, drafts: [], checkout: true)
    XCTAssertThrowsError(try workspace.reviewBridge.controller.markApplied(first))
    // A broken object is not an unborn HEAD. Preparing the default must still fail closed.
    try f.git.write(".git/refs/heads/main", String(repeating: "1", count: 40) + "\n")
    await workspace.reviewBridge.processReadyReviews()
    let controller = workspace.reviewBridge.controller
    XCTAssertNil(workspace.reviews[first.workspaceID])
    XCTAssertNil(controller.committedComparison(workspaceID: first.workspaceID))
    XCTAssertNil(controller.presentation(workspaceID: first.workspaceID))
    XCTAssertEqual(controller.pendingApplication(workspaceID: first.workspaceID), first)
    XCTAssertEqual(controller.updateBlocker(workspaceID: first.workspaceID)?.kind, .failure)
  }

  func testFirstOmittedComparisonIsUnpinnedAndAnExplicitUncommittedChoiceSticks() async throws {
    let f = try Fixture()
    defer { f.close() }
    let original = f.makeWorkspace()
    let first = try await f.stage(in: original, drafts: [], checkout: true)
    XCTAssertNil(first.resolvedComparison)
    try f.git.write("a.swift", "third\n")
    try f.git.commit("third")
    await original.reviewBridge.processReadyReviews()
    let model = try XCTUnwrap(original.reviews[first.workspaceID]?.model)
    XCTAssertEqual(model.comparisonView, .uncommitted)
    XCTAssertNil(model.agentComparison)
    XCTAssertNil(model.endpoints)
    XCTAssertEqual(model.comparison?.oldEndpoint.revision, model.repository.headRevision())
    XCTAssertTrue(
      original.reviewBridge.controller.followsAgentComparison(workspaceID: first.workspaceID))
    // Clicking the already-highlighted fallback is an explicit choice.
    model.showView(.uncommitted)
    try await waitUntil { !model.isLoading && model.preference.view == .uncommitted }
    original.closeAllForShutdown()

    let workspace = f.makeWorkspace()
    workspace.restore(.empty)
    let review = try XCTUnwrap(workspace.reviews[first.workspaceID])
    try await waitUntil { review.model?.comparison != nil && review.model?.isLoading == false }
    let restored = try XCTUnwrap(review.model)
    XCTAssertNil(restored.agentComparison)
    let read = restored.comparisonReadAt
    _ = try await f.stage(in: workspace, drafts: [], workspaceID: review.id)
    await workspace.reviewBridge.processReadyReviews()
    XCTAssertNil(restored.agentComparison)
    XCTAssertEqual(restored.comparisonReadAt, read)
    let pi = try await f.stage(
      in: workspace, drafts: [], workspaceID: review.id, comparison: .init(scope: .committed))
    await workspace.reviewBridge.processReadyReviews()
    XCTAssertEqual(restored.agentComparison, pi.resolvedComparison)
    XCTAssertEqual(restored.comparisonView, .uncommitted)
    XCTAssertEqual(restored.comparisonReadAt, read)
    XCTAssertTrue(restored.preference.agentUnseen)
  }

  func testCheckpointBaseIsRememberedWithoutRelabelingOrReplacingTheManualDiff() async throws {
    let f = try Fixture()
    defer { f.close() }
    try f.git.git(["branch", "stack-parent", "HEAD^"])
    let original = f.makeWorkspace()
    let opened = try await original.openReview(f.git.root, focus: false)
    let model = try XCTUnwrap(opened.model)
    try await waitUntil { !model.isLoading && model.comparison != nil }
    model.chooseBase("main")
    try await waitUntil { !model.isLoading && model.comparisonView == .base }
    let shown = try XCTUnwrap(model.comparison?.oldEndpoint)
    _ = try await f.stage(
      in: original, drafts: [], workspaceID: opened.id,
      comparison: .init(scope: .committed, base: "stack-parent"))
    await original.reviewBridge.processReadyReviews()
    XCTAssertEqual(model.preference.base, ReviewBaseChoice(ref: "stack-parent", source: .pi))
    XCTAssertEqual(model.baseTitle, "vs main")
    XCTAssertEqual(model.historyBase, "main")
    XCTAssertEqual(model.comparison?.oldEndpoint, shown)
    XCTAssertEqual(model.emptyComparisonMessage, "No changes since main")
    original.closeAllForShutdown()

    // The named base can disappear while closed. Restore the actual view; neither a failed
    // explicit Refresh nor a failed base selection may commit an unseen replacement.
    try f.git.git(["branch", "-D", "stack-parent"])
    let workspace = f.makeWorkspace()
    workspace.restore(.empty)
    let review = try XCTUnwrap(workspace.reviews[opened.id])
    try await waitUntil { review.model?.comparison != nil && review.model?.isLoading == false }
    let restored = try XCTUnwrap(review.model)
    XCTAssertEqual(restored.baseTitle, "vs main")
    let read = restored.comparisonReadAt
    restored.refresh()
    try await waitUntil { !restored.isLoading }
    XCTAssertNotNil(restored.error)
    XCTAssertTrue(restored.showingBaseChooser)
    XCTAssertEqual(restored.baseDraft, "stack-parent")
    XCTAssertEqual(restored.baseTitle, "vs main")
    XCTAssertEqual(restored.comparisonReadAt, read)
    XCTAssertEqual(restored.comparison?.oldEndpoint, shown)
    XCTAssertEqual(
      workspace.reviewBridge.controller.committedComparison(workspaceID: opened.id)?.selection.base,
      "main")
    try f.git.git(["branch", "stack-parent", "HEAD^"])
    restored.showingBaseChooser = false
    restored.refresh()
    try await waitUntil { !restored.isLoading }
    XCTAssertNil(restored.error)
    XCTAssertEqual(restored.baseTitle, "vs stack-parent")
    XCTAssertEqual(restored.comparison?.selection.base, "stack-parent")
    XCTAssertEqual(
      restored.comparison?.oldEndpoint.revision, restored.repository.mergeBase("stack-parent"))
    XCTAssertEqual(restored.comparisonView, .base)
    XCTAssertTrue(restored.preference.agentUnseen)

    // Reselect also prepares the latest named base rather than the previous selection.
    _ = try await f.stage(
      in: workspace, drafts: [], workspaceID: opened.id,
      comparison: .init(scope: .branchAndLocal, base: "main", sinceDivergence: true))
    await workspace.reviewBridge.processReadyReviews()
    XCTAssertEqual(restored.baseTitle, "vs stack-parent")
    restored.showView(.base)
    try await waitUntil { !restored.isLoading }
    XCTAssertEqual(restored.baseTitle, "vs main")
    XCTAssertEqual(restored.comparison?.oldEndpoint, shown)
  }

  func testGUIApplyCommitsNewComparisonAndRetainsNamedChoiceUnpinnedOnRestart() async throws {
    let f = try Fixture()
    defer { f.close() }
    let workspace = f.makeWorkspace()
    _ = try await f.stage(
      in: workspace, drafts: [], checkout: true,
      comparison: .init(scope: .custom, base: "HEAD~1", target: "HEAD", sinceDivergence: false))
    await workspace.reviewBridge.processReadyReviews()
    let review = try XCTUnwrap(workspace.reviews[f.git.root.path])
    let model = try XCTUnwrap(review.model)
    let stale = workspace.session()
    model.showingComparisonEditor = true
    model.comparisonDraft.scope = .staged
    model.applyComparisonDraft()
    try await waitUntil { !model.isLoading }
    XCTAssertNil(model.comparisonEditorError)
    XCTAssertEqual(model.selection.scope, .staged)
    XCTAssertNil(model.endpoints)
    // Preferences are deliberately older than the committed GUI comparison.
    try f.metadata.save(ReviewMetadata(selection: .init(scope: .custom)), root: f.git.root.path)
    let restored = f.makeWorkspace()
    restored.restore(stale)
    let recovered = try XCTUnwrap(restored.reviews[f.git.root.path])
    try await waitUntil {
      recovered.model?.comparison != nil && recovered.model?.isLoading == false
    }
    XCTAssertEqual(recovered.model?.selection.scope, .staged)
    XCTAssertNil(recovered.model?.endpoints)
  }

  func testRetiredThenFreshClaimCannotResurrectOldSessionAtReusedCheckoutID() async throws {
    let f = try Fixture()
    defer { f.close() }
    let workspace = f.makeWorkspace()
    let review = try await workspace.openReview(f.git.root, focus: false)
    try await waitUntil { review.model?.isLoading == false }
    try workspace.attachDraft(f.obsolete, to: review, role: .body, focus: false)
    let stale = workspace.session()
    review.finishClosing()
    try workspace.retireReview(try XCTUnwrap(workspace.reviewRetirementCandidates().first))
    _ = try await f.send(.heartbeat(interactive: true, cwd: f.git.root.path), to: workspace)
    _ = try await f.send(.claim(checkout: f.git.root.path), to: workspace)
    let claimed = f.makeWorkspace()
    claimed.restore(stale)
    XCTAssertTrue(claimed.isEmpty)
    let application = try await f.stage(
      in: workspace, drafts: [f.first], workspaceID: review.id, title: "Recreated")
    let fallback = try AgentReviewResolvedComparison.resolve(
      root: f.git.root.path, comparison: .init(scope: .uncommitted))
    XCTAssertTrue(
      try workspace.reviewBridge.controller.markApplied(application, initialComparison: fallback))
    let recreated = f.makeWorkspace()
    recreated.restore(stale)
    XCTAssertEqual(recreated.reviews[review.id]?.state.drafts.map(\.path), [f.first.path])
    XCTAssertEqual(recreated.reviews[review.id]?.workspaceTitle, "Recreated")
  }

  func testLegacySessionFallbackMigratesClosesAndRemovalsOnlyOnce() throws {
    let f = try Fixture()
    defer { f.close() }
    var state = AgentReviewPersistedState(profile: "default", savedAt: Date())
    var legacy = AgentReviewWorkspace(id: "legacy", title: "Ledger title", root: nil)
    legacy.presentationVersion = nil
    legacy.isOpen = true
    legacy.displayedCheckpointID = "old-applied"
    legacy.drafts = [.init(path: f.obsolete.path, role: .body)]
    state.workspaces[legacy.id] = legacy
    try f.store.save(state)
    let session = ReviewWorkspaceSession(
      drafts: [], selectedDraftPath: nil, frame: nil,
      isOpen: false, id: legacy.id, title: "Human closed")
    let workspace = f.makeWorkspace()
    workspace.restore(.init(windows: [], frontmostFilePath: nil, reviews: [session]))
    XCTAssertTrue(workspace.isEmpty)
    XCTAssertEqual(workspace.session().reviews.first?.title, "Human closed")
    var stale = session
    stale.isOpen = true
    stale.drafts = legacy.drafts.map { .init(path: $0.path, role: $0.role) }
    let restarted = f.makeWorkspace()
    restarted.restore(.init(windows: [], frontmostFilePath: nil, reviews: [stale]))
    XCTAssertTrue(restarted.isEmpty)
    XCTAssertEqual(restarted.session().reviews.first?.drafts, [])
    XCTAssertNotNil(
      try f.store.loadWorkspace(id: legacy.id)?.presentation)
  }

  func testLegacyGUIComparisonImportsPreferencesOnceRatherThanOlderLedgerPins() async throws {
    let f = try Fixture()
    defer { f.close() }
    var state = AgentReviewPersistedState(profile: "default", savedAt: Date())
    var legacy = AgentReviewWorkspace(id: f.git.root.path, title: "Legacy", root: f.git.root.path)
    legacy.presentationVersion = nil
    legacy.isOpen = true
    legacy.comparison = try .resolve(
      root: f.git.root.path,
      comparison: .init(scope: .custom, base: "HEAD~1", target: "HEAD", sinceDivergence: false))
    state.workspaces[legacy.id] = legacy
    try f.store.save(state)
    try f.metadata.save(ReviewMetadata(selection: .init(scope: .staged)), root: legacy.id)
    let saved = ReviewWorkspaceSession(
      root: legacy.root, drafts: [], selectedDraftPath: nil, frame: nil)
    let workspace = f.makeWorkspace()
    workspace.restore(.init(windows: [], frontmostFilePath: nil, reviews: [saved]))
    let review = try XCTUnwrap(workspace.reviews[legacy.id])
    try await waitUntil { review.model?.comparison != nil && review.model?.isLoading == false }
    XCTAssertEqual(review.model?.selection.scope, .staged)
    XCTAssertNil(review.model?.endpoints)
    workspace.closeAllForShutdown()
    try f.metadata.save(ReviewMetadata(selection: .init(scope: .uncommitted)), root: legacy.id)
    let restarted = f.makeWorkspace()
    restarted.restore(.empty)
    let recovered = try XCTUnwrap(restarted.reviews[legacy.id])
    try await waitUntil {
      recovered.model?.comparison != nil && recovered.model?.isLoading == false
    }
    XCTAssertEqual(recovered.model?.selection.scope, .staged)
  }

  func testLegacyAppliedRowRecoversWithoutSessionButUnpresentedRowDoesNot() throws {
    let f = try Fixture()
    defer { f.close() }
    var state = AgentReviewPersistedState(profile: "default", savedAt: Date())
    var applied = AgentReviewWorkspace(id: "applied", title: "Applied", root: nil)
    applied.presentationVersion = nil
    applied.isOpen = true
    applied.displayedCheckpointID = "committed"
    applied.drafts = [.init(path: f.first.path, role: .body)]
    var claimed = AgentReviewWorkspace(id: "claimed", title: "Claimed", root: nil)
    claimed.presentationVersion = nil
    state.workspaces = [applied.id: applied, claimed.id: claimed]
    try f.store.save(state)
    let workspace = f.makeWorkspace()
    workspace.restore(.empty)
    XCTAssertEqual(workspace.orderedReviews.map(\.id), [applied.id])
    XCTAssertEqual(workspace.reviews[applied.id]?.state.drafts.map(\.path), [f.first.path])
    XCTAssertNotNil(workspace.reviews[applied.id]?.state.drafts.first?.resourceID)
  }

  func testPersistenceFailureDoesNotApplyCheckpointOrCloseAndRetryKeepsHumanRemoval() async throws {
    let f = try Fixture()
    defer { f.close() }
    let workspace = f.makeWorkspace()
    let application = try await f.stage(in: workspace, drafts: [f.first, f.second])
    f.failWrites = true
    XCTAssertThrowsError(try workspace.reviewBridge.controller.markApplied(application))
    XCTAssertNil(
      workspace.reviewBridge.controller.presentation(workspaceID: application.workspaceID))
    let failed = f.makeWorkspace()
    failed.restore(.empty)
    XCTAssertTrue(failed.isEmpty)
    f.failWrites = false
    try workspace.reviewBridge.controller.retryPersistence()
    await workspace.reviewBridge.processReadyReviews()
    let review = try XCTUnwrap(workspace.reviews[application.workspaceID])
    let stale = workspace.session()
    f.failWrites = true
    review.finishClosing()
    XCTAssertFalse(review.isClosed)
    XCTAssertEqual(
      workspace.reviewBridge.controller.presentation(workspaceID: review.id)?.isOpen, true)
    f.failWrites = false
    review.presentationModel.onRetry?()
    XCTAssertNil(review.presentationModel.error)
    let document = try XCTUnwrap(review.drafts.first?.document)
    f.failWrites = true
    document.finishClosing()
    XCTAssertNotNil(review.presentationModel.error)
    f.failWrites = false
    review.presentationModel.onRetry?()
    let restored = f.makeWorkspace()
    restored.restore(stale)
    XCTAssertEqual(restored.reviews[review.id]?.state.drafts.map(\.path), [f.second.path])
  }

  func testBridgeTickSettlesExpiredRegistrationEvenWithoutAppliedOrPendingReviews() async throws {
    let f = try Fixture()
    defer { f.close() }
    let workspace = f.makeWorkspace()
    _ = try await f.send(.heartbeat(interactive: true, cwd: f.git.root.path), to: workspace)
    XCTAssertTrue(
      workspace.handleControlRequest(
        .init(
          command: .sessionRegister,
          sessionID: "session", protocolVersion: ControlEndpoint.protocolVersion,
          clientID: "client",
          activityGeneration: 1, activityActive: true)
      ).ok)
    let document = workspace.open(f.first, focus: false)
    document.tab.associate(withSessionID: "session", activityActive: true)
    await workspace.reviewBridge.processReadyReviews()
    XCTAssertTrue(document.tab.isSessionActivityActive)
    f.now += AgentReviewController.leaseDuration + 1
    await workspace.reviewBridge.processReadyReviews()
    XCTAssertFalse(document.tab.isSessionActivityActive)
    XCTAssertNil(workspace.registeredSessions["session"]?.activeGeneration)
    XCTAssertTrue(workspace.reviews.isEmpty)
  }

  func testIncludeUntrackedInCommitsSurvivesRestartWithoutReplacingThePick() async throws {
    let f = try Fixture()
    defer { f.close() }
    let workspace = f.makeWorkspace()
    let review = try await workspace.openReview(f.git.root, focus: false)
    let model = try XCTUnwrap(review.model)
    try await waitUntil { !model.isLoading && model.canShowCommits }
    let first = try XCTUnwrap(model.history.last?.revision)
    model.selectCommits([first])
    try await waitUntil { !model.isLoading && model.preference.commits?.newest == first }
    let read = model.comparisonReadAt
    model.setIncludeUntracked(false)
    XCTAssertFalse(model.preference.includeUntracked)
    XCTAssertEqual(model.comparisonReadAt, read)
    workspace.closeAllForShutdown()

    let restarted = f.makeWorkspace()
    restarted.restore(.empty)
    let recovered = try XCTUnwrap(restarted.reviews[review.id])
    try await waitUntil {
      recovered.model?.isLoading == false && recovered.model?.comparison != nil
    }
    let resumed = try XCTUnwrap(recovered.model)
    XCTAssertEqual(resumed.comparisonView, .commits)
    XCTAssertEqual(resumed.preference.commits?.newest, first)
    XCTAssertEqual(resumed.comparison?.newEndpoint.revision, first)
    XCTAssertFalse(resumed.preference.includeUntracked)
  }

  func testStagedPreferenceOnlySaveAndAdvancedWorkingTreeChoiceAreTransactional() async throws {
    let f = try Fixture()
    defer { f.close() }
    let workspace = f.makeWorkspace()
    let controller = workspace.reviewBridge.controller
    let review = try await workspace.openReview(f.git.root, focus: false)
    let model = try XCTUnwrap(review.model)
    try await waitUntil { !model.isLoading && model.comparison != nil }
    model.showOther(.staged)
    try await waitUntil { !model.isLoading && model.selection.scope == .staged }
    let read = model.comparisonReadAt
    let staged = model.selection
    f.failWrites = true
    model.setIncludeUntracked(false)
    XCTAssertNotNil(model.error)
    XCTAssertTrue(model.preference.includeUntracked)
    XCTAssertEqual(controller.comparisonPreference(workspaceID: review.id)?.includeUntracked, true)
    XCTAssertEqual(model.comparisonReadAt, read)
    f.failWrites = false
    try controller.retryPersistence()
    model.setIncludeUntracked(false)
    XCTAssertNil(model.error)
    XCTAssertFalse(model.preference.includeUntracked)
    XCTAssertEqual(controller.committedComparison(workspaceID: review.id)?.selection, staged)
    XCTAssertEqual(model.comparisonReadAt, read)

    model.showingComparisonEditor = true
    model.comparisonDraft.scope = .uncommitted
    XCTAssertFalse(model.comparisonDraft.includeUntracked)
    model.comparisonDraft.includeUntracked = true
    model.applyComparisonDraft()
    XCTAssertFalse(model.canSetIncludeUntracked)
    model.setIncludeUntracked(true)  // Cannot commit against the still-displayed Staged view.
    XCTAssertEqual(controller.comparisonPreference(workspaceID: review.id)?.includeUntracked, false)
    try await waitUntil { !model.showingComparisonEditor && !model.isLoading }
    XCTAssertTrue(model.preference.includeUntracked)
    XCTAssertTrue(model.visibleFiles.contains(where: \.isUntracked))
    XCTAssertEqual(controller.comparisonPreference(workspaceID: review.id)?.includeUntracked, true)
    model.setIncludeUntracked(false)
    try await waitUntil { !model.isLoading }
    XCTAssertFalse(model.selection.includeUntracked)
    XCTAssertFalse(model.visibleFiles.contains(where: \.isUntracked))
    XCTAssertEqual(controller.comparisonPreference(workspaceID: review.id)?.includeUntracked, false)
  }

  func testIncludeUntrackedKeepsPisSuppliedWorkingTreeSelectionAndPinsAcrossRestart() async throws {
    let f = try Fixture()
    defer { f.close() }
    try f.git.git(["branch", "checkpoint-base", "HEAD^"])
    let workspace = f.makeWorkspace()
    let application = try await f.stage(
      in: workspace, drafts: [], checkout: true,
      comparison: .init(scope: .branchAndLocal, base: "checkpoint-base", includeUntracked: true))
    await workspace.reviewBridge.processReadyReviews()
    let pi = try XCTUnwrap(application.suppliedComparison)
    let id = application.workspaceID
    let model = try XCTUnwrap(workspace.reviews[id]?.model)
    let read = model.comparisonReadAt
    try f.git.git(["branch", "-D", "checkpoint-base"])
    model.setIncludeUntracked(false)
    XCTAssertFalse(model.preference.includeUntracked)
    XCTAssertEqual(model.comparisonReadAt, read)
    XCTAssertTrue(model.visibleFiles.contains(where: \.isUntracked))
    workspace.closeAllForShutdown()

    let restarted = f.makeWorkspace()
    restarted.restore(.empty)
    let recovered = try XCTUnwrap(restarted.reviews[id])
    try await waitUntil {
      recovered.model?.isLoading == false && recovered.model?.comparison != nil
    }
    let resumed = try XCTUnwrap(recovered.model)
    XCTAssertFalse(resumed.preference.includeUntracked)
    XCTAssertEqual(resumed.comparisonView, .pi)
    XCTAssertEqual(resumed.selection, pi.selection)
    XCTAssertEqual(resumed.endpoints, pi.endpoints)
    XCTAssertEqual(resumed.agentComparison, pi)
    XCTAssertTrue(resumed.visibleFiles.contains(where: \.isUntracked))
    let resumedRead = resumed.comparisonReadAt
    resumed.showingComparisonEditor = true
    XCTAssertFalse(resumed.comparisonDraft.includeUntracked)
    resumed.comparisonDraft.includeUntracked = true
    resumed.applyComparisonDraft()
    XCTAssertFalse(resumed.showingComparisonEditor)
    XCTAssertEqual(resumed.comparisonReadAt, resumedRead)
    XCTAssertTrue(resumed.preference.includeUntracked)
    XCTAssertEqual(
      restarted.reviewBridge.controller.committedComparison(workspaceID: id)?.agentComparison, pi)
  }

  func testFailedGUIComparisonCommitRetainsDisplayedComparison() async throws {
    let f = try Fixture()
    defer { f.close() }
    let workspace = f.makeWorkspace()
    let review = try await workspace.openReview(f.git.root, focus: false)
    let model = try XCTUnwrap(review.model)
    try await waitUntil { !model.isLoading && model.comparison != nil }
    let original = model.selection
    f.failWrites = true
    model.showingComparisonEditor = true
    model.comparisonDraft.scope = .staged
    model.applyComparisonDraft()
    try await waitUntil { !model.isLoading }
    XCTAssertEqual(model.selection, original)
    XCTAssertNotNil(model.comparisonEditorError)
    f.failWrites = false
    try workspace.reviewBridge.controller.retryPersistence()
    let restarted = f.makeWorkspace()
    restarted.restore(.empty)
    let recovered = try XCTUnwrap(restarted.reviews[review.id])
    try await waitUntil {
      recovered.model?.comparison != nil && recovered.model?.isLoading == false
    }
    XCTAssertEqual(recovered.model?.selection, original)
  }

  @MainActor
  private final class Fixture {
    let git: GitReviewFixture
    let metadata: ReviewMetadataStore
    let first: URL
    let second: URL
    let obsolete: URL
    let missing: URL
    var failWrites = false
    var now = Date()
    var workspaces: [WorkspaceController] = []
    lazy var store = AgentReviewStore(
      fileURL: git.root.appendingPathComponent(".git/ledger.sqlite")
    ) {
      [unowned self] _ in
      if failWrites { throw AgentReviewError(message: "Injected presentation failure") }
    }

    init() throws {
      git = try GitReviewFixture()
      try git.write("a.swift", "first\n")
      try git.commit("First")
      try git.write("a.swift", "second\n")
      try git.commit("Second")
      metadata = ReviewMetadataStore(directory: git.root.appendingPathComponent(".git/reviews"))
      first = git.root.appendingPathComponent("first.md")
      second = git.root.appendingPathComponent("second.md")
      obsolete = git.root.appendingPathComponent("obsolete.md")
      missing = git.root.appendingPathComponent("missing.md")
      for path in [first, second, obsolete] {
        try "Draft\n".write(to: path, atomically: true, encoding: .utf8)
      }
    }

    func makeWorkspace() -> WorkspaceController {
      let workspace = WorkspaceController(
        suppressWindowPresentation: true, reviewStore: metadata, agentStore: store,
        reviewClock: { [unowned self] in now })
      workspaces.append(workspace)
      return workspace
    }

    func send(_ operation: ReviewControlOperation, to workspace: WorkspaceController) async throws
      -> ReviewControlResult
    {
      let response = await workspace.reviewBridge.handle(
        .init(
          command: .review, sessionID: "session",
          protocolVersion: ControlEndpoint.protocolVersion, clientID: "client",
          requestID: UUID().uuidString,
          review: operation))
      guard response.ok, let result = response.review else {
        throw GitReviewError(message: response.error ?? "Missing control result")
      }
      return result
    }

    func stage(
      in workspace: WorkspaceController, drafts: [URL], workspaceID: String? = nil,
      checkout: Bool = false, title: String = "Review", comparison: ReviewComparison? = nil,
      targetURL: String? = nil
    ) async throws -> AgentReviewApplication {
      _ = try await send(.heartbeat(interactive: true, cwd: git.root.path), to: workspace)
      let claim = try await send(
        .claim(workspaceID: workspaceID, checkout: checkout ? git.root.path : nil, title: title),
        to: workspace)
      let owner = try XCTUnwrap(claim.workspaces.first)
      let epoch = try XCTUnwrap(owner.epoch)
      let remove = owner.drafts.map(\.path).filter { !drafts.map(\.path).contains($0) }
      let checkpoint = ReviewCheckpoint(
        id: UUID().uuidString, title: title, targetURL: targetURL, comparison: comparison,
        drafts: drafts.map { .init(path: $0.path, role: .draft) }, remove: remove,
        selected: drafts.last?.path, focus: false)
      _ = try await send(
        .stage(workspaceID: owner.id, epoch: epoch, checkpoint: checkpoint), to: workspace)
      _ = try await send(
        .publish(workspaceID: owner.id, epoch: epoch, checkpointID: checkpoint.id), to: workspace)
      return try XCTUnwrap(
        workspace.reviewBridge.controller.readyApplication(workspaceID: owner.id))
    }

    func close() {
      failWrites = false
      for workspace in workspaces {
        for review in workspace.orderedReviews { review.presentationModel.error = nil }
        workspace.closeAllForShutdown()
      }
      git.remove()
    }
  }
}
