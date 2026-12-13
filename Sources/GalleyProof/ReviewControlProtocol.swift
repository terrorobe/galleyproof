import Foundation

/// The v3 tagged union shared with PiExtension/protocol.ts. No editor or annotation bodies enter it.
enum ReviewControlOperation: Codable, Equatable, Sendable {
  case heartbeat(interactive: Bool, sessionFile: String? = nil, cwd: String)
  case claim(workspaceID: String? = nil, checkout: String? = nil, title: String? = nil)
  case state(workspaceID: String? = nil)
  case reveal(workspaceID: String)
  case stage(workspaceID: String, epoch: String, checkpoint: ReviewCheckpoint)
  case publish(workspaceID: String, epoch: String, checkpointID: String)
  case acknowledge(workspaceID: String, epoch: String, changes: [ReviewChangeReference])
  case written(path: String, revision: String)
  case receive
  case receipt(batchID: String)
  case close(workspaceID: String, epoch: String)
  case release(workspaceID: String, epoch: String)
  case disconnect

  private enum Keys: String, CodingKey {
    case action, interactive, sessionFile, cwd, workspaceID, checkout, title, epoch, checkpoint
    case checkpointID, changes, path, revision, batchID
  }

  init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: Keys.self)
    func string(_ key: Keys) throws -> String { try c.decode(String.self, forKey: key) }
    let action = try string(.action)
    let fields: [String: Set<String>] = [
      "heartbeat": ["interactive", "sessionFile", "cwd"],
      "claim": ["workspaceID", "checkout", "title"], "state": ["workspaceID"],
      "reveal": ["workspaceID"],
      "stage": ["workspaceID", "epoch", "checkpoint"],
      "publish": ["workspaceID", "epoch", "checkpointID"],
      "acknowledge": ["workspaceID", "epoch", "changes"],
      "written": ["path", "revision"], "receive": [], "receipt": ["batchID"],
      "close": ["workspaceID", "epoch"], "release": ["workspaceID", "epoch"], "disconnect": [],
    ]
    let raw = try decoder.container(keyedBy: ReviewWireKey.self)
    guard let allowed = fields[action],
      Set(raw.allKeys.map(\.stringValue)).isSubset(of: allowed.union(["action"]))
    else {
      throw DecodingError.dataCorruptedError(
        forKey: .action, in: c, debugDescription: "Unknown review action or unrelated fields.")
    }
    switch action {
    case "heartbeat":
      self = .heartbeat(
        interactive: try c.decode(Bool.self, forKey: .interactive),
        sessionFile: try c.decodeIfPresent(String.self, forKey: .sessionFile), cwd: try string(.cwd)
      )
    case "claim":
      self = .claim(
        workspaceID: try c.decodeIfPresent(String.self, forKey: .workspaceID),
        checkout: try c.decodeIfPresent(String.self, forKey: .checkout),
        title: try c.decodeIfPresent(String.self, forKey: .title))
    case "state":
      self = .state(workspaceID: try c.decodeIfPresent(String.self, forKey: .workspaceID))
    case "reveal": self = .reveal(workspaceID: try string(.workspaceID))
    case "stage":
      self = .stage(
        workspaceID: try string(.workspaceID), epoch: try string(.epoch),
        checkpoint: try c.decode(ReviewCheckpoint.self, forKey: .checkpoint))
    case "publish":
      self = .publish(
        workspaceID: try string(.workspaceID), epoch: try string(.epoch),
        checkpointID: try string(.checkpointID))
    case "acknowledge":
      self = .acknowledge(
        workspaceID: try string(.workspaceID), epoch: try string(.epoch),
        changes: try c.decode([ReviewChangeReference].self, forKey: .changes))
    case "written": self = .written(path: try string(.path), revision: try string(.revision))
    case "receive": self = .receive
    case "receipt": self = .receipt(batchID: try string(.batchID))
    case "close": self = .close(workspaceID: try string(.workspaceID), epoch: try string(.epoch))
    case "release":
      self = .release(workspaceID: try string(.workspaceID), epoch: try string(.epoch))
    case "disconnect": self = .disconnect
    default:
      throw DecodingError.dataCorruptedError(
        forKey: .action, in: c, debugDescription: "Unknown review action.")
    }
  }

  func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: Keys.self)
    func action(_ name: String) throws { try c.encode(name, forKey: .action) }
    func owned(_ name: String, _ id: String, _ epoch: String) throws {
      try action(name)
      try c.encode(id, forKey: .workspaceID)
      try c.encode(epoch, forKey: .epoch)
    }
    switch self {
    case .heartbeat(let interactive, let file, let cwd):
      try action("heartbeat")
      try c.encode(interactive, forKey: .interactive)
      try c.encodeIfPresent(file, forKey: .sessionFile)
      try c.encode(cwd, forKey: .cwd)
    case .claim(let id, let checkout, let title):
      try action("claim")
      try c.encodeIfPresent(id, forKey: .workspaceID)
      try c.encodeIfPresent(checkout, forKey: .checkout)
      try c.encodeIfPresent(title, forKey: .title)
    case .state(let id):
      try action("state")
      try c.encodeIfPresent(id, forKey: .workspaceID)
    case .reveal(let id):
      try action("reveal")
      try c.encode(id, forKey: .workspaceID)
    case .stage(let id, let epoch, let checkpoint):
      try owned("stage", id, epoch)
      try c.encode(checkpoint, forKey: .checkpoint)
    case .publish(let id, let epoch, let checkpoint):
      try owned("publish", id, epoch)
      try c.encode(checkpoint, forKey: .checkpointID)
    case .acknowledge(let id, let epoch, let changes):
      try owned("acknowledge", id, epoch)
      try c.encode(changes, forKey: .changes)
    case .written(let path, let revision):
      try action("written")
      try c.encode(path, forKey: .path)
      try c.encode(revision, forKey: .revision)
    case .receive: try action("receive")
    case .receipt(let id):
      try action("receipt")
      try c.encode(id, forKey: .batchID)
    case .close(let id, let epoch): try owned("close", id, epoch)
    case .release(let id, let epoch): try owned("release", id, epoch)
    case .disconnect: try action("disconnect")
    }
  }
}

