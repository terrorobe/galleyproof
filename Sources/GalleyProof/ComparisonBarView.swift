import AppKit
import SwiftUI

/// One-click comparison views: Pi, Uncommitted, Commits, and the branch base, plus More for
/// staged, unstaged, and explicit revisions. A failed preparation keeps the displayed view.
struct ComparisonBar: View {
  @ObservedObject var model: RepositoryReviewModel
  let presentation: WorkspacePresentationModel

  var body: some View {
    HStack(spacing: 10) {
      Toggle(
        isOn: Binding(
          get: { model.filesVisible },
          set: { visible in
            if visible != model.filesVisible { interact { model.toggleFiles() } }
          })
      ) {
        Image(systemName: "sidebar.left")
      }
      .toggleStyle(.button).buttonStyle(.borderless)
      .accessibilityIdentifier("review-files-toggle")
      .accessibilityLabel("Files")
      .accessibilityValue(model.filesVisible ? "Shown" : "Hidden")
      .help("Show or hide Files (⌃⌘S); at narrow widths Files uses the full reading area")
      segments
      moreMenu
      if model.comparisonView == .commits, model.preference.commits?.isRange != true {
        commitStepper
      }
      Text(model.comparisonContext)
        .font(.callout).foregroundStyle(.secondary)
        .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
        .help(endpointHelp)
        .accessibilityLabel("Compared")
        .accessibilityValue(endpointHelp)
        .layoutPriority(-1)
      if let comparison = model.comparison {
        let missing = comparison.filesAwaitingLineCounts
        let title = missing == 0 ? "Total" : "Partial"
        ReviewLineCountsView(
          counts: comparison.totalLineCounts,
          title: model.ignoreWhitespace ? "\(title) (unfiltered)" : title
        )
        .accessibilityIdentifier("review-comparison-line-counts")
        .help(
          missing == 0
            ? "Lines changed across this comparison"
            : "Line counts unavailable for \(missing) \(missing == 1 ? "file" : "files") in this comparison"
        )
      }
      Spacer(minLength: 0)
      if model.isLoading { ProgressView().controlSize(.small) }
      WorkspaceReviewActions(
        model: presentation, review: model, checkout: model.repository.root.path)
    }
    .controlSize(.small).padding(.horizontal, 10)
  }

  private var endpointHelp: String {
    guard let comparison = model.comparison else { return "" }
    return "\(comparison.oldEndpoint.label) → \(comparison.newEndpoint.label)"
  }

