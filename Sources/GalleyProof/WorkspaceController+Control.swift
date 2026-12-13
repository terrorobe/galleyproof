import Foundation

struct PiSessionRegistration {
  let clientID: String
  var latestGeneration = 0
  var settledGeneration = 0
  var activeGeneration: Int?
}

extension WorkspaceController {
  func handleDirtyCheck(_ request: ControlRequest) async -> ControlResponse {
    guard request.protocolVersion == ControlEndpoint.protocolVersion,
      let path = request.path, path.hasPrefix("/"), !path.utf8.contains(0)
    else {
      return .live(error: "A dirty check requires an absolute path and current protocol version.")
    }
    let target = URL(fileURLWithPath: path).canonicalFileURL
    guard let controller = controllers.first(where: { $0.fileURL == target }) else {
      return .live(dirty: false)
    }
    do { return .live(dirty: try await controller.tab.liveDirtyState()) } catch {
      return .live(error: "Could not inspect editor state: \(error.localizedDescription)")
    }
  }

  func handleControlRequest(_ request: ControlRequest) -> ControlResponse {
    var closedPaths: [String] = []
    if hasPendingClose, [.open, .close, .closeAll].contains(request.command) {
      return controlResponse(
        error: "A close operation is in progress. Try again after it finishes.")
    }
    switch request.command {
    case .list:
      if request.listDetail == .probe { return .live() }
      return controlResponse(pathsOnly: request.listDetail == .paths)
    case .open:
      guard let path = request.path, FileManager.default.isReadableFile(atPath: path) else {
        return controlResponse(error: "Open requires a readable file path.")
      }
      openWithoutChangingSelection(URL(fileURLWithPath: path))
    case .reviewOpen, .review:
      return .live(error: "Repository reviews require the asynchronous review handler.")
    case .checkDirty:
      return .live(error: "Dirty checks require the asynchronous control handler.")
    case .close:
      guard let path = request.path else {
        return controlResponse(error: "The close command requires a file path.")
      }
      let target = URL(fileURLWithPath: path).canonicalFileURL
      guard let controller = controllers.first(where: { $0.fileURL == target }) else {
        let matches = orderedReviews.compactMap { review in
          review.state.drafts.first { URL(fileURLWithPath: $0.path).canonicalFileURL == target }
            .map { (review, $0.path) }
        }
        if let error = feedbackCloseError(in: matches.map(\.0)) {
          return controlResponse(error: error)
        }
        for (review, path) in matches {
          review.removeUnavailableAttachment(path: path)
          closedPaths.append(path)
        }
        return closedPaths.isEmpty
          ? controlResponse(error: "No open tab matches \(path).")
          : controlResponse(closedPaths: Array(Set(closedPaths)).sorted())
      }
      guard !controller.tab.hasUnsavedEdits, controller.tab.displayMode != .edit,
        !controller.tab.isTransitioning, !controller.tab.isSaving
      else {
        return controlResponse(
          error: "Editor activity in \(path). Save or leave Edit in Galley Proof first.")
      }
      if let review = controller.reviewWorkspace, let error = feedbackCloseError(in: [review]) {
        return controlResponse(error: error)
      }
      closedPaths = [controller.fileURL.path]
      controller.requestClose()
    case .closeAll:
      guard
        !controllers.contains(where: {
          $0.tab.hasUnsavedEdits || $0.tab.displayMode == .edit || $0.tab.isTransitioning
            || $0.tab.isSaving
        })
      else {
        return controlResponse(
          error: "An editor is open. Save or leave Edit in Galley Proof first.")
      }
      if let error = feedbackCloseError(in: orderedReviews.filter { !$0.state.drafts.isEmpty }) {
        return controlResponse(error: error)
      }
      closedPaths = Array(Set(session().openFilePaths)).sorted()
      // Close Markdown documents; repository workspaces and code feedback remain open.
      closeAllDocuments()
    case .sessionRegister:
      guard let sessionID = request.sessionID, let clientID = request.clientID else {
        return .live(error: "Session registration requires session and client IDs.")
      }
      guard request.protocolVersion == ControlEndpoint.protocolVersion else {
        return .live(error: "Unsupported control protocol version.")
      }
      if request.activityActive != nil || request.activityGeneration != nil {
        guard request.activityActive != nil, let generation = request.activityGeneration,
          generation >= 0
        else {
          return .live(
            error: "Session activity state requires an active flag and generation.")
        }
      }
      if let registration = registeredSessions[sessionID], registration.clientID != clientID,
        reviewBridge.controller.connectionIsActive(
          sessionID: sessionID, clientID: registration.clientID)
      {
        return .live(error: "This session already has a healthy interactive runtime.")
      }
      let wasActive = registeredSessions[sessionID]?.activeGeneration != nil
      if registeredSessions[sessionID]?.clientID != clientID {
        settleSession(sessionID)
        registeredSessions[sessionID] = PiSessionRegistration(clientID: clientID)
      }
      if let active = request.activityActive, let generation = request.activityGeneration {
        updateSessionActivity(sessionID, generation: generation, active: active)
      }
      if wasActive != (registeredSessions[sessionID]?.activeGeneration != nil) {
        reviewBridge.sessionActivityChanged(sessionID)
      }
      return .live()
    case .sessionActivityStart, .sessionActivitySettled:
      guard let sessionID = request.sessionID, let generation = request.activityGeneration,
        generation > 0, matchingRegistration(for: request, sessionID: sessionID) != nil
      else {
        return .live(
          error: "Session activity requires a current registration and generation.")
      }
      let wasActive = registeredSessions[sessionID]?.activeGeneration != nil
      updateSessionActivity(
        sessionID, generation: generation, active: request.command == .sessionActivityStart)
      if wasActive != (registeredSessions[sessionID]?.activeGeneration != nil) {
        reviewBridge.sessionActivityChanged(sessionID)
      }
      return .live()
    case .sessionShutdown:
      guard let sessionID = request.sessionID,
        matchingRegistration(for: request, sessionID: sessionID) != nil
      else { return .live() }
      settleSession(sessionID)
      if registeredSessions.removeValue(forKey: sessionID)?.activeGeneration != nil {
        reviewBridge.sessionActivityChanged(sessionID)
      }
      return .live()
    }
    return controlResponse(closedPaths: closedPaths)
  }

