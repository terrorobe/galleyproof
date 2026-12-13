import Foundation

extension DraftPostingState {
  var postingTone: WorkspaceTone {
    switch self {
    case .checking: .progress
    case .unposted: .pendingPublication
    case .upToDate: .positive
    case .stale, .unableToVerify: .attention
    }
  }
}

extension DocumentDisplayMode {
  /// User-facing names are independent of persisted and control-protocol raw values.
  var title: String {
    switch self {
    case .preview: "Preview"
    case .raw: "Saved source"
    case .edit: "Editing source"
    case .changes: "Changes"
    }
  }

  static var readOnlyModes: [Self] { [.preview, .raw, .changes] }
}

extension DocumentTab {
  /// An editor is not a selected read-only source mode.
  var selectedReadOnlyMode: DocumentDisplayMode? {
    displayMode == .edit ? nil : displayMode
  }

  var showsEditAction: Bool { displayMode != .edit }

  var showsReviewCommentAction: Bool { onReviewComment != nil }

  var editActionTitle: String {
    hasUnsavedEdits ? "Resume editing" : "Edit source"
  }

  var documentActionDisabledReason: String? {
    if isTerminationPending { return "Finish or cancel closing before using document actions." }
    if isSaving { return "Saving the local file…" }
    if isTransitioning { return "Capturing the editor before changing views…" }
    return nil
  }

  var editActionDisabledReason: String? {
    documentActionDisabledReason ?? sourceEditingUnavailableReason
  }

  var editActionHelp: String {
    if let editActionDisabledReason { return editActionDisabledReason }
    if hasUnsavedEdits { return "Resume editing the unsaved source." }
    return "Edit the complete Markdown file locally, including its title line if present."
  }

  var showsEditorActions: Bool {
    displayMode == .edit || hasUnsavedEdits || editConflict || editError != nil
  }

  var discardEditsDisabledReason: String? {
    if let documentActionDisabledReason { return documentActionDisabledReason }
    if !hasUnsavedEdits, !editConflict, identityConflict == nil, editError == nil, readError == nil
    {
      return "No unsaved edits to discard."
    }
    return nil
  }

  /// Blockers stay visible beside the editor; neutral clean state is already in its status.
  var saveFileBlockedReason: String? {
    if let documentActionDisabledReason { return documentActionDisabledReason }
    if editConflict || identityConflict != nil {
      return "Save file is blocked: the saved file changed or moved. Your editor is retained."
    }
    return nil
  }

  var saveFileDisabledReason: String? {
    saveFileBlockedReason ?? (hasUnsavedEdits ? nil : "No unsaved edits to save.")
  }

  private var showsUnsavedPreview: Bool { displayMode == .preview && hasUnsavedEdits }

  var documentPresentationTitle: String {
    showsUnsavedPreview ? "Unsaved preview" : displayMode.title
  }

  var documentPresentationTone: WorkspaceTone {
    showsUnsavedPreview ? .attention : .neutral
  }

  var documentPresentationDetail: String {
    switch displayMode {
    case .preview:
      hasUnsavedEdits
        ? "Your editor buffer, not the saved file."
        : "Read-only preview of the saved file."
    case .raw:
      hasUnsavedEdits
        ? "Read-only saved file; your unsaved edits remain in the editor."
        : "Read-only saved file."
    case .edit:
      "Save file writes locally. It does not send feedback or post to GitHub."
    case .changes:
      if let gitComparisonIssue {
        gitComparisonIssue
      } else if presentsGitComparison {
        "Compare the saved file with HEAD. Unsaved editor text is not included."
      } else {
        isShowingWorkingDiff
          ? "Working is a saved-file snapshot from Pi activity, not your editor buffer."
          : "Captured saved versions only; unsaved editor text is not included."
      }
    }
  }

  var bodyTitleExplanation: String? {
    guard fileURL.lastPathComponent.hasSuffix("--body.md") else { return nil }
    return
      "The first line is the proposed title, not part of the body. Preview shows only the body."
  }

  /// Posting verification describes saved disk content, never a private editor buffer.
  var visiblePostingStatus: DraftPostingStatus? {
    guard !hasUnsavedEdits, !editConflict, identityConflict == nil,
      readError == nil, !hasPendingPresentation, !showingUnconfirmedDraftText
    else { return nil }
    return postingStatus
  }
}
