import AppKit
import Combine
import SwiftUI

extension NSToolbarItem.Identifier {
  static let reviewStatus = Self("GalleyProof.ReviewStatus")
  static let workspaceTarget = Self("GalleyProof.WorkspaceTarget")
}

/// The workspace target stays next to the window title; transient review status is centered.
@MainActor
final class WorkspaceToolbar: NSObject, NSToolbarDelegate {
  static let statusMaximumWidth: CGFloat = 520
  let toolbar = NSToolbar(identifier: "GalleyProof.ReviewWorkspace")
  private let presentation: WorkspacePresentationModel
  private let status: NSHostingView<WorkspaceStatusSlot>
  private let targetControl: NSHostingView<WorkspaceTargetControl>
  private weak var review: RepositoryReviewModel?
  private var statusItem: NSToolbarItem?
  private var observations: [AnyCancellable] = []
  private var visibilityTask: Task<Void, Never>?

  init(model: WorkspacePresentationModel, target: WorkspaceTargetStatus) {
    presentation = model
    targetControl = NSHostingView(rootView: WorkspaceTargetControl(status: target))
    status = NSHostingView(rootView: WorkspaceStatusSlot(model: model, review: nil))
    super.init()
    status.translatesAutoresizingMaskIntoConstraints = false
    status.widthAnchor.constraint(lessThanOrEqualToConstant: Self.statusMaximumWidth).isActive =
      true
    status.heightAnchor.constraint(equalToConstant: 28).isActive = true
    observations = [
      presentation.objectWillChange.sink { [weak self] in self?.scheduleVisibility() }
    ]
    toolbar.delegate = self
    toolbar.displayMode = .iconOnly
    toolbar.allowsUserCustomization = false
    toolbar.autosavesConfiguration = false
    toolbar.centeredItemIdentifiers = [.reviewStatus]
  }

  /// Code reviews add comparison status once their model is installed.
  func install(_ review: RepositoryReviewModel?) {
    self.review = review
    status.rootView = WorkspaceStatusSlot(model: presentation, review: review)
    if let review {
      observations.append(
        review.objectWillChange.sink { [weak self] in self?.scheduleVisibility() })
    }
    scheduleVisibility()
  }

  var currentStatus: WorkspaceStatus? { presentation.status(code: review?.status) }

  /// An idle slot is hidden, so the toolbar shows no empty status background.
  private func scheduleVisibility() {
    guard visibilityTask == nil else { return }
    visibilityTask = Task { @MainActor [weak self] in
      // objectWillChange fires before the new values are stored.
      await Task.yield()
      guard let self else { return }
      visibilityTask = nil
      if #available(macOS 15.0, *) {
        let hidden = currentStatus == nil
        if statusItem?.isHidden != hidden { statusItem?.isHidden = hidden }
      }
    }
  }

  func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
    [.workspaceTarget, .reviewStatus]
  }

  func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
    toolbarDefaultItemIdentifiers(toolbar)
  }

  func toolbar(
    _ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
    willBeInsertedIntoToolbar flag: Bool
  ) -> NSToolbarItem? {
    if identifier == .workspaceTarget {
      let item = NSToolbarItem(itemIdentifier: identifier)
      item.view = targetControl
      item.label = "Workspace link"
      item.visibilityPriority = .high
      return item
    }
    guard identifier == .reviewStatus else { return nil }
    let item = NSToolbarItem(itemIdentifier: identifier)
    item.view = status
    item.label = "Status"
    item.visibilityPriority = .low
    statusItem = item
    if #available(macOS 15.0, *) { item.isHidden = currentStatus == nil }
    return item
  }
}

/// A single toolbar status, or nil when idle.
struct WorkspaceStatus: Equatable {
  enum Action: Equatable {
    case recovery(WorkspaceRecovery)
    case dismissReceipt
    case showPi
  }
  let id: String
  let text: String
  let symbol: String
  let tone: WorkspaceTone
  var actionTitle: String?
  var action: Action?
}

extension WorkspaceStatus {
  init(recovery: WorkspaceRecovery) {
    self.init(
      id: recovery.id, text: recovery.message,
      symbol: recovery.isError ? "exclamationmark.triangle.fill" : "info.circle",
      tone: recovery.tone, actionTitle: recovery.actionTitle,
      action: recovery.actionTitle == nil ? nil : .recovery(recovery))
  }
}