private struct ReviewWireKey: CodingKey {
  let stringValue: String
  let intValue: Int? = nil
  init?(stringValue: String) { self.stringValue = stringValue }
  init?(intValue: Int) { return nil }
}

struct ReviewChangeReference: Codable, Equatable, Hashable, Sendable {
  let id: String
  let revision: String
}

struct ReviewAttachment: Codable, Equatable, Sendable {
  var path: String
  var role: ReviewDraftRole
  var unavailableReason: String? = nil
}

struct ReviewComparison: Codable, Equatable, Sendable {
  var scope: GitReviewScope
  var base: String? = nil
  var target: String? = nil
  var sinceDivergence: Bool? = nil
  var includeUntracked: Bool? = nil

  var selection: GitReviewSelection {
    var value = GitReviewSelection()
    value.scope = scope
    if let base { value.base = base }
    if let target { value.target = target }
    if let sinceDivergence { value.sinceDivergence = sinceDivergence }
    if let includeUntracked { value.includeUntracked = includeUntracked }
    return value
  }
}

struct ReviewCheckpoint: Codable, Equatable, Sendable {
  var id: String
  var title: String? = nil
  var targetURL: String? = nil
  var comparison: ReviewComparison? = nil
  var drafts: [ReviewAttachment]? = nil
  var remove: [String]? = nil
  var detach: [String]? = nil
  var order: [String]? = nil
  var selected: String? = nil
  var focus: Bool? = nil

