import Foundation

/// Attachment identity survives absent files, ownership conflicts, and missing presentations.
@MainActor
final class ReviewWorkspaceState {
  private(set) var drafts: [ReviewDraftSession]
  var selectedDraftPath: String?

  init(drafts: [ReviewDraftSession] = [], selectedDraftPath: String? = nil) {
    self.drafts = drafts
    self.selectedDraftPath = selectedDraftPath
  }

  func attach(_ draft: ReviewDraftSession) {
    var draft = draft
    if let index = drafts.firstIndex(where: { $0.path == draft.path }) {
      draft.resourceID = drafts[index].resourceID ?? draft.resourceID ?? UUID().uuidString
      drafts[index] = draft
      return
    }
    draft.resourceID = draft.resourceID ?? UUID().uuidString
    if draft.role == .body { drafts.insert(draft, at: 0) } else { drafts.append(draft) }
  }

  func remove(path: String) {
    drafts.removeAll { $0.path == path }
    if selectedDraftPath == path { selectedDraftPath = nil }
  }

  func rename(from oldPath: String, to newPath: String) {
    guard let index = drafts.firstIndex(where: { $0.path == oldPath }) else { return }
    drafts[index].path = newPath
    if selectedDraftPath == oldPath { selectedDraftPath = newPath }
  }
}