  private var segments: some View {
    HStack(spacing: 2) {
      if model.agentComparison != nil {
        segment(
          .pi, title: "Pi", help: "Pi's latest comparison (⌥⌘1)",
          dot: model.preference.agentUnseen && model.comparisonView != .pi, reservesDot: true)
      }
      segment(.uncommitted, title: "Uncommitted", help: "HEAD to the working tree (⌥⌘2)")
      segment(
        .commits, title: "Commits",
        help: model.canShowCommits
          ? "The last commit; ‹ › step through history (⌥⌘3)" : "No commits to compare",
        disabled: !model.canShowCommits
      ) {
        model.showingCommitList = true
      }
      .popover(isPresented: $model.showingCommitList, arrowEdge: .bottom) {
        CommitListView(model: model)
      }
      segment(
        .base, title: model.baseTitle,
        help: model.canShowBase
          ? "Changes since this branch left its base, committed or not (⌥⌘4)"
          : "No commits to compare",
        disabled: !model.canShowBase
      ) {
        model.showingBaseChooser = true
      }
      .popover(isPresented: $model.showingBaseChooser, arrowEdge: .bottom) {
        BaseChooser(model: model)
      }
    }
    .padding(2)
    .background(
      RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(0.07)))
  }

  private func segment(
    _ view: ReviewComparisonView, title: String, help: String, dot: Bool = false,
    reservesDot: Bool = false, disabled: Bool = false, menu: (() -> Void)? = nil
  ) -> some View {
    let selected = model.comparisonView == view
    return HStack(spacing: 0) {
      Button {
        interact { model.showView(view) }
      } label: {
        HStack(spacing: 4) {
          // The hidden bold copy reserves the selected width, so switching never moves segments.
          ZStack {
            Text(title).fontWeight(.semibold).hidden()
            Text(title).fontWeight(selected ? .semibold : .regular)
          }
          .lineLimit(1)
          // Pi keeps its dot's space, so a new checkpoint never moves the other segments.
          if dot || reservesDot {
            Circle().fill(WorkspaceTone.progress.ink).frame(width: 6, height: 6)
              .opacity(dot ? 1 : 0).accessibilityHidden(true)
          }
        }
        .padding(.leading, 10).padding(.trailing, menu == nil ? 10 : 3).padding(.vertical, 3)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .disabled(disabled)
      .accessibilityIdentifier("comparison-view-\(view.rawValue)")
      .accessibilityLabel(title)
      .accessibilityValue(dot ? "New checkpoint" : "")
      .accessibilityAddTraits(selected ? .isSelected : [])
      .help(help)
      if let menu {
        Button {
          interact(menu)
        } label: {
          Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
            .padding(.leading, 3).padding(.trailing, 8).padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled && (view != .commits || model.displayedCommitRange == nil))
        .accessibilityLabel(view == .commits ? "Choose commits" : "Choose base")
        .help(view == .commits ? "Choose a commit or range" : "Choose the base (⌥⌘B)")
      }
    }
    .background {
      if selected {
        RoundedRectangle(cornerRadius: 5, style: .continuous)
          .fill(Color(nsColor: .controlBackgroundColor))
          .shadow(color: .black.opacity(0.18), radius: 0.5, y: 0.5)
      }
    }
  }

  private var commitStepper: some View {
    HStack(spacing: 2) {
      Button {
        interact { model.stepCommit(older: true) }
      } label: {
        Image(systemName: "chevron.left")
      }
      .disabled(!model.canStepOlderCommit)
      .accessibilityLabel("Older commit").help("Older commit (⌥⌘[)")
      Button {
        interact { model.stepCommit(older: false) }
      } label: {
        Image(systemName: "chevron.right")
      }
      .disabled(!model.canStepNewerCommit)
      .accessibilityLabel("Newer commit").help("Newer commit (⌥⌘])")
    }
  }

  private var moreMenu: some View {
    Menu {
      Button("Staged Changes") { interact { model.showOther(.staged) } }
      Button("Unstaged Changes") { interact { model.showOther(.unstaged) } }
      Divider()
      Button("Compare Revisions…") { interact { model.showingComparisonEditor = true } }
      Divider()
      Toggle(
        "Include Untracked Files",
        isOn: Binding(
          get: { model.preference.includeUntracked },
          set: { include in interact { model.setIncludeUntracked(include) } })
      )
      .disabled(!model.canSetIncludeUntracked)
      .help("Applies to your working-tree comparisons. Pinned comparisons keep their settings.")
      Divider()
      Toggle(
        "Ignore Whitespace",
        isOn: Binding(
          get: { model.ignoreWhitespace },
          set: { ignore in interact { model.setIgnoreWhitespace(ignore) } })
      )
      .help(
        "Hide whitespace-only changes in file diffs. The file list and comparison totals stay unfiltered."
      )
      Divider()
      Button("Refresh (⌘R)") { interact { model.refresh() } }.disabled(model.isLoading)
    } label: {
      Text("More")
    }
    .menuStyle(.borderlessButton).fixedSize()
    .accessibilityLabel("More comparisons")
    .popover(isPresented: $model.showingComparisonEditor, arrowEdge: .bottom) {
      ComparisonEditor(model: model)
    }
  }

  private func interact(_ action: () -> Void) {
    model.recordInteraction()
    action()
  }
}

