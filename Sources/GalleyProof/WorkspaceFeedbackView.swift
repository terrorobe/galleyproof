import AppKit
import SwiftUI

/// One list of everything that will be sent, grouped by review, document, and file. Code notes are
/// edited in the diff; the general note expands in place. Sent batches collapse into one Awaiting
/// Pi line, and Send is the only submission control.
struct WorkspaceFeedbackInspector: View {
  @ObservedObject var model: WorkspacePresentationModel
  @FocusState private var focusedEditor: String?
  @State private var showElsewhere = false

  var body: some View {
    VStack(spacing: 0) {
      header
      Divider()
      ScrollViewReader { scroll in
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 12) { content }
            .frame(maxWidth: 760, alignment: .leading).padding(12)
            .frame(maxWidth: .infinity)
        }
        .onChange(of: model.focusToken) { _, _ in
          if let editor = model.requestedEditor { scroll.scrollTo(editor, anchor: .top) }
        }
      }
      if !awaiting.isEmpty {
        Divider()
        awaitingLine
      }
      Divider()
      sendFooter
    }
    .disabled(model.closePending)
    .background(Color(nsColor: .windowBackgroundColor))
    .onChange(of: model.focusToken) { _, _ in focusedEditor = model.requestedEditor }
    .onChange(of: focusedEditor) { _, value in model.focusedEditor = value }
    .onChange(of: model.showing) { _, showing in if !showing { focusedEditor = nil } }
    .onDisappear {
      focusedEditor = nil
      model.focusedEditor = nil
    }
    .onExitCommand { if !model.isSubmitting { model.showing = false } }
    .confirmationDialog(
      "Send a new submission to the current agent?",
      isPresented: Binding(
        get: { model.forwardConfirmation != nil },
        set: { if !$0 { model.forwardConfirmation = nil } })
    ) {
      Button("Send new submission") { model.confirmForward() }
      Button("Cancel", role: .cancel) { model.forwardConfirmation = nil }
    } message: {
      Text(
        "Recipient: \(model.forwardConfirmation?.recipient ?? ""). The original submission and recipient remain unchanged."
      )
    }
    .confirmationDialog(
      "Send to the current owner instead?",
      isPresented: Binding(
        get: { model.currentRecipientConfirmation != nil },
        set: { if !$0 { model.currentRecipientConfirmation = nil } })
    ) {
      Button("Send to current owner") { model.confirmCurrentRecipient() }
      Button("Cancel", role: .cancel) { model.currentRecipientConfirmation = nil }
    } message: {
      Text(
        "Recipient: \(model.currentRecipientConfirmation ?? ""). This changes the recipient of this new submission only."
      )
    }
    .confirmationDialog(
      "Remove private feedback?",
      isPresented: Binding(
        get: { model.removalCandidate != nil },
        set: { if !$0 && model.removalCandidate != nil { model.removalCandidate = nil } }),
      titleVisibility: .visible
    ) {
      Button("Remove", role: .destructive) { model.confirmRemoval() }
        .disabled(!model.canConfirmRemoval)
      Button("Cancel", role: .cancel) { model.removalCandidate = nil }
    } message: {
      Text(
        model.canConfirmRemoval
          ? "This permanently removes the private text. Files and sent feedback stay unchanged."
          : "The note changed. Cancel and review it before removing it.")
    }
    .confirmationDialog(
      "Discard unavailable edit?",
      isPresented: Binding(
        get: { model.discardCandidate != nil },
        set: { if !$0 { model.discardCandidate = nil } })
    ) {
      Button("Discard unavailable edit", role: .destructive) {
        if let change = model.discardCandidate { model.onDiscardUnavailableEdit?(change) }
        model.discardCandidate = nil
      }
      Button("Cancel", role: .cancel) { model.discardCandidate = nil }
    } message: {
      Text(
        "Clear only the unavailable unsaved-buffer tracking record. Files and submitted feedback stay unchanged; earlier saved edits may still need acknowledgment."
      )
    }
  }

  private var header: some View {
    HStack(spacing: 8) {
      if model.compact {
        Button("Back to review", systemImage: "chevron.left") { model.showing = false }
          .disabled(model.isSubmitting)
      }
      Text("Feedback").font(.headline).foregroundStyle(WorkspaceTone.neutral.ink)
      Spacer()
      if model.onCopyCodeAnnotations != nil {
        Menu {
          Button("Copy All Code Notes") { model.onCopyCodeAnnotations?() }
            .disabled(!model.canCopyCodeAnnotations)
        } label: {
          Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel("Feedback actions").help("Feedback actions")
      }
      if !model.compact {
        Button {
          model.showing = false
        } label: {
          Image(systemName: "xmark")
        }
        .buttonStyle(.borderless).disabled(model.isSubmitting)
        .accessibilityLabel("Hide feedback without discarding drafts")
        .help("Hide Feedback (⌥⌘I); drafts are kept")
      }
    }.padding(.horizontal, 12).frame(height: 40)
  }

  // MARK: - List

  @ViewBuilder private var content: some View {
    if let notice = model.notice {
      Text(notice).foregroundStyle(WorkspaceTone.negative.ink).textSelection(.enabled)
    }
    if let error = model.error {
      Text(error).foregroundStyle(WorkspaceTone.negative.ink).textSelection(.enabled)
      Button("Retry saving") { model.onRetry?() }
    }
    ForEach(model.documents.filter { $0.unsaved || $0.conflicted }) { document in
      VStack(alignment: .leading, spacing: 6) {
        Label(
          "\(document.conflicted ? "File conflict" : "Unsaved edits") · \(document.title)",
          systemImage: "pencil.circle"
        )
        .foregroundStyle(WorkspaceTone.attention.ink)
        Text("Save or explicitly discard this buffer before sending.").font(.caption)
        Button("Go to editor") { model.onOpenEditor?(document.path) }
      }.feedbackCard()
    }
    ForEach(
      model.pendingChanges.filter { model.unavailableEdits.contains($0.reference) }, id: \.reference
    ) { change in
      VStack(alignment: .leading, spacing: 6) {
        Text("Unavailable unsaved edit").fontWeight(.semibold)
          .foregroundStyle(WorkspaceTone.attention.ink)
        Text(change.path ?? change.id).font(.caption).textSelection(.enabled)
        Button("Discard unavailable edit…") { model.discardCandidate = change }
      }.feedbackCard()
    }
    ForEach(model.recoveredAnnotations) { recovered in recoveredCard(recovered) }

    group("Whole review", count: model.draft.path == nil && model.hasGeneralDraft ? 1 : 0) {
      if model.draft.path == nil && (model.hasGeneralDraft || model.showingGeneralEditor) {
        generalNote
      } else if !model.hasGeneralDraft {
        Button {
          model.beginGeneral()
        } label: {
          Label("Add a note about the whole review", systemImage: "plus.bubble")
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.borderless).disabled(model.isSubmitting)
      }
    }
    ForEach(documentGroups, id: \.path) { document in
      group(document.title, count: document.count) {
        if let path = model.draft.path, path == document.path,
          model.hasGeneralDraft || model.showingGeneralEditor
        {
          generalNote
        }
        ForEach(model.savedEdits.filter { $0.path == document.path }, id: \.reference) { change in
          savedEditRow(change)
        }
      }
    }
    ForEach(fileGroups, id: \.path) { file in
      group(URL(fileURLWithPath: file.path).lastPathComponent, count: file.notes.count) {
        ForEach(file.notes) { note in noteRow(note) }
      }.help(file.path)
    }
    if !elsewhere.isEmpty {
      DisclosureGroup(isExpanded: $showElsewhere) {
        VStack(alignment: .leading, spacing: 2) {
          ForEach(elsewhere) { note in noteRow(note, elsewhere: true) }
        }.padding(.top, 4)
      } label: {
        groupTitle("Not in this view", count: elsewhere.count)
          .foregroundStyle(WorkspaceTone.neutral.ink)
      }
      .help("Notes whose anchored content this comparison does not show")
    }
    if model.privateNotes.isEmpty && model.recoveredAnnotations.isEmpty && !model.hasGeneralDraft
      && model.savedEdits.isEmpty
    {
      Text("Comment with + in the diff or Shift-Command-C. Notes stay private until you send.")
        .font(.callout).foregroundStyle(.secondary)
    }
  }

  private struct FileGroup {
    let path: String
    let notes: [ReviewNote]
  }

  private struct DocumentGroup {
    let path: String
    let title: String
    let count: Int
  }

  /// Draft code notes in this comparison, grouped by file in path order.
  private var fileGroups: [FileGroup] {
    let notes = model.privateNotes.filter { (model.noteStates[$0.id] ?? .shown) != .elsewhere }
    return Dictionary(grouping: notes, by: \.path).map { path, notes in
      FileGroup(path: path, notes: notes.sorted { ($0.start, $0.side) < ($1.start, $1.side) })
    }.sorted { $0.path < $1.path }
  }

  private var elsewhere: [ReviewNote] {
    model.privateNotes.filter { model.noteStates[$0.id] == .elsewhere }
      .sorted { ($0.path, $0.start) < ($1.path, $1.start) }
  }

  /// Documents with a scoped general note or saved edits, in tab order.
  private var documentGroups: [DocumentGroup] {
    var paths = model.documents.map(\.path)
    for path in [model.draft.path].compactMap({ $0 }) + model.savedEdits.compactMap(\.path)
    where !paths.contains(path) {
      paths.append(path)
    }
    return paths.compactMap { path in
      let scoped =
        model.draft.path == path && (model.hasGeneralDraft || model.showingGeneralEditor) ? 1 : 0
      let edits = model.savedEdits.filter { $0.path == path }.count
      guard scoped + edits > 0 else { return nil }
      let title =
        model.documents.first { $0.path == path }?.title
        ?? URL(fileURLWithPath: path).lastPathComponent
      return DocumentGroup(path: path, title: title, count: scoped + edits)
    }
  }

  private func group<Content: View>(
    _ title: String, count: Int, @ViewBuilder content: () -> Content
  ) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      groupTitle(title, count: count)
      content()
    }
  }

  private func groupTitle(_ title: String, count: Int) -> some View {
    HStack(spacing: 6) {
      Text(title).font(.subheadline.weight(.semibold)).lineLimit(1).truncationMode(.middle)
      if count > 0 {
        Text("\(count)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
      }
    }
  }

  private func lines(_ note: ReviewNote) -> String {
    let side = note.side == "deletions" ? "Old " : ""
    if note.start == 0 { return note.side == "deletions" ? "Old file" : "File" }
    return note.start == note.end ? "\(side)\(note.start)" : "\(side)\(note.start)–\(note.end)"
  }

  /// Selecting a code note reveals it in the diff; Not in this view opens its own comparison.
  private func noteRow(_ note: ReviewNote, elsewhere: Bool = false) -> some View {
    let outdated = model.noteStates[note.id] == .outdated
    return HStack(alignment: .firstTextBaseline, spacing: 8) {
      Button {
        model.onShowNote?(note.id)
      } label: {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
          Text(lines(note)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            .frame(width: 62, alignment: .leading)
          VStack(alignment: .leading, spacing: 2) {
            if elsewhere {
              Text(note.path).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                .truncationMode(.middle)
            }
            Text(note.isEmpty ? "Empty note" : note.body).lineLimit(2)
              .foregroundStyle(note.isEmpty ? WorkspaceTone.neutral.ink : Color.primary)
            if outdated {
              Text("Outdated").font(.caption2.weight(.semibold))
                .foregroundStyle(WorkspaceTone.attention.ink)
            }
          }
          Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel(
        "\(outdated ? "Outdated note" : "Note") on \(note.path), \(lines(note)): \(note.body)"
      )
      .help(elsewhere ? "Show: open the comparison this note was written in" : "Show in the diff")
      if elsewhere {
        Button("Show") { model.onShowNote?(note.id) }.controlSize(.small)
      }
      Menu {
        Button("Show") { model.onShowNote?(note.id) }
        Button(note.isEmpty ? "Remove" : "Remove…", role: .destructive) {
          model.removeNote(note.id)
        }
      } label: {
        Image(systemName: "ellipsis")
      }
      .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
      .accessibilityLabel("Note actions")
    }
    .padding(.vertical, 4).padding(.horizontal, 6)
    .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.04)))
    .disabled(model.isSubmitting || !model.canEditAnnotations)
    .id(note.id)
  }

  private var generalNote: some View {
    VStack(alignment: .leading, spacing: 8) {
      if let notice = model.generalScopeNotice {
        Text(notice).font(.caption).foregroundStyle(.secondary)
      }
      if model.showingGeneralEditor || focusedEditor == "general" {
        Picker(
          "About",
          selection: Binding(
            get: { model.draft.path ?? "" }, set: { model.draft.path = $0.isEmpty ? nil : $0 })
        ) {
          Text("Whole review").tag("")
          ForEach(model.documents) { document in Text(document.title).tag(document.path) }
          if let path = model.draft.path, !model.documents.contains(where: { $0.path == path }) {
            Text("Unavailable: \(URL(fileURLWithPath: path).lastPathComponent)")
              .foregroundStyle(WorkspaceTone.attention.ink).tag(path)
          }
        }.pickerStyle(.menu)
        TextEditor(text: $model.draft.text).font(.body).frame(minHeight: 90, maxHeight: 180)
          .focused($focusedEditor, equals: "general").border(.quaternary)
          .accessibilityLabel("General note text")
        HStack {
          Button(model.hasGeneralDraft ? "Remove…" : "Remove", role: .destructive) {
            model.removeGeneral()
          }.buttonStyle(.borderless)
          Spacer()
          Button("Done") {
            guard model.onFlushDraft?() != false else { return }
            focusedEditor = nil
            model.showingGeneralEditor = false
          }
        }.controlSize(.small)
      } else {
        Button {
          model.beginGeneral(path: model.draft.path)
        } label: {
          HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("Note").font(.caption).foregroundStyle(.secondary)
              .frame(width: 62, alignment: .leading)
            Text(model.draft.text).lineLimit(2)
            Spacer(minLength: 0)
          }.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("General note: \(model.draft.text). Edit.")
      }
    }
    .padding(.vertical, 4).padding(.horizontal, 6)
    .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.04)))
    .disabled(model.isSubmitting).id("general")
  }

  private func savedEditRow(_ change: ReviewChange) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 8) {
      Text("Edit").font(.caption).foregroundStyle(.secondary).frame(width: 62, alignment: .leading)
      Text("Saved edit · \(String(change.revision.prefix(7)))")
        .foregroundStyle(WorkspaceTone.neutral.ink)
        .help(change.revision)
      Spacer(minLength: 0)
      if let path = change.path {
        Button("Open") { model.onOpenDocument?(path) }.controlSize(.small)
      }
    }
    .padding(.vertical, 4).padding(.horizontal, 6)
  }

  private func recoveredCard(_ recovered: RecoveredReviewAnnotation) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Recovered note").font(.subheadline.weight(.semibold))
        .foregroundStyle(WorkspaceTone.attention.ink)
      Text(
        "The saved text could not be matched to structured metadata. It is retained unchanged for sending or explicit removal."
      )
      .font(.caption).foregroundStyle(.secondary)
      Text(recovered.text).textSelection(.enabled)
      DisclosureGroup("Exact saved reference") {
        Text("\(recovered.change.id) · \(recovered.change.revision)")
          .font(.caption.monospaced()).textSelection(.enabled)
      }
      Button("Remove recovered draft…", role: .destructive) {
        model.removeRecoveredAnnotation(recovered.change)
      }
      .disabled(model.isSubmitting)
    }.feedbackCard()
  }

  // MARK: - Awaiting Pi and Send

  /// Sent batches Pi has not fully acknowledged; acknowledged ones are pruned.
  private var awaiting: [ReviewSubmittedFeedback] {
    model.submitted.filter { !$0.isFullyAcknowledged }
  }

  private var awaitingLine: some View {
    DisclosureGroup(
      isExpanded: Binding(
        get: { model.section == .submitted },
        set: { model.section = $0 ? .submitted : .drafts })
    ) {
      ScrollView {
        VStack(alignment: .leading, spacing: 10) {
          ForEach(awaiting.reversed()) { entry in
            VStack(alignment: .leading, spacing: 4) {
              Text("\(entry.batch.changes.count) items · \(entry.shortState)")
                .font(.caption.weight(.semibold)).foregroundStyle(entry.statusTone.ink)
              ForEach(entry.batch.changes, id: \.reference) { change in
                let phase = entry.phase(for: change.reference)
                HStack(spacing: 6) {
                  Text(phase == .acknowledged ? "✓" : "·")
                    .foregroundStyle(phase.tone.ink)
                    .accessibilityHidden(true)
                  Text(change.path.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "General")
                    .lineLimit(1).accessibilityValue(phase.title)
                }.font(.caption)
              }
              if model.canForward(entry.batch) {
                Button(
                  entry.batch.recipientSessionID == model.connection?.ownerSessionID
                    ? "Resend to agent…" : "Send to current agent…"
                ) { model.forward(entry.batch) }.controlSize(.small)
              }
            }
          }
        }.frame(maxWidth: .infinity, alignment: .leading)
      }.frame(maxHeight: 180)
    } label: {
      Label {
        Text("Awaiting Pi").fontWeight(.semibold)
          + Text(" · \(awaitingSummary)")
      } icon: {
        Image(systemName: "clock")
      }.font(.callout).foregroundStyle(WorkspaceTone.progress.ink)
    }
    .padding(.horizontal, 12).padding(.vertical, 8)
    .help("Sent feedback Pi has not acknowledged yet. Acknowledged feedback is removed.")
  }

  private var awaitingSummary: String {
    let items = awaiting.reduce(0) { $0 + $1.batch.changes.count }
    let batches = awaiting.count
    return
      "\(batches) \(batches == 1 ? "batch" : "batches"), \(items) \(items == 1 ? "item" : "items")"
  }

  private var sendFooter: some View {
    let recipient = model.recipient
    return VStack(alignment: .leading, spacing: 6) {
      HStack(alignment: .center, spacing: 10) {
        VStack(alignment: .leading, spacing: 3) {
          if let recipient {
            HStack(spacing: 5) {
              Text("To Pi").foregroundStyle(.secondary)
              Text(String(recipient.prefix(8))).font(.callout.monospaced())
                .help(recipient)
              Circle()
                .fill(model.recipientTone.ink)
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
              Text(model.recipientConnected ? "connected" : "disconnected")
                .foregroundStyle(model.recipientTone.ink)
            }.font(.callout)
          }
          if let reason = model.disabledSendStatus {
            Text(reason.text).font(.caption).foregroundStyle(reason.tone.ink)
              .fixedSize(horizontal: false, vertical: true)
          } else {
            Text("⇧⌘↩ sends while this list is open").font(.caption)
              .foregroundStyle(.tertiary)
          }
          if model.canSubmitToCurrentOwner {
            Button("Send to current owner instead…") { model.submitToCurrentOwner() }
              .buttonStyle(.link).font(.caption)
          }
        }
        Spacer(minLength: 0)
        Button(sendTitle) { model.submit(to: recipient) }
          .buttonStyle(.borderedProminent).controlSize(.large)
          .disabled(!model.submissionEnabled)
          .onReceive(model.sendFromMenu) { model.submit(to: recipient) }
      }
    }.frame(maxWidth: 760, alignment: .leading).padding(12).frame(maxWidth: .infinity)
  }

  private var sendTitle: String {
    let count = model.eligibleChanges.count
    return count == 0 ? "Send" : "Send \(count) \(count == 1 ? "item" : "items")"
  }
}

extension View {
  fileprivate func feedbackCard() -> some View {
    padding(10).frame(maxWidth: .infinity, alignment: .leading)
      .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
      .overlay(RoundedRectangle(cornerRadius: 8).stroke(.quaternary))
  }
}
