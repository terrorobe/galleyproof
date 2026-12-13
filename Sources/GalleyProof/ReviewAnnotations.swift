import CryptoKit
import Foundation

struct ReviewLocation: Codable, Equatable, Sendable {
  let file: GitReviewFile
  let oldEndpoint: GitReviewEndpoint
  let newEndpoint: GitReviewEndpoint
  let contentDigest: String
  /// SHA-256 of each side's text; nil when the side is absent or for anchors made before sides
  /// were recorded. They let a note show in another comparison with identical anchored content.
  var oldDigest: String? = nil
  var newDigest: String? = nil

  var isProvisional: Bool {
    oldEndpoint.kind == .index || oldEndpoint.kind == .workingTree
      || newEndpoint.kind == .index || newEndpoint.kind == .workingTree
  }

  // Ref aliases and presentation labels do not change the underlying review anchor.
  private var comparisonFields: [String] {
    [
      file.path, file.oldPath ?? "", file.status, String(file.isUntracked),
      file.oldMode ?? "", file.newMode ?? "", oldEndpoint.kind.rawValue,
      oldEndpoint.revision ?? "", newEndpoint.kind.rawValue, newEndpoint.revision ?? "",
    ]
  }

  var id: String {
    let data = (try? JSONEncoder().encode(comparisonFields + [contentDigest])) ?? Data()
    return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }

  static func make(
    file: GitReviewFile, content: GitReviewFileContent, comparison: GitReviewComparison
  ) -> Self {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let data = (try? encoder.encode(content)) ?? Data()
    return Self(
      file: file, oldEndpoint: comparison.oldEndpoint, newEndpoint: comparison.newEndpoint,
      contentDigest: rawDigest(data),
      oldDigest: content.notice == nil ? digest(content.oldContent) : nil,
      newDigest: content.notice == nil ? digest(content.newContent) : nil)
  }

  // Tag the proof, not the Codable schema. Never reinterpret or rewrite an older note's hashes:
  // the old readers consumed a leading UTF-8 BOM, even on a provisional index/working side.
  private static let rawPrefix = "raw-sha256:"
  fileprivate var hasRawBytes: Bool { contentDigest.hasPrefix(Self.rawPrefix) }

  private static func rawDigest(_ data: Data) -> String {
    rawPrefix + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  static func digest(_ text: String?) -> String? { text.map { rawDigest(Data($0.utf8)) } }

  /// For a legacy side, immutable Git identity can still prove equality independently of text
  /// decoding. Index object IDs in diff metadata need not describe the later on-demand read.
  fileprivate func sameCommittedSide(as other: Self, side: String) -> Bool {
    let here = endpoint(side: side)
    let there = other.endpoint(side: side)
    guard here.kind == .commit, there.kind == .commit, let revision = here.revision,
      let otherRevision = there.revision
    else { return false }
    let key = side == "deletions" ? \GitReviewFile.oldObjectID : \.newObjectID
    guard let blob = file[keyPath: key], let otherBlob = other.file[keyPath: key] else {
      return revision == otherRevision
    }
    guard blob == otherBlob else { return false }
    if revision == other.oldEndpoint.revision || revision == other.newEndpoint.revision {
      return true
    }
    // Outside the original tree we cannot rule out a colliding spelling there. A legacy
    // on-demand argv lookup could have read its sibling instead of the diff's reported blob.
    let name = path(side: side)
    return equalUTF8(name, name.decomposedStringWithCanonicalMapping)
      && equalUTF8(name, name.precomposedStringWithCanonicalMapping)
  }

  /// A whole-comparison legacy anchor has no side proof. Both original sides must be fixed
  /// (or absent), not merely two observations of the same mutable endpoint.
  fileprivate func sameFixedComparison(as other: Self) -> Bool {
    guard comparisonFields.elementsEqual(other.comparisonFields, by: equalUTF8) else {
      return false
    }
    let oldMatches =
      oldEndpoint.kind == .empty || file.isUntracked || file.status == "A"
      || sameCommittedSide(as: other, side: "deletions")
    let newMatches = file.status == "D" || sameCommittedSide(as: other, side: "additions")
    return oldMatches && newMatches
  }

  /// Note equality gates persistence and removal. Unlike anchor IDs, revisions also include
  /// labels, object IDs and the optional side digests exactly as stored.
  fileprivate func sameStoredFields(as other: Self) -> Bool {
    file == other.file && oldEndpoint == other.oldEndpoint && newEndpoint == other.newEndpoint
      && contentDigest == other.contentDigest && oldDigest == other.oldDigest
      && newDigest == other.newDigest
  }

  /// The repository path of one side; a rename's old side uses its origin.
  func path(side: String) -> String {
    side == "deletions" ? (file.oldPath ?? file.path) : file.path
  }

  func digest(side: String) -> String? { side == "deletions" ? oldDigest : newDigest }

  func endpoint(side: String) -> GitReviewEndpoint {
    side == "deletions" ? oldEndpoint : newEndpoint
  }

  /// The comparison this anchor was made in, with its endpoints pinned.
  var originalComparison: (selection: GitReviewSelection, endpoints: GitReviewEndpoints) {
    let scope: GitReviewScope =
      switch (oldEndpoint.kind, newEndpoint.kind) {
      case (.index, .workingTree): .unstaged
      case (_, .index): .staged
      case (_, .workingTree): .uncommitted
      default: .custom
      }
    var selection = GitReviewSelection(scope: scope)
    if scope == .custom {
      selection.base = oldEndpoint.revision ?? ""
      selection.target = newEndpoint.revision ?? "HEAD"
    }
    return (selection, GitReviewEndpoints(old: oldEndpoint, new: newEndpoint))
  }
}

/// Where a note stands in the displayed comparison.
enum ReviewNoteState: String, Equatable, Sendable {
  /// The anchored side's content is part of this comparison.
  case shown
  /// The working tree or index content under a provisional anchor changed since it was made.
  case outdated
  /// The comparison does not show the anchored content.
  case elsewhere
}

struct ReviewNote: Codable, Equatable, Identifiable, Sendable {
  var id = UUID().uuidString
  let location: ReviewLocation
  var side: String
  var start: Int
  var end: Int
  var kind = "change"
  var body = ""