/// First-parent commits, newest first. Click shows one commit; Shift-click shows a range.
private struct CommitListView: View {
  @ObservedObject var model: RepositoryReviewModel
  @State private var selection: Set<String> = []
  @State private var branchHistory = false
  // Keep the opening diff while the picker is up: a click changes the displayed comparison,
  // but must leave its siblings in the list for a subsequent Shift-click.
  @State private var openingRange: GitReviewCommitRange?
  @State private var page: [GitReviewCommit] = []
  @State private var limit = 200
  @State private var loading = false
  @State private var loadError: String?

  private var rows: [GitReviewCommit] { branchHistory ? model.history : Array(page.prefix(limit)) }
  private var hasMore: Bool {
    branchHistory
      ? !model.history.isEmpty && model.history.count.isMultiple(of: 200) : page.count > limit
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Picker("Commit list", selection: $branchHistory) {
        Text("In This Diff").tag(false)
        Text("Branch History").tag(true)
      }
      .pickerStyle(.segmented).labelsHidden().padding(8)
      Divider()
      List(
        selection: Binding(
          get: { selection },
          set: { chosen in
            selection = chosen
            guard !chosen.isEmpty, chosen != model.selectedCommitIDs(in: rows) else { return }
            model.recordInteraction()
            model.selectCommits(chosen, in: rows)
          })
      ) {
        ForEach(rows, id: \.revision) { commit in
          row(commit).tag(commit.revision)
        }
        if hasMore {
          Button("Show older commits…") {
            model.recordInteraction()
            if branchHistory { model.loadMoreHistory() } else { limit += 200 }
          }
          .buttonStyle(.link)
        }
      }
      .overlay {
        if rows.isEmpty {
          if loading && !branchHistory {
            ProgressView()
          } else {
            Text(branchHistory ? "No branch history." : loadError ?? "No commits in this diff.")
              .foregroundStyle(.secondary)
          }
        }
      }
      .frame(width: 520, height: 320)
      .accessibilityLabel("Commits")
      Divider()
      Text("Click shows one commit · Shift-click shows a range · Esc closes")
        .font(.caption).foregroundStyle(.secondary)
        .padding(.horizontal, 12).padding(.vertical, 7)
    }
    .onAppear {
      branchHistory = false
      openingRange = model.displayedCommitRange
      limit = 200
      page = []
      loadError = nil
    }
    .onChange(of: model.selectedCommitIDs(in: rows), initial: true) { _, shown in selection = shown
    }
    .task(id: Query(range: branchHistory ? nil : openingRange, limit: limit)) {
      guard !branchHistory, let openingRange else {
        loading = false
        return
      }
      loading = true
      do {
        let commits = try await Self.load(model.repository, range: openingRange, limit: limit + 1)
        try Task.checkCancellation()
        page = commits
        loadError = nil
      } catch {
        guard !Task.isCancelled else { return }
        page = []
        loadError = error.localizedDescription
      }
      loading = false
    }
  }

  private struct Query: Equatable {
    let range: GitReviewCommitRange?
    let limit: Int
  }

  @concurrent private static func load(
    _ repository: GitReviewRepository, range: GitReviewCommitRange, limit: Int
  ) async throws -> [GitReviewCommit] {
    try repository.history(in: range, limit: limit)
  }

  private func row(_ commit: GitReviewCommit) -> some View {
    HStack(spacing: 10) {
      Text(RepositoryReviewModel.short(commit.revision))
        .font(.system(.callout, design: .monospaced)).foregroundStyle(.secondary)
      Text(commit.subject).lineLimit(1).truncationMode(.tail)
      if commit.revision == model.mergeBase, let base = model.historyBase {
        Text("merge base · \(base)").font(.caption).foregroundStyle(.secondary)
      }
      Spacer(minLength: 8)
      Text(commit.date.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated)))
        .font(.caption).foregroundStyle(.secondary)
    }
    .help("\(commit.revision)\n\(commit.subject)")
  }
}

