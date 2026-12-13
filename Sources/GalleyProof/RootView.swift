import SwiftUI

struct DocumentView: View {
  @ObservedObject var tab: DocumentTab

  var body: some View {
    VStack(spacing: 0) {
      DocumentModeBar(tab: tab)
      Divider()
      // Layout changes affect the chrome, not the retained editor, find bar, or WebView.
      if tab.displayMode == .changes, let issue = tab.gitComparisonIssue {
        ContentUnavailableView {
          Label("Git comparison unavailable", systemImage: "exclamationmark.triangle")
            .foregroundStyle(WorkspaceTone.attention.ink)
        } description: {
          Text(issue).foregroundStyle(WorkspaceTone.negative.ink)
        } actions: {
          Button("Retry") { tab.forceRefresh() }
        }
      } else {
        DocumentContainerView(container: tab.findContainer)
          .id(tab.id)
          .overlay(alignment: .bottomLeading) {
            if let selection = tab.selectionQuote, let margin = selection.margin {
              Button {
                tab.commentOnSelection(selection)
              } label: {
                Image(systemName: "text.bubble").frame(width: 22, height: 22)
                  .contentShape(Rectangle())
              }
              .buttonStyle(.plain)
              .foregroundStyle(.secondary)
              .accessibilityLabel("Comment on selection")
              .help("Quote this passage in Feedback")
              .disabled(tab.documentActionDisabledReason != nil)
              .offset(x: margin.x, y: -margin.y)
            }
          }
      }
      Divider()
      Text(tab.fileURL.path)
        .font(.caption.monospaced())
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .truncationMode(.middle)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .frame(height: 26)
        .background(Color(nsColor: .windowBackgroundColor))
        .help(tab.fileURL.path)
        .textSelection(.enabled)
        .accessibilityLabel("File path")
        .accessibilityValue(tab.fileURL.path)
    }
    .frame(minWidth: 360, minHeight: 240)
  }
}