  /// Lease health gates activity, but does not acknowledge edits or publish pending checkpoints.
  func reconcileSessionActivity(using controller: AgentReviewController) {
    for (sessionID, var registration) in registeredSessions {
      guard registration.activeGeneration != nil,
        !controller.connectionIsActive(sessionID: sessionID, clientID: registration.clientID)
      else { continue }
      // Expiry is not a terminal idle report: a healthy registration can restore this generation.
      registration.activeGeneration = nil
      registeredSessions[sessionID] = registration
      settleSession(sessionID)
      reviewBridge.sessionActivityChanged(sessionID)
    }
  }

  private func updateSessionActivity(_ sessionID: String, generation: Int, active: Bool) {
    guard var registration = registeredSessions[sessionID],
      generation >= registration.latestGeneration,
      !active || generation > registration.settledGeneration
    else { return }
    let activeGeneration = active ? generation : nil
    let changed = registration.activeGeneration != activeGeneration
    if changed { settleSession(sessionID) }
    registration.latestGeneration = generation
    if !active { registration.settledGeneration = generation }
    registration.activeGeneration = activeGeneration
    registeredSessions[sessionID] = registration
    // Newly associated documents take the current registration at association time. Only an
    // activity edge (including resumption after lease expiry) needs to revisit existing tabs.
    guard changed else { return }
    for controller in controllers where controller.tab.associatedSessionID == sessionID {
      controller.tab.associate(withSessionID: sessionID, activityActive: active)
    }
  }

  private func matchingRegistration(for request: ControlRequest, sessionID: String)
    -> PiSessionRegistration?
  {
    guard request.protocolVersion == ControlEndpoint.protocolVersion,
      let clientID = request.clientID,
      let registration = registeredSessions[sessionID], registration.clientID == clientID
    else { return nil }
    return registration
  }

  private func settleSession(_ sessionID: String) {
    for controller in controllers where controller.tab.associatedSessionID == sessionID {
      controller.tab.settleSessionActivity()
    }
  }

  /// A synchronous control reply must not report tabs closed if their save barrier failed.
  private func feedbackCloseError(in reviews: [ReviewWorkspaceWindow]) -> String? {
    for review in reviews {
      if review.presentationModel.isSubmitting { return "Feedback submission is in progress." }
      if !reviewBridge.flushFeedback(in: review) {
        return review.presentationModel.error ?? "Feedback was not saved."
      }
    }
    return nil
  }

  /// Consult the live registration and ownership index: the toolbar's isWorking projection can
  /// still be waiting for its next main-actor turn when the installer requests an inventory.
  var hasWorkingReviewOwner: Bool {
    registeredSessions.contains { session, registration in
      guard registration.activeGeneration != nil else { return false }
      let ledger = reviewBridge.controller
      return ledger.ownedWorkspaceIDs(session: session).contains { id in
        guard
          let epoch = ledger.activeOwnerEpoch(
            workspaceID: id, sessionID: session, clientID: registration.clientID)
        else { return false }
        return reviews[id] != nil
          || reviewBridge.hasPendingStage(workspaceID: id, sessionID: session, epoch: epoch)
      }
    }
  }

  private var reviewBlocksUnattendedQuit: Bool {
    if hasPendingClose || hasPendingRestoration || hasWorkingReviewOwner { return true }
    guard !reviews.isEmpty else { return false }
    return reviewBridge.controller.persistenceError != nil
      || reviews.values.contains(where: \.blocksUnattendedQuit)
  }

  func controlResponse(closedPaths: [String] = [], error: String? = nil, pathsOnly: Bool = false)
    -> ControlResponse
  {
    var index = 0
    var tabs: [ControlTab] = []
    for (windowIndex, group) in documentGroups.enumerated() {
      let selected = selectedController(in: group)
      for controller in group {
        index += 1
        if pathsOnly {
          tabs.append(
            ControlTab(
              index: index, window: windowIndex + 1, path: controller.fileURL.path,
              selected: controller === selected))
          continue
        }
        tabs.append(
          ControlTab(
            index: index, window: windowIndex + 1, path: controller.fileURL.path,
            selected: controller === selected, title: controller.displayTitle,
            contentAttached: controller.containsOwnWebView,
            renderedPath: controller.tab.webView.title.flatMap { $0.isEmpty ? nil : $0 },
            sessionID: controller.tab.associatedSessionID,
            versionCount: controller.tab.versions.filter { !$0.isSyntheticBaseline }.count,
            working: controller.tab.isSessionActivityActive, dirty: controller.tab.hasUnsavedEdits,
            editing: controller.tab.displayMode == .edit || controller.tab.isTransitioning
              || controller.tab.isSaving))
      }
    }
    return ControlResponse(
      ok: error == nil, running: true, tabs: tabs, closedPaths: closedPaths,
      error: error,
      reviews: pathsOnly || reviews.isEmpty ? nil : orderedReviews.map { $0.session() },
      reviewBusy: pathsOnly ? nil : reviewBlocksUnattendedQuit)
  }
}