extension WorkspacePresentationModel {
  /// Errors first, then the code view's status, held updates, Pi activity, and the latest send.
  /// Private drafts, saved edits, and acknowledgments are listed in Feedback and Details.
  func status(code: WorkspaceStatus? = nil) -> WorkspaceStatus? {
    if let error = recovery.first(where: \.isError) { return WorkspaceStatus(recovery: error) }
    if let code { return code }
    if let held = recovery.first(where: \.prominent) { return WorkspaceStatus(recovery: held) }
    if isWorking {
      return WorkspaceStatus(id: "working", text: "Pi working", symbol: "ellipsis", tone: .progress)
    }
    if receipt != nil {
      // Fully acknowledged batches are pruned, so a receipt without one was acknowledged.
      guard let latest = submitted.last else {
        return WorkspaceStatus(
          id: "receipt", text: "Pi acknowledged your feedback", symbol: "checkmark.circle",
          tone: .positive, action: .dismissReceipt)
      }
      let count = latest.batch.changes.count
      return WorkspaceStatus(
        id: "receipt",
        text: "Sent \(count) \(count == 1 ? "item" : "items") · \(latest.shortState)",
        symbol: "paperplane", tone: latest.statusTone, action: .dismissReceipt)
    }
    return nil
  }
}

struct WorkspaceStatusSlot: View {
  @ObservedObject var model: WorkspacePresentationModel
  let review: RepositoryReviewModel?

  var body: some View {
    Group {
      if let review {
        CodeStatusSlot(model: model, review: review)
      } else {
        WorkspaceStatusPill(model: model, status: model.status())
      }
    }
    .frame(height: 28)
  }
}

private struct CodeStatusSlot: View {
  @ObservedObject var model: WorkspacePresentationModel
  @ObservedObject var review: RepositoryReviewModel

  var body: some View {
    WorkspaceStatusPill(model: model, status: model.status(code: review.status), review: review)
  }
}

private struct WorkspaceStatusPill: View {
  @ObservedObject var model: WorkspacePresentationModel
  let status: WorkspaceStatus?
  var review: RepositoryReviewModel?

  var body: some View {
    if let status {
      HStack(spacing: 6) {
        Image(systemName: status.symbol)
          .foregroundStyle(status.tone.ink)
          .accessibilityHidden(true)
        Text(status.text).foregroundStyle(status.tone.ink)
          .lineLimit(1).truncationMode(.tail).help(status.text)
        if let title = status.actionTitle, let action = status.action {
          Button(title) { perform(action) }.buttonStyle(.link).disabled(model.isSubmitting)
        } else if status.action == .dismissReceipt {
          Button {
            model.receipt = nil
          } label: {
            Image(systemName: "xmark").font(.system(size: 9, weight: .semibold))
          }
          .buttonStyle(.borderless)
          .accessibilityLabel("Dismiss send status")
        }
      }
      .font(.callout)
      .padding(.horizontal, 10).frame(height: 24)
      .background {
        // Toolbar items have their own glass background from macOS 26.
        if #unavailable(macOS 26.0) { Capsule().fill(status.tone.fill) }
      }
      .accessibilityElement(children: .contain)
      .accessibilityLabel("Status")
    } else {
      Color.clear.accessibilityHidden(true)
    }
  }

  private func perform(_ action: WorkspaceStatus.Action) {
    switch action {
    case .recovery(let recovery): model.perform(recovery)
    case .dismissReceipt: model.receipt = nil
    case .showPi:
      review?.recordInteraction()
      review?.showView(.pi)
    }
  }
}

struct WorkspaceReviewActions: View {
  let model: WorkspacePresentationModel
  let review: RepositoryReviewModel?
  let checkout: String?

  var body: some View {
    HStack(spacing: 10) {
      WorkspaceDetailsButton(model: model, review: review, checkout: checkout)
      WorkspaceFeedbackToggle(model: model)
    }.fixedSize()
  }
}

private struct WorkspaceFeedbackToggle: View {
  @ObservedObject var model: WorkspacePresentationModel

  var body: some View {
    Button {
      if model.showing { model.showing = false } else { model.showDrafts() }
    } label: {
      title.foregroundStyle((model.draftCount == 0 ? WorkspaceTone.neutral : .progress).ink)
    }
    .buttonStyle(.borderless)
    .accessibilityLabel("Feedback")
    .accessibilityAddTraits(model.showing ? .isSelected : [])
    .accessibilityValue(
      "\(model.draftCount) \(model.draftCount == 1 ? "item" : "items") to send; \(model.showing ? "shown" : "hidden")"
    )
    .help(model.showing ? "Hide Feedback (⌥⌘I); drafts are kept" : "Show Feedback (⌥⌘I)")
    .disabled(model.isSubmitting)
  }

  private var title: some View {
    HStack(spacing: 5) {
      Image(systemName: model.showing ? "text.bubble.fill" : "text.bubble")
      Text(model.draftCount == 0 ? "Feedback" : "Feedback · \(model.draftCount)")
    }
    .font(.system(size: 13)).lineLimit(1)
    .contentShape(Rectangle())
  }
}