  static func == (lhs: Self, rhs: Self) -> Bool {
    equalUTF8(lhs.id, rhs.id) && lhs.start == rhs.start && lhs.end == rhs.end
      && equalUTF8(lhs.side, rhs.side) && equalUTF8(lhs.kind, rhs.kind)
      && equalUTF8(lhs.body, rhs.body)
      && lhs.location.sameStoredFields(as: rhs.location)
  }

  var resourceID: String { "annotation-" + id }

  /// The note's anchored file path on its side.
  var path: String { location.path(side: side) }

  /// Identity of the anchor only; text edits do not change it.
  var anchorKey: String { "\(id)|\(location.id)|\(side)|\(start)|\(end)" }

  /// A changed file uses its actual path on the anchored side (including a rename's old path).
  /// Unchanged context must be a tracked target path, not another changed row at that name.
  func file(in comparison: GitReviewComparison, trackedPaths: [String]) -> GitReviewFile? {
    guard side == "deletions" || side == "additions" else { return nil }
    if side == "deletions",
      let renamed = comparison.files.first(where: { equalUTF8($0.oldPath, path) })
    {
      return renamed
    }
    if let changed = comparison.files.first(where: { equalUTF8($0.path, path) }) {
      return side == "deletions" && changed.oldPath != nil ? nil : changed
    }
    guard trackedPaths.contains(where: { equalUTF8($0, path) }) else { return nil }
    return GitReviewFile(path: path, oldPath: nil, status: "=")
  }

  /// True at a readable side with identical content and path. Before per-side digests, the
  /// complete location (including both sides' content and endpoints) must match exactly.
  func shows(in other: ReviewLocation) -> Bool {
    guard side == "deletions" || side == "additions", equalUTF8(path, other.path(side: side)),
      let shown = other.digest(side: side)
    else { return false }
    if location.hasRawBytes { return location.digest(side: side) == shown }
    if location.digest(side: side) != nil {
      return location.sameCommittedSide(as: other, side: side)
    }
    return location.oldDigest == nil && location.newDigest == nil
      && location.sameFixedComparison(as: other)
  }

  var mutableAnchorDigest: String? {
    guard location.hasRawBytes, side == "deletions" || side == "additions" else { return nil }
    return switch location.endpoint(side: side).kind {
    case .workingTree, .index: location.digest(side: side)
    case .empty, .commit: nil
    }
  }
  var isEmpty: Bool { body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

  private func revisionData() throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(self)
  }

  func change() throws -> ReviewChange { change(from: try revisionData()) }

  /// Check even empty placeholders, but only nonempty notes need a change row. Size validation
  /// and the revision use the same encoded bytes on the synchronous ledger-write path.
  func validatedChange(maximumBytes: Int) throws -> ReviewChange? {
    let data = try revisionData()
    guard data.count <= maximumBytes, feedbackText.utf8.count <= maximumBytes else {
      throw AgentReviewError(message: "Annotation exceeds the feedback size limit.")
    }
    return isEmpty ? nil : change(from: data)
  }

  private func change(from data: Data) -> ReviewChange {
    let revision = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    return ReviewChange(
      id: resourceID, revision: revision, kind: .annotation,
      path: location.file.path, saved: true)
  }

  /// The text sent to Pi. The stored `kind` stays for compatibility; notes carry no intent.
  var feedbackText: String { text(heading: "Note") }

  /// The pre-redesign wording, matched only when importing legacy retained drafts.
  var legacyFeedbackText: String {
    text(heading: kind == "question" ? "Question" : "Requested change")
  }

  private func text(heading: String) -> String {
    let old = location.oldEndpoint
    let new = location.newEndpoint
    return """
      \(heading) — \(location.file.path)
      Comparison: \(old.kind.rawValue) \(old.revision ?? old.label) → \(new.kind.rawValue) \(new.revision ?? new.label)
      Anchor: \(side) \(start == 0 ? "file" : "lines \(start)–\(end)"); content \(location.contentDigest)
      \(location.isProvisional ? "Provisional mutable-file anchor; verify before changing source.\n" : "")\(body)
      """
  }
}

/// A retained pre-migration draft whose structured anchor could not be matched safely.
/// Its original text/reference may be sent or explicitly removed, never guessed or reanchored.
struct RecoveredReviewAnnotation: Identifiable, Equatable {
  var id: ReviewChangeReference { change.reference }
  let change: ReviewChange
  let text: String

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.change == rhs.change && equalUTF8(lhs.text, rhs.text)
  }
}
