import Foundation

struct AgentReviewError: LocalizedError {
  let message: String
  var errorDescription: String? { message }
}

/// Limits reject new data. Undelivered batches and unacknowledged revisions are never evicted.
/// Closing a workspace does not consume an admission slot. Compact replay fences are historical
/// evidence, outside request admission accounting but still subject to the store's byte limit.
struct AgentReviewLimits {
  var attachments = 128
  var changesPerWorkspace = 2048
  var batches = 4096
  var requests = 100_000
  var connections = 256
  var heartbeatRequests = 2048
  var writtenReceipts = 4096
  var requestBytes = 1024 * 1024
  var feedbackBytes = 256 * 1024
  var privateDraftBytes = 4 * 1024 * 1024
  var responseBytes = 4 * 1024 * 1024
  var persistenceBytes = 32 * 1024 * 1024
}

struct AgentReviewResolvedComparison: Codable, Equatable, Sendable {
  let selection: GitReviewSelection
  let oldEndpoint: GitReviewEndpoint
  let newEndpoint: GitReviewEndpoint

  var endpoints: GitReviewEndpoints { GitReviewEndpoints(old: oldEndpoint, new: newEndpoint) }

  init(_ comparison: GitReviewComparison) {
    self.init(
      selection: comparison.selection, oldEndpoint: comparison.oldEndpoint,
      newEndpoint: comparison.newEndpoint)
  }

  var provisional: Bool {
    [oldEndpoint, newEndpoint].contains { $0.kind == .index || $0.kind == .workingTree }
  }

  init(
    selection: GitReviewSelection, oldEndpoint: GitReviewEndpoint, newEndpoint: GitReviewEndpoint
  ) {
    self.selection = selection
    self.oldEndpoint = oldEndpoint
    self.newEndpoint = newEndpoint
  }

  private enum CodingKeys: String, CodingKey {
    case selection, oldEndpoint, newEndpoint, provisional
  }

  init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      selection: try c.decode(GitReviewSelection.self, forKey: .selection),
      oldEndpoint: try c.decode(GitReviewEndpoint.self, forKey: .oldEndpoint),
      newEndpoint: try c.decode(GitReviewEndpoint.self, forKey: .newEndpoint))
  }

  func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(selection, forKey: .selection)
    try c.encode(oldEndpoint, forKey: .oldEndpoint)
    try c.encode(newEndpoint, forKey: .newEndpoint)
    try c.encode(provisional, forKey: .provisional)
  }

  /// Resolves only metadata. Applying mutable endpoints must read the current index/working tree.
  static func resolve(root: String, comparison: ReviewComparison) throws -> Self {
    let endpoints = try GitReviewRepository(root: URL(fileURLWithPath: root))
      .resolveEndpoints(comparison.selection)
    return Self(
      selection: comparison.selection, oldEndpoint: endpoints.old, newEndpoint: endpoints.new)
  }
}

/// Complete, validated presentation intent. It contains no source text and performs no UI work.
struct AgentReviewApplication: Codable, Equatable, Sendable {
  let workspaceID: String
  let ownerSessionID: String
  let epoch: String
  var checkpoint: ReviewCheckpoint
  var baseDrafts: [ReviewAttachment]
  var drafts: [ReviewAttachment]
  let resolvedComparison: AgentReviewResolvedComparison?

  /// Older pending rows can contain a synthetic Uncommitted comparison for an omitted field.
  var suppliedComparison: AgentReviewResolvedComparison? {
    checkpoint.comparison == nil ? nil : resolvedComparison
  }
}

/// Git inputs to prepare before presenting a checkpoint. Only a Pi-supplied comparison has pins.
struct AgentReviewDisplayComparison: Equatable, Sendable {
  let selection: GitReviewSelection
  let endpoints: GitReviewEndpoints?
  let base: String?
}

struct AgentReviewOwner: Codable, Equatable {
  let sessionID: String
  let clientID: String
  let connectionID: String
  let epoch: String
  var expiresAt: Date
}

/// One accepted binding operation, not the current human-editable target. Its independent ID
/// survives later presentation revisions and checkpoint ID reuse across ownership epochs.
struct AgentReviewTargetChange: Codable, Equatable {
  var id = UUID()
  let target: GitHubWorkspaceTarget
}

/// Presence proves a committed presentation, unlike a claim or pending checkpoint. Composition
/// lives in the workspace's title/drafts/isOpen/comparison fields; this adds identity and layout.
struct AgentReviewPresentation: Codable, Equatable {
  var revision = UUID().uuidString
  var resourceIDs: [String: String] = [:]
  var targetChange: AgentReviewTargetChange?
  var selectedDraftPath: String?
  var frame: String?
  /// Legacy GUI sessions restored comparisons from repository preferences. Import that source
  /// once through the normal prepared-comparison commit, without resolving Git during migration.
  var usesLegacyComparisonMetadata: Bool?
}

