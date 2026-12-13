import Foundation

/// A viewer-local confirmation snapshot, not an agent control capability. Any durable mutation
/// invalidates it; committing also rechecks volatile ownership and live presentation constraints.
struct AgentReviewRetirementCandidate: Equatable {
  let workspaceID: String
  let title: String
  let completedBatchCount: Int
  let revision: UUID
}

/// Tombstones share the durable replay journal and preserve rejections after history retirement.
/// They contain no feedback text, attachments, recipients, or checkpoint payloads and do not
/// consume active request admission slots. The store's finite byte limit still applies.
enum AgentReviewRetirement {
  /// Persistent tag, deliberately outside the SHA-256 request-digest namespace.
  static let recordDigest = "retired-v1"
  static let rejection = "This review history was permanently retired; use a new request ID."

  static func workspaceKey(_ id: String) -> String { "retired-workspace:" + id }

  static var tombstone: AgentReviewRequestRecord {
    AgentReviewRequestRecord(digest: recordDigest, workspaceIDs: [], rejection: rejection)
  }
}

extension AgentReviewRequestRecord {
  var isRetirementTombstone: Bool { digest == AgentReviewRetirement.recordDigest }
}
