import AppKit
import SwiftUI
import WebKit

private struct ReviewCodeView: NSViewRepresentable {
  let webView: WKWebView
  func makeNSView(context: Context) -> WKWebView { webView }
  func updateNSView(_ nsView: WKWebView, context: Context) {}
}

/// The same signed counts appear beside the comparison's file count and the selected file's status.
struct ReviewLineCountsView: View {
  let counts: ReviewLineCounts
  var title: String? = nil

  var body: some View {
    HStack(spacing: 5) {
      if let title { Text(title).foregroundStyle(.secondary) }
      Text("−\(counts.deletions)").foregroundStyle(Color(nsColor: .systemRed))
      Text("+\(counts.additions)").foregroundStyle(Color(nsColor: .systemGreen))
    }
    .font(.caption.monospacedDigit().weight(.medium)).fixedSize()
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(
      "\(title.map { $0 + ": " } ?? "")\(counts.deletions) lines removed, \(counts.additions) added"
    )
  }
}

struct RepositoryReviewView: View {
  @ObservedObject var model: RepositoryReviewModel
  let presentation: WorkspacePresentationModel
  @FocusState private var findFocused: Bool

  var body: some View {
    VStack(spacing: 0) {
      ComparisonBar(model: model, presentation: presentation).frame(height: 40)
      Divider()
      if let error = model.error ?? model.persistenceError {
        Text(error).foregroundStyle(WorkspaceTone.negative.ink).textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading).padding(8)
      }
      if let warning = model.comparison?.warnings.first {
        Text(warning).font(.caption).foregroundStyle(.secondary).padding(6)
      }
      fileBar.frame(height: 36)
      if model.showingFind {
        Divider()
        findBar.controlSize(.small).padding(.horizontal, 10).padding(.vertical, 6)
      }
      Divider()
      // Retain the same host when Find, Files, or the workspace Feedback inspector changes.
      ZStack {
        ReviewCodeView(webView: model.webView).frame(maxWidth: .infinity, maxHeight: .infinity)
        if model.isEmptyComparison { EmptyComparisonView(model: model) }
      }
    }
    .onChange(of: model.findFocusToken) { _, _ in
      model.setMarkdownPreview(nil)
      model.showingFind = true
      findFocused = true
    }
  }

  /// One bar for the selected file: path, status, line counts, and file actions.
  private var fileBar: some View {
    HStack(spacing: 8) {
      filePath
      if let status = model.fileStatusTitle {
        Text(status).font(.caption.weight(.semibold)).foregroundStyle(.secondary).fixedSize()
      }
      if let counts = model.lineCounts, counts.additions + counts.deletions > 0 {
        ReviewLineCountsView(counts: counts)
      }
      if let details = model.changeDetails {
        Text(details).font(.caption.monospaced()).foregroundStyle(.secondary)
          .lineLimit(1).truncationMode(.middle).help(details).layoutPriority(-1)
          .accessibilityIdentifier("review-file-details")
      }
      Spacer(minLength: 4)
      if let side = model.markdownPreviewSide {
        if model.markdownPreviewSides.count > 1 {
          Picker(
            "Preview side",
            selection: Binding(
              get: { side }, set: { value in interact { model.setMarkdownPreview(value) } })
          ) {
            Text("Old").tag(ReviewMarkdownSide.old)
            Text("New").tag(ReviewMarkdownSide.new)
          }.pickerStyle(.segmented).labelsHidden().fixedSize()
        } else {
          Text(side == .old ? "Old file" : "New file").foregroundStyle(.secondary)
        }
      } else {
        changeNavigation
        if !model.narrowReading { displayPicker }
      }
      if let defaultSide = model.markdownPreviewSides.last {
        Toggle(
          "Preview",
          isOn: Binding(
            get: { model.markdownPreviewSide != nil },
            set: { on in interact { model.setMarkdownPreview(on ? defaultSide : nil) } })
        ).toggleStyle(.button).disabled(!model.canChangeDisplayMode)
          .accessibilityLabel("Preview rendered Markdown")
          .help("Toggle read-only Markdown preview; return to the source to comment")
      }
      Button {
        interact { model.addNote() }
      } label: {
        Image(systemName: "text.bubble")
      }
      .disabled(!model.canAnnotate)
      .accessibilityLabel(model.annotationActionTitle)
      .help("\(model.annotationActionTitle) (⇧⌘C); notes stay private until you send them")
      fileMenu
    }
    .controlSize(.small).padding(.horizontal, 10)
    .popover(isPresented: $model.showingRangeEditor, arrowEdge: .bottom) {
      RangeAnnotationEditor(model: model)
    }
  }

  private var filePath: some View {
    let path = model.selectedPath ?? ""
    let directory = (path as NSString).deletingLastPathComponent
    let name = path.isEmpty ? "No file selected" : (path as NSString).lastPathComponent
    return
      (Text(directory.isEmpty ? "" : directory + "/").foregroundStyle(.secondary)
      + Text(name).fontWeight(.semibold))
      .font(.callout).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
      .help(model.selectedPath ?? "No file selected")
      .accessibilityLabel("Selected file")
      .accessibilityValue(model.selectedPath ?? "No file selected")
      .layoutPriority(1)
  }

  private var displayPicker: some View {
    Picker(
      "Display",
      selection: Binding(
        get: { model.diffStyle ?? "" },
        set: { mode in interact { model.chooseDisplayMode(mode) } })
    ) {
      Text("Split").tag("split")
      Text("Unified").tag("unified")
    }.pickerStyle(.segmented).labelsHidden().fixedSize()
      .accessibilityLabel("Diff layout")
      .disabled(!model.canChangeDisplayMode)
  }

  private var changeNavigation: some View {
    HStack(spacing: 2) {
      Button {
        interact { model.nextChange(backwards: true) }
      } label: {
        Image(systemName: "chevron.up")
      }.accessibilityLabel("Previous change").help("Previous change in this file (⌥⌘↑)")
        .disabled(!model.canNavigateChanges)
      Button {
        interact { model.nextChange() }
      } label: {
        Image(systemName: "chevron.down")
      }.accessibilityLabel("Next change").help("Next change in this file (⌥⌘↓)")
        .disabled(!model.canNavigateChanges)
    }.buttonStyle(.borderless)
  }

  private var fileMenu: some View {
    Menu {
      if model.narrowReading {
        displayToggle("Split", mode: "split")
        displayToggle("Unified", mode: "unified")
      }
      displayToggle("Old File", mode: "old")
      displayToggle("New File", mode: "new")
      Divider()
      Toggle("Browse Unchanged Files", isOn: interactionBinding($model.showAllFiles))
      Button("Reveal in Finder") { interact { model.revealInFinder() } }
        .disabled(model.selectedPath == nil)
      Divider()
      Button(model.markdownPreviewSide == nil ? "Find… (⌘F)" : "Find in Source… (⌘F)") {
        interact { model.findFocusToken += 1 }
      }
      Button("Comment on Line Range…") { interact { model.showingRangeEditor = true } }
        .disabled(!model.canAnnotate)
    } label: {
      Image(systemName: "ellipsis.circle")
    }
    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
    .accessibilityLabel("File actions").help("Display, find, and file actions")
  }

  private func displayToggle(_ title: String, mode: String) -> some View {
    Toggle(
      title,
      isOn: Binding(
        get: { model.effectiveDisplayMode == mode },
        set: { on in
          interact { model.chooseDisplayMode(on ? mode : model.lastDiffMode) }
        })
    ).disabled(!model.canChangeDisplayMode)
  }

  private var findBar: some View {
    HStack(spacing: 8) {
      TextField("Find in file", text: interactionBinding($model.findQuery))
        .accessibilityLabel("Find in file")
        .textFieldStyle(.roundedBorder).focused($findFocused)
        .onSubmit {
          interact {
            model.find(backwards: NSApp.currentEvent?.modifierFlags.contains(.shift) == true)
          }
        }
        .onAppear { findFocused = true }
      Button {
        interact { model.find(backwards: true) }
      } label: {
        Image(systemName: "chevron.up")
      }.accessibilityLabel("Previous match").help("Previous match (Shift-Return)")
        .disabled(!model.canFind)
      Button {
        interact { model.find() }
      } label: {
        Image(systemName: "chevron.down")
      }.accessibilityLabel("Next match").help("Next match (Return)")
        .disabled(!model.canFind)
      if let result = model.searchResult {
        Text(result).font(.caption).foregroundStyle(.secondary)
      }
      Button("Done") { dismissFind() }.help("Close Find")
    }.onExitCommand { dismissFind() }
  }

  private func dismissFind() {
    model.showingFind = false
    findFocused = false
    model.webView.window?.makeFirstResponder(model.webView)
  }

  private func interact(_ action: () -> Void) {
    model.recordInteraction()
    action()
  }

  private func interactionBinding<Value>(_ binding: Binding<Value>) -> Binding<Value> {
    Binding(
      get: { binding.wrappedValue },
      set: { value in interact { binding.wrappedValue = value } })
  }
}