private struct DocumentModeBar: View {
  @ObservedObject var tab: DocumentTab
  @State private var confirmDiscard = false

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 12) {
          modePicker
          documentButtons
          Spacer(minLength: 0)
          presentationSummary
        }
        VStack(alignment: .leading, spacing: 8) {
          ViewThatFits(in: .horizontal) {
            HStack {
              modePicker
              documentButtons
            }
            VStack(alignment: .leading, spacing: 8) {
              modePicker
              documentButtons
            }
          }
          presentationSummary
        }
      }
      .padding(.vertical, 8)

      if let reason = tab.documentActionDisabledReason ?? tab.sourceEditingUnavailableReason {
        notice("Editing unavailable", detail: reason, symbol: "lock", tone: .attention)
      } else if tab.isSessionActivityActive {
        notice(
          "Pi is working", detail: "Your existing edits can still be saved or discarded.",
          symbol: "clock", tone: .progress)
      }

      if tab.hasPendingPresentation {
        Divider()
        VStack(alignment: .leading, spacing: 4) {
          HStack(spacing: 8) {
            Label(
              tab.readError == nil ? "New saved content available" : "Saved file unavailable",
              systemImage: "arrow.down.doc"
            )
            .fontWeight(.medium)
            .foregroundStyle(
              tab.readError == nil ? WorkspaceTone.progress.ink : WorkspaceTone.attention.ink)
            Spacer(minLength: 0)
            Button("Show latest") {
              tab.revealPendingPresentation()
              if tab.displayMode == .edit || tab.hasUnsavedEdits { tab.setDisplayMode(.raw) }
            }
            .disabled(tab.documentActionDisabledReason != nil)
            .help("Show the latest saved state without discarding the editor buffer.")
            .fixedSize()
          }
          Text("You can update the saved view with Show latest. Your editor is kept.")
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 7)
      }

      if let readError = tab.readError {
        Divider()
        VStack(alignment: .leading, spacing: 4) {
          HStack {
            Label("Restore the saved file, then retry reading", systemImage: "doc.badge.ellipsis")
              .foregroundStyle(WorkspaceTone.attention.ink)
            Spacer(minLength: 0)
            Button("Retry reading") { tab.forceRefresh() }
              .disabled(tab.documentActionDisabledReason != nil)
              .fixedSize()
          }
          Text(readError)
            .foregroundStyle(WorkspaceTone.negative.ink)
            .textSelection(.enabled)
        }
        .padding(.vertical, 7)
      }

      if let conflict = tab.identityConflict {
        Divider()
        VStack(alignment: .leading, spacing: 4) {
          HStack {
            Label("Draft path conflict", systemImage: "exclamationmark.triangle")
              .foregroundStyle(WorkspaceTone.attention.ink)
            Spacer(minLength: 0)
            Button("Retry moved file") { tab.retryFileMove() }
              .disabled(tab.documentActionDisabledReason != nil)
              .fixedSize()
          }
          Text(conflict)
            .foregroundStyle(WorkspaceTone.attention.ink)
            .textSelection(.enabled)
        }
        .padding(.vertical, 7)
      }

      if tab.showsEditorActions { editorActions }

      if tab.historyPersistenceWarning != nil || tab.historyMigrationWarning != nil {
        VStack(alignment: .leading, spacing: 4) {
          Divider()
          HStack {
            Label(
              "Saved history needs attention", systemImage: "externaldrive.badge.exclamationmark"
            )
            .foregroundStyle(WorkspaceTone.attention.ink)
            Spacer(minLength: 0)
            Button("Retry history") { tab.retryHistoryPersistence() }
              .disabled(tab.documentActionDisabledReason != nil)
              .help("Retry saving version history. This does not save or discard editor text.")
              .fixedSize()
          }
          if let warning = tab.historyPersistenceWarning {
            Text(warning).foregroundStyle(WorkspaceTone.negative.ink).textSelection(.enabled)
          }
          if let warning = tab.historyMigrationWarning {
            Text(warning).foregroundStyle(WorkspaceTone.negative.ink).textSelection(.enabled)
          }
        }
        .padding(.vertical, 7)
      }

    }
    .font(.caption)
    .controlSize(.small)
    .padding(.horizontal, 12)
    .background(Color(nsColor: .windowBackgroundColor))
    .confirmationDialog("Discard unsaved edits?", isPresented: $confirmDiscard) {
      Button("Discard edits", role: .destructive) { tab.discardEdits() }
        .disabled(tab.discardEditsDisabledReason != nil)
        .accessibilityLabel("Discard unsaved edits")
    } message: {
      Text(
        "This discards your editor buffer and shows the current saved file. It does not change the file or send feedback."
      )
    }
  }

  private var modePicker: some View {
    Picker(
      "Read-only document view",
      selection: Binding<DocumentDisplayMode?>(
        get: { tab.selectedReadOnlyMode },
        set: { if let mode = $0 { tab.setDisplayMode(mode) } }
      )
    ) {
      ForEach(DocumentDisplayMode.readOnlyModes.filter { $0 != .changes || tab.showsChangesMode }) {
        mode in
        Text(mode.title).tag(Optional(mode))
      }
    }
    .pickerStyle(.segmented)
    .labelsHidden()
    .frame(width: 266)
    .disabled(tab.documentActionDisabledReason != nil)
    .accessibilityLabel("Read-only document view")
    .accessibilityValue(
      tab.selectedReadOnlyMode?.title ?? "Editing source; no read-only view selected")
  }

  private var documentButtons: some View {
    HStack(spacing: 8) {
      if tab.showsEditAction {
        Button(tab.editActionTitle) { tab.setDisplayMode(.edit) }
          .disabled(tab.editActionDisabledReason != nil)
          .help(tab.editActionHelp)
          .accessibilityLabel(tab.editActionTitle)
          .fixedSize()
      }
      if tab.showsReviewCommentAction {
        let selection = tab.selectionQuote.flatMap { $0.margin == nil ? $0 : nil }
        Button(
          selection == nil ? "Comment on document" : "Comment on selection",
          systemImage: "text.bubble"
        ) {
          if let selection { tab.commentOnSelection(selection) } else { tab.onReviewComment?(nil) }
        }
        .disabled(tab.documentActionDisabledReason != nil)
        .help(
          tab.documentActionDisabledReason
            ?? (selection == nil
              ? "Add feedback about this document in the review workspace."
              : "Quote this passage in Feedback.")
        )
        .fixedSize()
      }
    }
  }

  private var presentationSummary: some View {
    HStack(spacing: 10) {
      if tab.displayMode == .changes {
        versionNavigator
        capturedDate
      } else {
        Label(
          tab.displayMode == .raw ? "Read-only saved source" : tab.documentPresentationTitle,
          systemImage: presentationSymbol
        )
        .foregroundStyle(tab.documentPresentationTone.ink)
        .lineLimit(1)
      }
      if let status = tab.visiblePostingStatus { PostingStatusView(status: status) }
    }
    .help(
      [tab.documentPresentationDetail, tab.bodyTitleExplanation].compactMap { $0 }.joined(
        separator: "\n")
    )
    .accessibilityHint(tab.documentPresentationDetail)
  }

  private var presentationSymbol: String {
    switch tab.displayMode {
    case .preview: tab.hasUnsavedEdits ? "pencil.circle" : "doc.richtext"
    case .raw: "doc.text"
    case .edit: "pencil"
    case .changes: "clock.arrow.circlepath"
    }
  }

  private var versionNavigator: some View {
    VersionNavigatorView(
      description: tab.selectedDiffDescription,
      tone: tab.gitComparisonIssue == nil ? .neutral : .attention,
      canSelectPrevious: tab.canSelectPreviousDiff,
      canSelectNext: tab.canSelectNextDiff,
      selectPrevious: { tab.selectPreviousDiff() },
      selectNext: { tab.selectNextDiff() }
    )
    .frame(width: 206, height: 28)
    .help(tab.documentPresentationDetail)
  }

  @ViewBuilder
  private var capturedDate: some View {
    if let date = tab.selectedDiffDate {
      HStack(spacing: 3) {
        Text("Captured")
        Text(date, style: .time).monospacedDigit()
      }
      .foregroundStyle(WorkspaceTone.neutral.ink)
      .fixedSize()
      .help("Saved version captured \(date.formatted(date: .complete, time: .complete))")
    }
  }

  private var editorActions: some View {
    VStack(alignment: .leading, spacing: 4) {
      Divider()
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 12) {
          editorStatus
          Spacer(minLength: 0)
          saveAndDiscardButtons
        }
        VStack(alignment: .leading, spacing: 6) {
          editorStatus
          saveAndDiscardButtons
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
      }
      .padding(.top, 6)
      if let error = tab.editError {
        Text(error)
          .foregroundStyle(WorkspaceTone.negative.ink)
          .textSelection(.enabled)
      }
      if let reason = tab.saveFileBlockedReason {
        Text(reason).foregroundStyle(WorkspaceTone.attention.ink)
      }
      if tab.editConflict {
        Text(
          "You can inspect Saved source, or copy text from the editor before discarding. Saving will not overwrite the changed file."
        )
        .foregroundStyle(.secondary)
      }
      if tab.displayMode != .edit {
        Text("Save file writes locally. It does not send feedback or post to GitHub.")
          .foregroundStyle(.secondary)
      }
    }
    .fixedSize(horizontal: false, vertical: true)
    .padding(.bottom, 7)
  }

  private var editorStatus: some View {
    Label(
      tab.editConflict
        ? "File conflict · editor retained"
        : tab.hasUnsavedEdits
          ? "Unsaved edits"
          : tab.editError != nil ? "Editor needs attention" : "No unsaved edits",
      systemImage: tab.editConflict || tab.editError != nil
        ? "exclamationmark.triangle" : "pencil.circle"
    )
    .foregroundStyle(
      tab.editConflict || tab.hasUnsavedEdits || tab.editError != nil
        ? WorkspaceTone.attention.ink : WorkspaceTone.neutral.ink
    )
    .fontWeight(.medium)
    .fixedSize()
  }

  private var saveAndDiscardButtons: some View {
    HStack(spacing: 8) {
      Button("Discard…") { confirmDiscard = true }
        .disabled(tab.discardEditsDisabledReason != nil)
        .accessibilityLabel("Discard unsaved edits, with confirmation")
        .help(
          tab.discardEditsDisabledReason
            ?? "Discard the editor buffer only after confirmation. The saved file is not changed.")
      Button("Save file") { Task { await tab.saveEdits() } }
        .buttonStyle(.borderedProminent)
        .disabled(tab.saveFileDisabledReason != nil)
        .accessibilityLabel("Save file locally")
        .help(
          tab.saveFileDisabledReason
            ?? "Save to disk only; this does not send feedback or post to GitHub.")
    }
    .fixedSize()
  }

  private func notice(_ title: String, detail: String, symbol: String, tone: WorkspaceTone)
    -> some View
  {
    VStack(alignment: .leading, spacing: 4) {
      Divider()
      Label("\(title): \(detail)", systemImage: symbol)
        .foregroundStyle(tone.ink)
        .fixedSize(horizontal: false, vertical: true)
        .textSelection(.enabled)
    }
    .padding(.vertical, 7)
  }
}