  func validatedTarget() throws -> GitHubWorkspaceTarget? {
    guard let targetURL else { return nil }
    guard targetURL.hasPrefix("https://"),
      let url = URL(string: targetURL, encodingInvalidCharacters: false),
      let target = GitHubWorkspaceTarget(url: url),
      // Do not let URL parsing silently repair an authority or discard extra components.
      [target.url.absoluteString, target.url.absoluteString + "/"].contains(targetURL.lowercased())
    else {
      throw AgentReviewError(message: "targetURL requires a bare HTTPS issue or pull request URL.")
    }
    return target
  }
}

struct ReviewChange: Codable, Equatable, Sendable {
  enum Kind: String, Codable, Sendable { case document, annotation, feedback }
  var id: String
  var revision: String
  var kind: Kind
  var path: String? = nil
  var saved: Bool
  var submitted: Bool = false
  var acknowledged: Bool = false

  var reference: ReviewChangeReference { ReviewChangeReference(id: id, revision: revision) }

  init(
    id: String, revision: String, kind: Kind, path: String? = nil, saved: Bool,
    submitted: Bool = false, acknowledged: Bool = false
  ) {
    self.id = id
    self.revision = revision
    self.kind = kind
    self.path = path
    self.saved = saved
    self.submitted = submitted
    self.acknowledged = acknowledged
  }

  private enum CodingKeys: String, CodingKey {
    case id, revision, kind, path, saved, submitted, acknowledged
  }

  init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      id: try c.decode(String.self, forKey: .id),
      revision: try c.decode(String.self, forKey: .revision),
      kind: try c.decode(Kind.self, forKey: .kind),
      path: try c.decodeIfPresent(String.self, forKey: .path),
      saved: try c.decode(Bool.self, forKey: .saved),
      submitted: try c.decodeIfPresent(Bool.self, forKey: .submitted) ?? false,
      acknowledged: try c.decodeIfPresent(Bool.self, forKey: .acknowledged) ?? false)
  }
}

struct ReviewFeedbackBatch: Codable, Equatable, Sendable {
  let id: String
  let workspaceID: String
  let recipientSessionID: String
  let checkpointID: String?
  let createdAt: String
  let changes: [ReviewChange]
  let text: String
  var delivered: Bool
}

struct ReviewWorkspacePublicState: Codable, Equatable, Sendable {
  let id: String
  let title: String
  let root: String?
  let epoch: String?
  let ownerSessionID: String?
  let ownerActive: Bool
  let isOpen: Bool
  let drafts: [ReviewAttachment]
  let displayedCheckpointID: String?
  let pendingCheckpointID: String?
  let pendingReady: Bool
  let blockedReason: String?
  let changes: [ReviewChange]
  var resolvedComparison: AgentReviewResolvedComparison? = nil
}

struct ReviewControlResult: Codable, Equatable, Sendable {
  var workspaces: [ReviewWorkspacePublicState] = []
  var batches: [ReviewFeedbackBatch] = []

  var supportsTargetURL: Bool?
  var supportsReveal: Bool?

  init(
    workspaces: [ReviewWorkspacePublicState] = [], batches: [ReviewFeedbackBatch] = [],
    supportsTargetURL: Bool? = nil, supportsReveal: Bool? = nil
  ) {
    self.workspaces = workspaces
    self.batches = batches
    self.supportsTargetURL = supportsTargetURL
    self.supportsReveal = supportsReveal
  }

  private enum CodingKeys: String, CodingKey {
    case workspaces, batches, supportsTargetURL, supportsReveal
  }
  init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    workspaces = try c.decodeIfPresent([ReviewWorkspacePublicState].self, forKey: .workspaces) ?? []
    batches = try c.decodeIfPresent([ReviewFeedbackBatch].self, forKey: .batches) ?? []
    supportsTargetURL = try c.decodeIfPresent(Bool.self, forKey: .supportsTargetURL)
    supportsReveal = try c.decodeIfPresent(Bool.self, forKey: .supportsReveal)
  }
}