/// Explicit revisions from More. Fixed views apply with one click from the comparison bar.
struct ComparisonEditor: View {
  @ObservedObject var model: RepositoryReviewModel
  @State private var choices: (branches: [String], commits: [GitReviewCommit]) = ([], [])
  @State private var choicesError: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Compare revisions").font(.headline)
      if let comparison = model.comparison {
        DisclosureGroup("Displayed endpoints") {
          Text("\(comparison.oldEndpoint.label) → \(comparison.newEndpoint.label)")
            .font(.caption.monospaced()).textSelection(.enabled)
          Text(
            comparison.selection.scope.hasWorkingTree || comparison.selection.scope == .staged
              ? "Provisional local content · Refresh reads it again" : "Fixed commit contents"
          )
          .font(.caption).foregroundStyle(.secondary)
        }
      }
      Picker("Scope", selection: draftBinding(\.scope)) {
        ForEach(GitReviewScope.allCases, id: \.self) { scope in
          Text(scope.title).tag(scope)
        }
      }.disabled(model.isApplyingComparison)
      if model.comparisonDraft.scope.hasBase {
        revisionField("Base revision", path: \.base)
        Picker("Compare from", selection: draftBinding(\.sinceDivergence)) {
          Text("Exact revision").tag(false)
          Text("Common ancestor (since divergence)").tag(true)
        }.disabled(model.isApplyingComparison)
        if model.comparisonDraft.scope == .custom {
          revisionField("Target revision", path: \.target)
        }
      }
      if model.comparisonDraft.scope.hasWorkingTree {
        Toggle("Include untracked files", isOn: draftBinding(\.includeUntracked))
          .disabled(model.isApplyingComparison)
        if model.canKeepComparisonDraftPins && model.comparisonDraftKeepsPins {
          Text("While pins are kept, inclusion is saved for your next working-tree comparison.")
            .font(.caption).foregroundStyle(.secondary)
        }
      }
      if model.canKeepComparisonDraftPins {
        Toggle("Keep displayed endpoint pins", isOn: $model.comparisonDraftKeepsPins)
          .onChange(of: model.comparisonDraftKeepsPins) { _, _ in model.recordInteraction() }
          .disabled(model.isApplyingComparison)
          .help("Turn off to resolve the same revision expressions again after Apply succeeds")
      }
      Text(
        "Branch names, commit IDs, and Git revision expressions are supported. Changed choices resolve new endpoints only after Apply succeeds."
      )
      .font(.caption).foregroundStyle(.secondary)
      if let error = model.comparisonEditorError ?? choicesError {
        Text(error).foregroundStyle(WorkspaceTone.negative.ink).textSelection(.enabled)
          .accessibilityLabel("Comparison could not be applied: \(error)")
      }
      HStack {
        if model.isApplyingComparison { ProgressView().controlSize(.small) }
        Spacer()
        Button("Cancel") { model.cancelComparisonEditor() }.keyboardShortcut(.cancelAction)
        Button("Apply") {
          model.recordInteraction()
          model.applyComparisonDraft()
        }.keyboardShortcut(.defaultAction).disabled(model.isLoading)
      }
    }.padding(16).frame(width: 420)
      .task(id: model.endpoints) {
        do {
          choices = ([], [])
          choicesError = nil
          let result = try await model.repository.revisionChoices(pinned: model.endpoints)
          if !Task.isCancelled { choices = result }
        } catch { if !Task.isCancelled { choicesError = error.localizedDescription } }
      }
  }

  private func draftBinding<Value>(
    _ path: WritableKeyPath<GitReviewSelection, Value>
  ) -> Binding<Value> {
    Binding(
      get: { model.comparisonDraft[keyPath: path] },
      set: { value in
        model.recordInteraction()
        model.comparisonDraft[keyPath: path] = value
      })
  }

  private func revisionField(
    _ title: String, path: WritableKeyPath<GitReviewSelection, String>
  ) -> some View {
    HStack {
      TextField(title, text: draftBinding(path)).textFieldStyle(.roundedBorder)
        .accessibilityLabel(title)
      Menu("Choose…") {
        Button("HEAD") { choose("HEAD", path: path) }
        Button("Previous commit") { choose("HEAD~1", path: path) }
        Menu("Local branches") {
          ForEach(choices.branches, id: \.self) { branch in
            Button(branch) { choose(branch, path: path, sinceDivergence: true) }
          }
        }
        Menu("Recent commits") {
          ForEach(choices.commits, id: \.revision) { commit in
            Button("\(commit.revision.prefix(8)) \(commit.subject)") {
              choose(commit.revision, path: path, sinceDivergence: false)
            }
          }
        }
      }.fixedSize().accessibilityLabel("Choose \(title.lowercased())")
    }.disabled(model.isApplyingComparison)
  }

  private func choose(
    _ revision: String, path: WritableKeyPath<GitReviewSelection, String>,
    sinceDivergence: Bool? = nil
  ) {
    model.recordInteraction()
    model.comparisonDraft[keyPath: path] = revision
    model.comparisonDraftKeepsPins = false
    if path == \.base, let sinceDivergence {
      model.comparisonDraft.sinceDivergence = sinceDivergence
    }
  }
}