private struct PostingStatusView: View {
  let status: DraftPostingStatus

  var body: some View {
    Group {
      if let remoteURL = status.remoteURL {
        Link(destination: remoteURL) {
          HStack(spacing: 4) {
            label
            Image(systemName: "arrow.up.right.square")
              .accessibilityHidden(true)
          }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("GitHub posting: \(title). Open on GitHub")
      } else {
        label
          .accessibilityElement(children: .combine)
          .accessibilityLabel("GitHub posting: \(title)")
      }
    }
    .font(.caption)
    .help(helpText)
  }

  @ViewBuilder
  private var label: some View {
    let content = HStack(spacing: 4) {
      Image(systemName: iconName).accessibilityHidden(true)
      Text("GitHub posting: \(title)")
    }
    let tone = status.state.postingTone
    if tone == .pendingPublication {
      content.workspaceBadge(tone)
    } else {
      content.foregroundStyle(tone.ink)
    }
  }

  private var title: String {
    switch status.state {
    case .checking: "Checking…"
    case .unposted: "Unposted"
    case .stale: status.detail ?? "Saved file differs"
    case .upToDate: "Up to date"
    case .unableToVerify: "Unable to verify"
    }
  }

  private var iconName: String {
    switch status.state {
    case .checking: "arrow.triangle.2.circlepath"
    case .unposted: "icloud.slash"
    case .stale: "arrow.clockwise.circle"
    case .upToDate: "checkmark.circle.fill"
    case .unableToVerify: "exclamationmark.triangle.fill"
    }
  }

  private var helpText: String {
    var lines = [
      "Verification of the saved file on GitHub, not feedback delivery.", status.detail ?? title,
    ]
    if let lastCheckedAt = status.lastCheckedAt {
      lines.append("Last checked: \(lastCheckedAt.formatted(date: .abbreviated, time: .standard))")
    }
    if let nextCheckAt = status.nextCheckAt {
      lines.append("Next check: \(nextCheckAt.formatted(date: .abbreviated, time: .standard))")
    }
    if status.remoteURL != nil {
      lines.append("Click to open on GitHub")
    }
    return lines.joined(separator: "\n")
  }
}

struct WelcomeView: View {
  var recoveryError: String? = nil
  var retrySavedWorkspaces: () -> Void = {}

  var body: some View {
    VStack(spacing: 12) {
      Image(systemName: "doc.richtext")
        .font(.system(size: 42, weight: .light))
        .foregroundStyle(.secondary)
      Text("No review open")
        .font(.title3)
      Text("Ask Pi to present a review, or run galley <file> for a standalone draft.")
        .font(.callout)
        .foregroundStyle(.secondary)
      if let recoveryError {
        Text(recoveryError)
          .font(.callout)
          .foregroundStyle(Color(nsColor: .systemOrange))
          .textSelection(.enabled)
          .frame(maxWidth: 520)
        Button("Retry saved workspaces", action: retrySavedWorkspaces)
      }
    }
    .frame(minWidth: 620, minHeight: 420)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Color(nsColor: .textBackgroundColor))
  }
}

private struct DocumentContainerView: NSViewRepresentable {
  let container: DocumentFindContainerView

  func makeNSView(context: Context) -> DocumentFindContainerView {
    container
  }

  func updateNSView(_ nsView: DocumentFindContainerView, context: Context) {}
}