/// The base for the vs-base view: branches present locally, or any revision. Nothing fetches.
private struct BaseChooser: View {
  @ObservedObject var model: RepositoryReviewModel
  @FocusState private var fieldFocused: Bool
  @State private var choices: (local: [String], remote: [String]) = ([], [])
  @State private var choicesError: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("Compare with").font(.headline)
      if let base = model.preference.base {
        Text(sourceDescription(base)).font(.caption).foregroundStyle(.secondary)
      }
      ScrollView {
        VStack(alignment: .leading, spacing: 2) {
          if let choicesError { Text(choicesError).font(.caption).foregroundStyle(.secondary) }
          section("Local branches", choices.local)
          section("Remote branches", choices.remote)
        }.frame(maxWidth: .infinity, alignment: .leading)
      }
      .frame(height: 220)
      HStack {
        TextField("Branch or revision", text: $model.baseDraft)
          .textFieldStyle(.roundedBorder).focused($fieldFocused)
          .onSubmit { choose(model.baseDraft) }
          .accessibilityLabel("Base branch or revision")
        Button("Show") { choose(model.baseDraft) }
          .keyboardShortcut(.defaultAction)
          .disabled(model.baseDraft.trimmingCharacters(in: .whitespaces).isEmpty)
      }
    }
    .padding(14).frame(width: 340)
    .task {
      do {
        choicesError = nil
        let result = try await model.repository.baseChoices()
        if !Task.isCancelled { choices = result }
      } catch { if !Task.isCancelled { choicesError = error.localizedDescription } }
    }
  }

  @ViewBuilder
  private func section(_ title: String, _ refs: [String]) -> some View {
    if !refs.isEmpty {
      Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.top, 6)
      ForEach(refs, id: \.self) { ref in
        Button {
          choose(ref)
        } label: {
          HStack {
            Image(systemName: "checkmark").opacity(ref == model.preference.base?.ref ? 1 : 0)
              .accessibilityHidden(true)
            Text(ref).lineLimit(1).truncationMode(.middle)
            Spacer()
          }
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain).padding(.vertical, 2)
        .accessibilityAddTraits(ref == model.preference.base?.ref ? .isSelected : [])
      }
    }
  }

  private func sourceDescription(_ base: ReviewBaseChoice) -> String {
    switch base.source {
    case .detected: "\(base.ref) was detected; choose another to replace it."
    case .pi: "\(base.ref) came from Pi's checkpoint."
    case .human: "\(base.ref) is your choice."
    }
  }

  private func choose(_ ref: String) {
    model.recordInteraction()
    model.chooseBase(ref)
  }
}

/// A successful empty comparison names its view and offers the others.
struct EmptyComparisonView: View {
  @ObservedObject var model: RepositoryReviewModel

  var body: some View {
    VStack(spacing: 12) {
      Text(model.emptyComparisonMessage).font(.title3.weight(.semibold))
      if let comparison = model.comparison {
        Text("\(comparison.oldEndpoint.label) → \(comparison.newEndpoint.label)")
          .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
          .lineLimit(2).multilineTextAlignment(.center)
      }
      HStack(spacing: 10) {
        if model.agentComparison != nil, model.comparisonView != .pi {
          button("Pi's comparison", .pi)
        }
        if model.comparisonView != .uncommitted { button("Uncommitted", .uncommitted) }
        if model.comparisonView != .commits, model.canShowCommits {
          button("Last commit", .commits)
        }
        if model.comparisonView != .base, model.canShowBase { button(model.baseTitle, .base) }
      }
    }
    .padding(24)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Color(nsColor: .textBackgroundColor))
    .accessibilityElement(children: .contain)
  }

  private func button(_ title: String, _ view: ReviewComparisonView) -> some View {
    Button(title) {
      model.recordInteraction()
      model.showView(view)
    }
  }
}