struct AgentReviewWorkspace: Codable, Equatable {
  let id: String
  var title: String
  let root: String?
  var owner: AgentReviewOwner?
  var drafts: [ReviewAttachment] = []
  var isOpen = false
  var displayedCheckpointID: String?
  var displayedSessionID: String?
  var displayedEpoch: String?
  var comparison: AgentReviewResolvedComparison?
  /// Nil decodes pre-authority rows. New rows without a presentation are not applied UI.
  var presentationVersion: Int? = 1
  var presentation: AgentReviewPresentation?
  /// Named GUI choices remain unpinned; agent-resolved checkpoints retain fixed endpoints.
  var comparisonPinned: Bool?
  /// Pi's latest applied comparison, retained while the human shows another view.
  var agentComparison: AgentReviewResolvedComparison?
  /// The human's comparison bar state; nil follows Pi.
  var comparisonPreference: ReviewComparisonPreference?
  var pending: AgentReviewApplication?
  var pendingReady = false
  var changes: [String: ReviewChange] = [:]
  var savedDocumentChanges: [String: ReviewChange] = [:]
  var externalChangeIDs: Set<String> = []
  var draftDigests: [String: String] = [:]
  /// Nil until legacy repository annotations have been imported; an empty array is authoritative.
  var annotations: [ReviewNote]?
  var observationFailure: String?
  var acknowledged: Set<ReviewChangeReference> = []
  // Checkpoint IDs stay unique within an owner epoch, including superseded checkpoints.
  var checkpointDigests: [String: String] = [:]

  /// Pre-bar rows recorded Pi's comparison only as a pinned, displayed checkpoint. Don't infer
  /// one for modern rows: the human can pin a view even when Pi supplied no comparison.
  var latestAgentComparison: AgentReviewResolvedComparison? {
    if let agentComparison { return agentComparison }
    guard comparisonPinned == true, displayedCheckpointID != nil,
      presentation?.usesLegacyComparisonMetadata != true,
      comparisonPreference == nil || comparisonPreference?.view == .pi
    else { return nil }
    return comparison
  }

  var preferredComparison: ReviewComparisonPreference {
    if let comparisonPreference { return comparisonPreference }
    guard let comparison else { return ReviewComparisonPreference() }
    return .restored(
      from: comparison.selection, pinned: comparisonPinned != false,
      agent: latestAgentComparison == comparison)
  }
}

/// Metadata needed to route and restore a closed review without reading its feedback history.
struct AgentReviewWorkspaceSummary: Codable, Equatable {
  let id: String
  let title: String
  let root: String?
  var owner: AgentReviewOwner?
  let displayedSessionID: String?
  let draftPaths: Set<String>
  let presentationVersion: Int?
  let presentation: ReviewWorkspaceSession?

  init(_ value: AgentReviewWorkspace) {
    id = value.id
    title = value.title
    root = value.root
    owner = value.owner
    displayedSessionID = value.displayedSessionID
    draftPaths = Set(value.drafts.map(\.path))
    presentationVersion = value.presentationVersion
    presentation = value.presentationSession
  }
}

extension AgentReviewWorkspace {
  var presentationSession: ReviewWorkspaceSession? {
    guard let presentation else { return nil }
    return ReviewWorkspaceSession(
      root: root,
      drafts: drafts.map {
        ReviewDraftSession(
          path: $0.path, role: $0.role, unavailableReason: $0.unavailableReason,
          resourceID: presentation.resourceIDs[$0.path])
      }, selectedDraftPath: presentation.selectedDraftPath, frame: presentation.frame,
      isOpen: isOpen, id: id, title: title, presentationRevision: presentation.revision)
  }
}

struct AgentReviewRequestScope: Codable, Equatable {
  let workspaceID: String
  let epoch: String
}

struct AgentReviewRequestRecord: Codable, Equatable {
  let digest: String
  let workspaceIDs: [String]
  var rejection: String? = nil
  var scope: AgentReviewRequestScope? = nil
  /// Exact associations for retirement; legacy unassociated records remain conservatively retained.
  var batchID: String? = nil
  var writtenPath: String? = nil
}

struct AgentReviewWrittenReceipt: Codable, Equatable {
  let sessionID: String
  let path: String
  let revision: String
}

struct AgentReviewPersistedState: Sendable {
  let profile: String
  var savedAt: Date
  var workspaces: [String: AgentReviewWorkspace] = [:]
  var coldWorkspaces: [String: AgentReviewWorkspaceSummary] = [:]
  var batches: [ReviewFeedbackBatch] = []
  /// Viewer-local exact processing evidence, bounded by retained batches and their references.
  /// Unlike the workspace gate, this history is not reset by forwarding or resubmission.
  var batchAcknowledgments: [String: Set<ReviewChangeReference>] = [:]
  var receipts: Set<String> = []
  var requests: [String: AgentReviewRequestRecord] = [:]
  var written: [AgentReviewWrittenReceipt] = []
  /// Live submission digests or permanent fences. A tagged receipt fence identifies a completed
  /// batch for its recipient; a legacy empty fence only prevents reuse of the submission ID.
  var submissions: [String: String] = [:]
  /// Non-document feedback only. Markdown editor buffers must never enter this store.
  var privateDrafts: [String: [String: String]] = [:]

  init(profile: String, savedAt: Date) {
    self.profile = profile
    self.savedAt = savedAt
  }
}