private struct RangeAnnotationEditor: View {
  @ObservedObject var model: RepositoryReviewModel
  @FocusState private var startFocused: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Comment on line range").font(.headline)
      Text(model.selectedPath ?? "No file selected").font(.caption.monospaced())
        .textSelection(.enabled).lineLimit(3)
      Picker("File side", selection: $model.rangeSide) {
        Text("Old file").tag("deletions")
        Text("New file").tag("additions")
      }.pickerStyle(.segmented)
      HStack {
        TextField("Start line", text: $model.rangeStart).focused($startFocused)
          .accessibilityLabel("Annotation start line")
        Text("through")
        TextField("End line", text: $model.rangeEnd)
          .accessibilityLabel("Annotation end line")
      }.textFieldStyle(.roundedBorder)
      Text(
        "\(model.lineCount(side: model.rangeSide)) lines on this side. The note opens in the diff and stays private until you send it."
      )
      .font(.caption).foregroundStyle(.secondary)
      if let error = model.rangeValidationError {
        Text(error).font(.caption).foregroundStyle(WorkspaceTone.negative.ink)
      }
      HStack {
        Spacer()
        Button("Cancel") { model.showingRangeEditor = false }.keyboardShortcut(.cancelAction)
        Button("Comment") { model.addRangeNote() }
          .keyboardShortcut(.defaultAction).disabled(model.rangeValidationError != nil)
      }
    }.padding(16).frame(width: 360)
      .onAppear { startFocused = true }
      .onChange(of: model.rangeSide) { _, _ in model.recordInteraction() }
      .onChange(of: model.rangeStart) { _, _ in model.recordInteraction() }
      .onChange(of: model.rangeEnd) { _, _ in model.recordInteraction() }
  }
}
