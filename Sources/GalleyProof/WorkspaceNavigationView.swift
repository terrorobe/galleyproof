import SwiftUI

struct WorkspaceDocumentTabs: View {
  @ObservedObject var model: WorkspacePresentationModel
  let checkout: String?
  var review: RepositoryReviewModel?

  private var hasCode: Bool { checkout != nil }
  var showsReviewActions: Bool {
    review == nil || model.selectedPath != nil || (model.compact && model.showing)
  }

  var body: some View {
    HStack(spacing: 4) {
      ScrollView(.horizontal) {
        HStack(spacing: 6) {
          tab(title: hasCode ? "Code changes" : "Overview", path: nil, document: nil)
          ForEach(model.documents) { document in
            tab(title: document.title, path: document.path, document: document)
          }
        }.padding(.horizontal, 8)
      }.scrollIndicators(.hidden)
      Menu {
        Button(hasCode ? "Code changes" : "Overview") { model.onSelectDocument?(nil) }
        Divider()
        ForEach(model.documents) { document in
          Button(document.accessibleTitle) { model.onSelectDocument?(document.path) }
        }
      } label: {
        Image(systemName: "list.bullet")
      }
      .menuStyle(.borderlessButton).frame(width: 30)
      .accessibilityLabel("All review documents")
      .help("All documents, including tabs outside the visible strip")
      if showsReviewActions {
        WorkspaceReviewActions(model: model, review: review, checkout: checkout)
      }
    }.padding(.trailing, 8)
  }

  private func tab(title: String, path: String?, document: WorkspaceDocumentPresentation?)
    -> some View
  {
    HStack(spacing: 6) {
      Button {
        model.onSelectDocument?(path)
      } label: {
        HStack(spacing: 5) {
          if let document {
            document.icon
            if document.role == .body {
              Text("Primary").font(.caption2).foregroundStyle(WorkspaceTone.neutral.ink)
            }
            Text(title).lineLimit(1).truncationMode(.middle).frame(maxWidth: 190)
            if document.unsaved {
              Image(systemName: "circle.fill").font(.system(size: 6))
                .foregroundStyle(WorkspaceTone.attention.ink)
            }
            if document.updated {
              Image(systemName: "arrow.down.doc").font(.caption)
                .foregroundStyle(WorkspaceTone.progress.ink)
            }
          } else {
            Image(
              systemName: hasCode ? "chevron.left.forwardslash.chevron.right" : "square.grid.2x2")
            Text(title).lineLimit(1).foregroundStyle(WorkspaceTone.neutral.ink)
          }
        }
        .frame(width: document == nil ? 116 : nil, alignment: .leading)
        .contentShape(Rectangle())
      }.buttonStyle(.plain)
        .accessibilityLabel(document?.accessibleTitle ?? title)
        .accessibilityAddTraits(model.selectedPath == path ? .isSelected : [])
      if let document {
        Button {
          model.onCloseDocument?(document.path)
        } label: {
          Image(systemName: "xmark").font(.caption2).frame(width: 18, height: 22)
        }.buttonStyle(.plain).disabled(!model.canCloseDocuments)
          .accessibilityLabel("Close document \(document.title)")
          .help("Close this document; its file stays on disk")
      }
    }
    .padding(.horizontal, 8).padding(.vertical, 3)
    .background(
      model.selectedPath == path ? Color(nsColor: .controlBackgroundColor) : .clear,
      in: RoundedRectangle(cornerRadius: 6)
    )
    .help(document.map { "\($0.path)\n\($0.accessibleTitle)" } ?? title)
    .contextMenu {
      if let document {
        Button("Close document") { model.onCloseDocument?(document.path) }
          .disabled(!model.canCloseDocuments)
      }
    }
  }
}

struct WorkspaceOverview: View {
  @ObservedObject var model: WorkspacePresentationModel
  let title: String

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 22) {
        Text(title).font(.largeTitle.weight(.semibold))
        Text("Review documents and send feedback to Pi. Saving is local; answers stay in Pi.")
          .foregroundStyle(.secondary)
        if model.documents.isEmpty {
          Label("No documents attached", systemImage: "doc")
            .foregroundStyle(WorkspaceTone.neutral.ink)
          Text("Ask Pi to attach the documents for this review.").foregroundStyle(.secondary)
        }
        ForEach(model.documents) { document in
          VStack(alignment: .leading, spacing: 8) {
            HStack {
              document.icon
              Text(document.title).font(.headline)
              Text(document.role == .body ? "Primary body" : "Supporting document")
                .font(.caption).foregroundStyle(WorkspaceTone.neutral.ink)
              Spacer()
              Button("Open") { model.onOpenDocument?(document.path) }
            }
            Text(document.path).font(.caption.monospaced()).textSelection(.enabled)
            if let reason = document.unavailable {
              Text(reason).foregroundStyle(WorkspaceTone.attention.ink)
              Text("The association is retained. Open it to retry or close the association.")
                .font(.caption)
            } else if document.unsaved {
              Label("Unsaved edits · save before sending", systemImage: "pencil.circle")
                .foregroundStyle(WorkspaceTone.attention.ink)
            } else if document.editing {
              Text("Editor open · your review is protected")
                .foregroundStyle(WorkspaceTone.neutral.ink)
            }
            if document.updated {
              HStack {
                Text("New saved content available").foregroundStyle(WorkspaceTone.progress.ink)
                Button("Show latest") { model.onShowLatest?(document.path) }
              }
            }
            Divider()
          }
        }
        HStack {
          VStack(alignment: .leading, spacing: 4) {
            Text("Feedback").font(.headline)
            Text(
              model.draftCount == 0
                ? "No new items to send" : "\(model.draftCount) items ready to review"
            )
            .foregroundStyle(WorkspaceTone.neutral.ink)
          }
          Spacer()
          Button("Open feedback") { model.showDrafts() }
        }
        Text("Closing a document removes its association, not its source file.")
          .font(.caption).foregroundStyle(.secondary)
      }.frame(maxWidth: 880, alignment: .leading).padding(28).frame(maxWidth: .infinity)
    }.background(Color(nsColor: .textBackgroundColor))
  }
}

extension WorkspaceDocumentPresentation {
  fileprivate var icon: some View {
    Image(systemName: unavailable == nil ? "doc.text" : "exclamationmark.triangle")
      .foregroundStyle(unavailable == nil ? WorkspaceTone.neutral.ink : WorkspaceTone.attention.ink)
  }

  var accessibleTitle: String {
    ([title, role == .body ? "Primary body" : "Supporting document"]
      + (unsaved ? ["Unsaved edits"] : [])
      + (conflicted ? ["File conflict"] : [])
      + (updated ? ["New saved content available"] : [])
      + (unavailable != nil ? ["Unavailable"] : [])).joined(separator: ", ")
  }
}