private struct WorkspaceDetailsButton: View {
  @ObservedObject var model: WorkspacePresentationModel
  let review: RepositoryReviewModel?
  let checkout: String?

  var body: some View {
    Button {
      model.showingDetails.toggle()
    } label: {
      Image(systemName: "info.circle").font(.system(size: 14))
    }
    .buttonStyle(.borderless)
    .accessibilityLabel("Review details")
    .help("Checkout, comparison, and Pi details")
    .popover(isPresented: $model.showingDetails, arrowEdge: .bottom) {
      WorkspaceDetailsView(model: model, review: review, checkout: checkout) {
        model.showingDetails = false
      }
    }
  }
}

struct WorkspaceDetailsView: View {
  @ObservedObject var model: WorkspacePresentationModel
  let review: RepositoryReviewModel?
  let checkout: String?
  var dismiss: () -> Void = {}

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("Review details").font(.headline)
      if let checkout { DetailsRow("Checkout") { Text(checkout).textSelection(.enabled) } }
      if let review { CodeDetailsRows(review: review, dismiss: dismiss) }
      DetailsRow("Pi session") {
        if let owner = model.connection?.ownerSessionID {
          HStack(spacing: 6) {
            Text(owner).font(.caption.monospaced()).textSelection(.enabled)
            Button("Copy") {
              NSPasteboard.general.clearContents()
              NSPasteboard.general.setString(owner, forType: .string)
            }.controlSize(.small)
          }
        }
        Text(model.connectionStatus.text)
          .font(model.connection?.ownerSessionID == nil ? .body : .caption)
          .foregroundStyle(model.connectionStatus.tone.ink)
      }
      if let recipient = model.recipient, recipient != model.connection?.ownerSessionID {
        DetailsRow("Recipient") {
          Text(recipient).font(.caption.monospaced()).textSelection(.enabled)
        }
      }
      if model.connection?.pendingCheckpointID != nil {
        DetailsRow("Pi update") {
          Text(model.pendingUpdateSummary).foregroundStyle(WorkspaceTone.progress.ink)
        }
      }
      if !model.recovery.isEmpty {
        Divider()
        ForEach(model.recovery) { recovery in
          VStack(alignment: .leading, spacing: 4) {
            Text("\(recovery.actor.rawValue) · \(recovery.message)").textSelection(.enabled)
              .foregroundStyle(recovery.tone.ink)
            if let detail = recovery.detail {
              Text(detail).font(.caption)
                .foregroundStyle(recovery.isError ? recovery.tone.ink : Color.secondary)
                .textSelection(.enabled)
            }
            if let action = recovery.actionTitle {
              Button(action) {
                dismiss()
                model.perform(recovery)
              }.controlSize(.small).disabled(model.isSubmitting)
            }
          }
        }
      }
      Divider()
      Text("Git read-only · local only. Sending is not approval; answers stay in Pi.")
        .font(.caption).foregroundStyle(.secondary)
    }
    .padding(16).frame(width: 460, alignment: .leading)
    .fixedSize(horizontal: false, vertical: true)
  }
}

private struct CodeDetailsRows: View {
  @ObservedObject var review: RepositoryReviewModel
  let dismiss: () -> Void

  var body: some View {
    DetailsRow("Branch") {
      Text(review.branchTitle).textSelection(.enabled)
    }
    DetailsRow("Workspace base") {
      HStack(spacing: 6) {
        Text(review.preference.base.map { "\($0.ref) · \($0.source.title)" } ?? "Not chosen")
          .textSelection(.enabled)
        Button("Change…") {
          dismiss()
          // The base chooser is anchored to the bar; open it after this popover closes.
          Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            review.showingBaseChooser = true
          }
        }.controlSize(.small).disabled(!review.canShowBase)
      }
    }
    if let comparison = review.comparison {
      DetailsRow("Showing") {
        Text("\(comparison.oldEndpoint.label) → \(comparison.newEndpoint.label)")
          .font(.caption.monospaced()).textSelection(.enabled)
        if let read = review.comparisonReadAt {
          Text("Read \(read.formatted(date: .omitted, time: .standard))")
            .font(.caption).foregroundStyle(.secondary)
        }
      }
    }
  }
}

private struct DetailsRow<Content: View>: View {
  let title: String
  @ViewBuilder let content: Content

  init(_ title: String, @ViewBuilder content: () -> Content) {
    self.title = title
    self.content = content()
  }

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 12) {
      Text(title).foregroundStyle(.secondary).frame(width: 78, alignment: .leading)
      VStack(alignment: .leading, spacing: 3) { content }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
  }
}

extension ReviewBaseChoice.Source {
  var title: String {
    switch self {
    case .detected: "detected"
    case .pi: "from Pi's checkpoint"
    case .human: "chosen by you"
    }
  }
}
