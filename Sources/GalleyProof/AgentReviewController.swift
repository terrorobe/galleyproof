import CryptoKit
import Foundation

/// Session leases, presentation intent, and the durable human-feedback outbox; never window control.
@MainActor
final class AgentReviewController {
  static let leaseDuration: TimeInterval = 20

  let profile: String
  private(set) var persistenceError: String?
  /// Called at stage and again before application. Check live document ownership/close constraints here.
  var validateApplication: (AgentReviewApplication) throws -> Void = { _ in }
  /// The coordinator supplies interaction policy, active editors, selection gestures and pending closes.
  var presentationBlocker: (String) -> ReviewUpdateBlocker? = { _ in nil }
  /// Additional live UI evidence not owned by this ledger (open windows, editors, pending closes).
  var retirementBlocker: (String) -> String? = { _ in nil }
  /// IDs whose retained presentation may have changed. A new connection can have no workspaces.
  var didChange: (Set<String>) -> Void = { _ in }
  private var workspacesBySession: [String: Set<String>] = [:]
  private var undeliveredBySession: [String: [ReviewFeedbackBatch]] = [:]
  private var batchesByWorkspace: [String: [ReviewFeedbackBatch]] = [:]
  private var privateBytes = 0
  /// A newer edit or synchronous commit supersedes an in-flight idle write's completion.
  private var pendingObservations: [String: UUID] = [:]
  private var failedLookups: Set<String> = []

  private var workspaceIDs: Set<String> {
    Set(state.workspaces.keys).union(state.coldWorkspaces.keys)
  }

  private func owner(of id: String) -> AgentReviewOwner? {
    state.workspaces[id]?.owner ?? state.coldWorkspaces[id]?.owner
  }
  /// Cold path: initialize the scheduler after launch or a global persistence gate transition.
  var readyWorkspaceIDs: [String] { state.workspaces.values.filter(\.pendingReady).map(\.id) }
  func ownedWorkspaceIDs(session: String) -> Set<String> { workspacesBySession[session] ?? [] }
  func ownerSessionID(workspaceID: String) -> String? {
    owner(of: workspaceID)?.sessionID
  }
  /// A live connection, not the reconnect grace reserved for a previous owner.
  func activeOwnerEpoch(workspaceID: String, sessionID: String, clientID: String?) -> String? {
    guard let owner = owner(of: workspaceID), owner.sessionID == sessionID,
      owner.clientID == clientID, reconnectGrace[workspaceID] == nil,
      ownerIsActive(owner, workspaceID: workspaceID)
    else { return nil }
    return owner.epoch
  }
  private var retirementRevision = UUID()

  private struct Connection {
    let clientID: String
    let id: String
    var expiresAt: Date
  }
  private let store: AgentReviewStore
  private let clock: () -> Date
  private let limits: AgentReviewLimits
  private var state: AgentReviewPersistedState
  private var connections: [String: Connection] = [:]
  private var reconnectGrace: [String: Date] = [:]
  private var failedToLoad = false
  private struct Heartbeat {
    let digest: String
    let expiresAt: Date
  }
  private var heartbeats: [String: Heartbeat] = [:]

  init(
    store: AgentReviewStore = AgentReviewStore(),
    profile: String = ViewerProfile.name ?? "default",
    clock: @escaping () -> Date = Date.init,
    limits: AgentReviewLimits = AgentReviewLimits()
  ) {
    self.store = store
    self.profile = profile
    self.clock = clock
    self.limits = limits
    state = AgentReviewPersistedState(profile: profile, savedAt: clock())
    do {
      state = try store.load(profile: profile, now: clock())
      rebuildVolatileState()
    } catch {
      failedToLoad = true
      persistenceError = error.localizedDescription
    }
  }

  /// Recovery is explicit: corrupt data is never overwritten with an empty state.
  func retryPersistence() throws {
    if failedToLoad {
      let loaded = try store.load(profile: profile, now: clock())
      state = loaded
      connections = [:]
      heartbeats = [:]
      rebuildVolatileState()
      failedToLoad = false
    } else {
      // A malformed cold row must be repaired, not overwritten by an unrelated retry.
      for id in Array(failedLookups) { _ = try readWorkspace(id) }
      _ = try persist()
    }
    persistenceError = nil
    retirementRevision = UUID()
    didChange(Set(state.workspaces.keys))
  }

  /// Only the pending launch-recovery route calls this, while review mutations are gated.
  /// A repaired ledger replaces failed migration state; standalone editors are not ledger-owned.
  func reloadForRestoration() throws {
    do {
      state = try store.load(profile: profile, now: clock())
    } catch {
      persistenceError = error.localizedDescription
      throw error
    }
    connections = [:]
    heartbeats = [:]
    rebuildVolatileState()
    failedToLoad = false
    persistenceError = nil
    retirementRevision = UUID()
    didChange(Set(state.workspaces.keys))
  }

  private func rebuildVolatileState() {
    failedLookups.removeAll()
    pendingObservations.removeAll()
    privateBytes = state.workspaces.values.reduce(0) {
      $0 + privateFeedbackBytes(in: $1, drafts: state.privateDrafts[$1.id])
    }
    batchesByWorkspace = Dictionary(grouping: state.batches, by: \.workspaceID)
    undeliveredBySession = Dictionary(
      grouping: state.batches.filter { !state.receipts.contains($0.id) }, by: \.recipientSessionID)
    reconnectGrace = [:]
    workspacesBySession = [:]
    for id in workspaceIDs {
      guard let owner = owner(of: id) else { continue }
      workspacesBySession[owner.sessionID, default: []].insert(id)
      if owner.expiresAt > state.savedAt {
        reconnectGrace[id] = clock().addingTimeInterval(Self.leaseDuration)
      }
    }
  }

  /// The bridge needs Git inputs only for new work. perform still validates the full request,
  /// its digest and replay fences, including after any asynchronous Git read.
  func needsGitInputs(session: String, requestID: String?) throws -> Bool {
    guard let requestID else { return false }
    return state.requests[try requestKey(session: session, id: requestID)] == nil
  }

  private func requestKey(session: String, id: String) throws -> String {
    try identifier(id)
    return Self.digest(try encoded([session, id]))
  }

  /// Stable request IDs never repeat semantic effects. Heartbeats are volatile lease notifications.
  func perform(
    _ request: ControlRequest, resolvedCheckout: String? = nil,
    resolvedComparison: AgentReviewResolvedComparison? = nil,
    prepareReveal: (String) throws -> Void = { _ in
      throw AgentReviewError(message: "Live workspace focus checks are unavailable.")
    },
    prepareClose: (String) throws -> ReviewWorkspaceSession? = { _ in
      throw AgentReviewError(message: "Live workspace close checks are unavailable.")
    }
  ) throws -> ReviewControlResult {
    guard request.command == .review, request.protocolVersion == ControlEndpoint.protocolVersion,
      request.profile == nil || request.profile == profile,
      let operation = request.review, let session = request.sessionID, let client = request.clientID
    else {
      throw failure(
        "Review control requires protocol 3 and matching profile/session/client identity.")
    }
    try identifier(session)
    try identifier(client)
    let bytes = try encoded(request)
    guard bytes.count <= limits.requestBytes else { throw failure("Review request is too large.") }
    switch operation {
    case .state(let workspaceID):
      if let workspaceID, !containsWorkspace(workspaceID) {
        throw failure("Unknown review workspace.")
      }
      let ids = workspaceID.map { [$0] } ?? ownedWorkspaceIDs(session: session).sorted()
      return try bounded(result(ids: ids, session: session, client: client))
    case .receive:
      _ = try connection(session, client)
      return try bounded(ReviewControlResult(batches: try receivedBatches(session: session)))
    default: break
    }
    guard let requestID = request.requestID else {
      throw failure("A stable request ID is required.")
    }
    let key = try requestKey(session: session, id: requestID)
    let digest = Self.digest(bytes)
    if case .heartbeat(let interactive, let sessionFile, let cwd) = operation {
      try requirePersistence()
      return try heartbeat(
        session: session, client: client, key: key, digest: digest, interactive: interactive,
        sessionFile: sessionFile, cwd: cwd)
    }
    if let previous = state.requests[key] {
      guard !previous.isRetirementTombstone else {
        throw failure(AgentReviewRetirement.rejection)
      }
      guard previous.digest == digest else {
        throw failure("Request ID was reused with a different payload.")
      }
      if let rejection = previous.rejection { throw failure(rejection) }
      return try bounded(result(ids: previous.workspaceIDs, session: session, client: client))
    }
    try requirePersistence()
    if let previous = heartbeats[key], previous.expiresAt > clock() {
      throw failure("Request ID was reused with a different payload.")
    }
    let scope = requestScope(operation)
    let previousState = state
    let previousConnections = connections
    let previousGrace = reconnectGrace
    do {
      var affected: Set<String> = []
      let ids = try mutate(
        operation, session: session, client: client, requestID: requestID,
        resolvedCheckout: resolvedCheckout, resolvedComparison: resolvedComparison,
        affected: &affected, prepareReveal: prepareReveal, prepareClose: prepareClose)
      var record = AgentReviewRequestRecord(digest: digest, workspaceIDs: ids, scope: scope)
      if case .receipt(let batchID) = operation { record.batchID = batchID }
      if case .written(let path, _) = operation { record.writtenPath = try absolutePath(path) }
      state.requests[key] = record
      compactReplayState()
      guard admittedRequestCount <= limits.requests else {
        throw failure("Review request journal is full; retained replay protection was not removed.")
      }
      let response = try bounded(result(ids: ids, session: session, client: client))
      affected.formUnion(try persist())
      for id in ids {
        if let prior = previousState.workspaces[id]?.owner?.sessionID
          ?? previousState.coldWorkspaces[id]?.owner?.sessionID,
          prior != state.workspaces[id]?.owner?.sessionID
        {
          removeOwnerIndex(id, session: prior)
        }
        if let owner = state.workspaces[id]?.owner {
          workspacesBySession[owner.sessionID, default: []].insert(id)
        }
      }
      if case .receipt(let batchID) = operation {
        undeliveredBySession[session]?.removeAll { $0.id == batchID }
        if undeliveredBySession[session]?.isEmpty == true {
          undeliveredBySession.removeValue(forKey: session)
        }
      }
      didChange(affected.union(ids))
      return response
    } catch {
      state = previousState
      connections = previousConnections
      reconnectGrace = previousGrace
      if persistenceError == nil {
        state.requests[key] = AgentReviewRequestRecord(
          digest: digest, workspaceIDs: [], rejection: error.localizedDescription, scope: scope)
        compactReplayState()
        if admittedRequestCount <= limits.requests {
          do {
            let saved = try persist()
            if !saved.isEmpty { didChange(saved) }
          } catch {
            state = previousState
            throw error
          }
        } else {
          state = previousState
        }
      }
      throw error
    }
  }

  /// Retry deduplication lasts for the notification's lease, not the lifetime of the outbox.
  /// After expiry a heartbeat can register a new connection, but can never revive an old owner epoch.
  private func heartbeat(
    session: String, client: String, key: String, digest: String, interactive: Bool,
    sessionFile: String?, cwd: String
  ) throws -> ReviewControlResult {
    guard interactive else { throw failure("Review ownership requires an interactive runtime.") }
    // Lease renewal validates these strings but does not open or retain either path.
    try validateAbsolutePath(cwd)
    if let sessionFile { try validateAbsolutePath(sessionFile) }
    let response = try bounded(ReviewControlResult(supportsTargetURL: true, supportsReveal: true))
    if let previous = state.requests[key] {
      guard previous.digest == digest else {
        throw failure("Request ID was reused with a different payload.")
      }
      if let rejection = previous.rejection { throw failure(rejection) }
      return response
    }
    let now = clock()
    let liveHeartbeats = heartbeats.filter { $0.value.expiresAt > now }
    if let previous = liveHeartbeats[key] {
      guard previous.digest == digest else {
        throw failure("Request ID was reused with a different payload.")
      }
      return response
    }
    let old = connections[session].flatMap { $0.expiresAt > now ? $0 : nil }
    if let old, old.clientID != client {
      throw failure("This session already has a healthy interactive runtime.")
    }
    guard old != nil || connections.values.filter({ $0.expiresAt > now }).count < limits.connections
    else {
      throw failure("Too many review runtime registrations.")
    }
    guard liveHeartbeats.count < limits.heartbeatRequests else {
      throw failure("Too many heartbeat notifications in one lease interval.")
    }
    let current = Connection(
      clientID: client, id: old?.id ?? UUID().uuidString,
      expiresAt: now.addingTimeInterval(Self.leaseDuration))
    let expired = old == nil ? reconcileLeaseDeadlines(at: now) : []
    connections[session] = current
    heartbeats = liveHeartbeats
    heartbeats[key] = Heartbeat(digest: digest, expiresAt: current.expiresAt)
    if old == nil { didChange(expired.union(connectionWorkspaceIDs(session: session))) }
    return response
  }

  private func removeOwnerIndex(_ id: String, session: String) {
    workspacesBySession[session]?.remove(id)
    if workspacesBySession[session]?.isEmpty == true {
      workspacesBySession.removeValue(forKey: session)
    }
  }

  /// Connection edges affect both the owner's windows and reviews still addressed to this session.
  private func connectionWorkspaceIDs(session: String) -> Set<String> {
    ownedWorkspaceIDs(session: session).union(
      state.workspaces.values.lazy.filter { $0.displayedSessionID == session }.map(\.id)
    ).union(state.coldWorkspaces.values.lazy.filter { $0.displayedSessionID == session }.map(\.id))
  }

  /// Consume time edges without projecting the ledger or changing any durable review state.
  func reconcileLeaseDeadlines(at now: Date) -> Set<String> {
    var affected: Set<String> = []
    for (session, connection) in connections where connection.expiresAt <= now {
      connections.removeValue(forKey: session)
      affected.formUnion(connectionWorkspaceIDs(session: session))
    }
    for (id, deadline) in reconnectGrace where deadline <= now {
      reconnectGrace.removeValue(forKey: id)
      affected.insert(id)
    }
    return affected
  }

  private func requestScope(_ operation: ReviewControlOperation) -> AgentReviewRequestScope? {
    switch operation {
    case .stage(let id, let epoch, _), .publish(let id, let epoch, _),
      .acknowledge(let id, let epoch, _), .release(let id, let epoch), .close(let id, let epoch):
      return AgentReviewRequestScope(workspaceID: id, epoch: epoch)
    default: return nil
    }
  }

  private var admittedRequestCount: Int {
    state.requests.values.filter { record in
      if let id = record.batchID, state.submissions[id]?.hasPrefix(Self.receiptFencePrefix) == true
      {
        return false  // The receipt request is retained only for exact replay.
      }
      return !record.isRetirementTombstone
    }.count
  }

  private func compactReplayState() {
    state.requests = state.requests.filter { _, record in
      guard let scope = record.scope else { return true }
      return owner(of: scope.workspaceID)?.epoch == scope.epoch
    }
  }

  /// Keep exact gates for live metadata, the last saved revisions and retained batch references.
  private func compactAcknowledgments(
    _ value: inout AgentReviewWorkspace, batches: [ReviewFeedbackBatch]
  ) {
    guard !value.acknowledged.isEmpty else { return }
    let retained = Set(
      value.changes.values.map(\.reference) + value.savedDocumentChanges.values.map(\.reference)
        + batches.flatMap { $0.changes.map(\.reference) })
    value.acknowledged.formIntersection(retained)
  }

  private func mutate(
    _ operation: ReviewControlOperation, session: String, client: String, requestID: String,
    resolvedCheckout: String?, resolvedComparison: AgentReviewResolvedComparison?,
    affected: inout Set<String>, prepareReveal: (String) throws -> Void,
    prepareClose: (String) throws -> ReviewWorkspaceSession?
  ) throws -> [String] {
    switch operation {
    case .claim(let workspaceID, let checkout, let title):
      let connection = try connection(session, client)
      guard workspaceID == nil || checkout == nil else {
        throw failure("Choose a workspace ID or a checkout, not both.")
      }
      if let title { try identifier(title) }
      let id: String
      let root: String?
      if let workspaceID {
        let existing = try workspace(workspaceID)
        id = existing.id
        root = existing.root
      } else if let checkout {
        _ = try absolutePath(checkout)
        guard let resolvedCheckout else { throw failure("Checkout discovery was not prepared.") }
        root = try absolutePath(resolvedCheckout)
        id = root!
      } else {
        root = nil
        id = "document-" + Self.digest(try encoded([profile, session, requestID]))
      }
      if !containsWorkspace(id) {
        var created = AgentReviewWorkspace(
          id: id,
          title: title ?? root.map { URL(fileURLWithPath: $0).lastPathComponent }
            ?? "Document review",
          root: root)
        // Retirement has already reconciled legacy notes. Do not reimport that deleted history.
        if isRetired(workspaceID: id) { created.annotations = [] }
        state.workspaces[id] = created
      }
      var value = try workspace(id)
      if let owner = value.owner, ownerIsActive(value) {
        let current =
          owner.sessionID == session && owner.clientID == client
          && owner.connectionID == connection.id
        let reconnecting = reconnectGrace[id] != nil && owner.sessionID == session
        guard current || reconnecting else { throw failure("Workspace has a healthy owner.") }
        if current { return [id] }
      }
      // Old-epoch controls are rejected by owned(), so their checkpoint/request tombstones can retire.
      value.checkpointDigests = [:]
      value.owner = AgentReviewOwner(
        sessionID: session, clientID: client, connectionID: connection.id,
        epoch: UUID().uuidString, expiresAt: connection.expiresAt)
      // Claim is ownership, not a presentation update.
      if let title, value.presentation == nil { value.title = title }
      state.workspaces[id] = value
      reconnectGrace.removeValue(forKey: id)
      return [id]
    case .reveal(let id):
      _ = try connection(session, client)
      let value = try workspace(id)
      guard value.isOpen else { throw failure("This review workspace is not open.") }
      if let owner = value.owner, owner.sessionID != session {
        throw failure("Ask the owning session to reveal this workspace.")
      }
      // Navigation needs no claim, including after this session reconnects. Preparing the
      // focus on a fresh request keeps a socket retry from switching back after a human leaves.
      try prepareReveal(id)
      return [id]
    case .stage(let id, let epoch, let checkpoint):
      var value = try owned(id, session, client, epoch)
      try identifier(checkpoint.id)
      let checkpointDigest = Self.digest(try encoded(checkpoint))
      if let previous = value.checkpointDigests[checkpoint.id] {
        guard previous == checkpointDigest else {
          throw failure("Checkpoint ID was reused with different content.")
        }
        guard
          value.pending?.checkpoint.id == checkpoint.id
            || value.displayedCheckpointID == checkpoint.id
        else {
          throw failure("Checkpoint was superseded.")
        }
        return [id]
      }
      let application = try staged(
        checkpoint, in: value, epoch: epoch, session: session,
        resolvedComparison: resolvedComparison)
      value.checkpointDigests[checkpoint.id] = checkpointDigest
      value.pending = application
      value.pendingReady = false
      state.workspaces[id] = value
      return [id]
    case .publish(let id, let epoch, let checkpointID):
      var value = try owned(id, session, client, epoch)
      if value.displayedCheckpointID == checkpointID, value.displayedEpoch == epoch { return [id] }
      guard let pending = value.pending, pending.epoch == epoch,
        pending.checkpoint.id == checkpointID
      else { throw failure("Checkpoint is missing, superseded, or belongs to an old lease.") }
      value.pendingReady = true
      state.workspaces[id] = value
      return [id]
    case .acknowledge(let id, let epoch, let references):
      var value = try owned(id, session, client, epoch)
      guard !references.isEmpty, references.count <= limits.changesPerWorkspace else {
        throw failure("Acknowledge requires bounded exact change references.")
      }
      for reference in references {
        // Another batch can already have cleared an older revision's workspace gate. Its
        // retained immutable reference remains eligible for an explicit acknowledgment.
        let change =
          publicChanges(value).first { $0.reference == reference }
          ?? state.batches.lazy.filter { $0.workspaceID == id }.flatMap(\.changes)
          .first { $0.reference == reference }
        guard let change, change.saved else {
          throw failure("Only exact saved revisions may be acknowledged.")
        }
        if change.kind != .document {
          guard
            state.batches.contains(where: {
              $0.workspaceID == id && $0.recipientSessionID == session
                && state.receipts.contains($0.id)
                && $0.changes.contains(where: { $0.reference == reference })
            })
          else {
            throw failure("Feedback must be submitted and durably received by this session first.")
          }
        }
        value.acknowledged.insert(reference)
        // Saved documents can be processed by direct file read without a batch receipt.
        // Private feedback requires this recipient's receipt for each batch being projected.
        for batch in state.batches
        where batch.workspaceID == id && batch.recipientSessionID == session
          && batch.changes.contains(where: {
            $0.reference == reference && $0.saved
              && ($0.kind == .document || state.receipts.contains(batch.id))
          })
        {
          state.batchAcknowledgments[batch.id, default: []].insert(reference)
        }
      }
      state.workspaces[id] = value
      return [id]
    case .written(let path, let revision):
      _ = try connection(session, client)
      let path = try absolutePath(path)
      guard revision.range(of: "\\A[0-9a-f]{64}\\z", options: .regularExpression) != nil else {
        throw failure("Written receipts require a SHA-256 hex digest.")
      }
      let receipt = AgentReviewWrittenReceipt(sessionID: session, path: path, revision: revision)
      if let index = state.written.firstIndex(where: { $0.sessionID == session && $0.path == path })
      {
        state.written[index] = receipt
      } else {
        guard state.written.count < limits.writtenReceipts else {
          throw failure("Written receipt queue is full.")
        }
        state.written.append(receipt)
      }
      for id in ownedWorkspaceIDs(session: session) {
        var value = try workspace(id)
        for resource in value.externalChangeIDs {
          if let change = value.changes[resource], change.path == path, change.revision == revision
          {
            value.changes.removeValue(forKey: resource)
            value.externalChangeIDs.remove(resource)
            affected.insert(id)
          }
        }
        if affected.contains(id) {
          compactAcknowledgments(&value, batches: batchesByWorkspace[id] ?? [])
          state.workspaces[id] = value
        }
      }
      return []
    case .receipt(let batchID):
      _ = try connection(session, client)
      let notAddressed = failure("No submitted batch is addressed to this session.")
      if let batch = state.batches.first(where: { $0.id == batchID }) {
        guard batch.recipientSessionID == session else { throw notAddressed }
        if state.receipts.insert(batchID).inserted { affected.insert(batch.workspaceID) }
      } else if state.submissions[batchID] != Self.receiptFence(batchID, recipient: session) {
        throw notAddressed
      }
      return []
    case .release(let id, let epoch), .close(let id, let epoch):
      var value = try owned(id, session, client, epoch)
      if case .close = operation {
        // Close abandons the checkpoint, even if it needs restaging. Check the human and
        // persistence gates on this candidate; leave the original intact on any rejection.
        value.pending = nil
        value.pendingReady = false
        if let reason = ledgerBlocker(value) { throw failure(reason.message) }
        guard state.privateDrafts[id]?.isEmpty != false else {
          throw failure("The review contains private feedback drafts.")
        }
        guard value.root == nil || value.annotations != nil else {
          throw failure("Load and reconcile saved annotations before closing this review.")
        }
        let saved = try prepareClose(id)
        guard value.isOpen == (saved != nil), saved == nil || saved?.id == id else {
          throw failure("Live and saved review presentations disagree; the review was not closed.")
        }
        if let saved { try updateClosedPresentation(&value, saved: saved) }
      }
      value.owner = nil
      value.checkpointDigests = [:]
      state.workspaces[id] = value
      reconnectGrace.removeValue(forKey: id)
      return [id]
    case .disconnect:
      if connections[session]?.clientID == client {
        connections.removeValue(forKey: session)
        affected.formUnion(connectionWorkspaceIDs(session: session))
        for id in ownedWorkspaceIDs(session: session)
        where owner(of: id)?.clientID == client {
          var value = try workspace(id)
          value.owner?.expiresAt = clock()
          state.workspaces[id] = value
          reconnectGrace.removeValue(forKey: id)
        }
      }
      return []
    case .heartbeat, .state, .receive:
      preconditionFailure("Non-durable operation reached mutation handler")
    }
  }

  private func staged(
    _ input: ReviewCheckpoint, in value: AgentReviewWorkspace, epoch: String, session: String,
    resolvedComparison: AgentReviewResolvedComparison?
  ) throws -> AgentReviewApplication {
    var checkpoint = input
    _ = try checkpoint.validatedTarget()
    if let title = checkpoint.title { try identifier(title) }
    func paths(_ values: [String]?) throws -> [String]? {
      guard let values else { return nil }
      guard values.count <= limits.attachments else { throw failure("Too many attachment paths.") }
      let result = try values.map(markdownPath)
      guard Set(result).count == result.count else { throw failure("Duplicate attachment paths.") }
      return result
    }
    checkpoint.remove = try paths(input.remove)
    checkpoint.detach = try paths(input.detach)
    checkpoint.order = try paths(input.order)
    if let inputDrafts = input.drafts {
      guard inputDrafts.count <= limits.attachments else { throw failure("Too many attachments.") }
      checkpoint.drafts = try inputDrafts.map {
        ReviewAttachment(path: try markdownPath($0.path), role: $0.role)
      }
      guard Set(checkpoint.drafts!.map(\.path)).count == inputDrafts.count else {
        throw failure("Duplicate attachments.")
      }
    }
    let remove = Set(checkpoint.remove ?? [])
    let detach = Set(checkpoint.detach ?? [])
    let adding = Set(checkpoint.drafts?.map(\.path) ?? [])
    guard remove.isDisjoint(with: detach), adding.isDisjoint(with: remove.union(detach)) else {
      throw failure("An attachment cannot be added, removed, or detached in the same checkpoint.")
    }
    let existing = Set(value.drafts.map(\.path))
    guard remove.union(detach).isSubset(of: existing) else {
      throw failure("Attachment is not in this workspace.")
    }
    var drafts = value.drafts.filter { !remove.contains($0.path) && !detach.contains($0.path) }
    for draft in checkpoint.drafts ?? [] {
      if let index = drafts.firstIndex(where: { $0.path == draft.path }) {
        drafts[index] = draft
      } else {
        drafts.append(draft)
      }
    }
    guard drafts.count <= limits.attachments, drafts.filter({ $0.role == .body }).count <= 1 else {
      throw failure("A workspace has at most one body and a bounded number of drafts.")
    }
    let order = checkpoint.order ?? []
    guard Set(order).isSubset(of: Set(drafts.map(\.path))) else {
      throw failure("Order names an unattached draft.")
    }
    drafts =
      order.compactMap { path in drafts.first { $0.path == path } }
      + drafts.filter { !order.contains($0.path) }
    if let selected = checkpoint.selected {
      checkpoint.selected = selected == "code" ? "code" : try markdownPath(selected)
      guard
        checkpoint.selected == "code"
          ? value.root != nil : drafts.contains(where: { $0.path == checkpoint.selected })
      else {
        throw failure("Selected view is not available in this workspace.")
      }
    }
    let comparison: AgentReviewResolvedComparison?
    if let requested = try comparisonToResolve(workspaceID: value.id, checkpoint: checkpoint) {
      guard let resolvedComparison, resolvedComparison.selection == requested.selection else {
        throw failure("Comparison resolution is missing or stale; stage again.")
      }
      comparison = resolvedComparison
    } else {
      comparison = nil
    }
    let application = AgentReviewApplication(
      workspaceID: value.id, ownerSessionID: session, epoch: epoch, checkpoint: checkpoint,
      baseDrafts: value.drafts, drafts: drafts, resolvedComparison: comparison)
    try validateOwnership(application)
    try validateApplication(application)
    return application
  }

  /// The caller prepares only the Git metadata this checkpoint actually needs, off the main actor.
  func comparisonToResolve(workspaceID: String, checkpoint: ReviewCheckpoint) throws
    -> ReviewComparison?
  {
    let value = try workspace(workspaceID)
    guard value.root != nil else {
      if checkpoint.comparison != nil {
        throw failure("A document workspace is not a Git checkout.")
      }
      return nil
    }
    // A repeat checkpoint under a new request ID still checks the checkpoint digest in mutate.
    return value.checkpointDigests[checkpoint.id] == nil ? checkpoint.comparison : nil
  }

  private func validateOwnership(_ application: AgentReviewApplication) throws {
    let paths = Set(application.drafts.map(\.path))
    for other in state.workspaces.values where other.id != application.workspaceID {
      guard paths.isDisjoint(with: reservedPaths(other)) else {
        throw failure("A document is attached or staged in another workspace.")
      }
    }
  }

  private func reservedPaths(_ value: AgentReviewWorkspace) -> Set<String> {
    var paths = value.isOpen ? value.drafts.map(\.path) : []
    if let pending = value.pending, pending.epoch == value.owner?.epoch,
      pending.baseDrafts == value.drafts, ownerIsActive(value), reconnectGrace[value.id] == nil
    {
      paths += pending.drafts.map(\.path)
    }
    return Set(paths)
  }

  func publicState(sessionID: String, clientID: String? = nil, workspaceID: String? = nil)
    -> ReviewControlResult
  {
    let ids = workspaceID.map { [$0] } ?? ownedWorkspaceIDs(session: sessionID).sorted()
    return (try? result(ids: ids, session: sessionID, client: clientID)) ?? ReviewControlResult()
  }

  /// Local UI inspection without unsent text. Unlike network state, this lists all workspaces.
  func inspect() -> [ReviewWorkspacePublicState] {
    workspaceIDs.sorted().compactMap { inspect($0) }
  }

  func inspect(_ workspaceID: String) -> ReviewWorkspacePublicState? {
    try? publicWorkspace(workspaceID, session: "", client: nil)
  }

  private func result(ids: [String], session: String, client: String?) throws -> ReviewControlResult
  {
    try ReviewControlResult(
      workspaces: ids.compactMap { try publicWorkspace($0, session: session, client: client) })
  }

  private func publicWorkspace(_ id: String, session: String, client: String?) throws
    -> ReviewWorkspacePublicState?
  {
    guard let value = try readWorkspace(id) else { return nil }
    let owner = value.owner
    let epoch = activeOwnerEpoch(workspaceID: id, sessionID: session, clientID: client)
    return ReviewWorkspacePublicState(
      id: value.id, title: value.title, root: value.root, epoch: epoch,
      ownerSessionID: owner?.sessionID, ownerActive: ownerIsActive(value), isOpen: value.isOpen,
      drafts: value.drafts, displayedCheckpointID: value.displayedCheckpointID,
      pendingCheckpointID: value.pending?.checkpoint.id, pendingReady: value.pendingReady,
      blockedReason: blocker(value)?.message, changes: publicChanges(value),
      resolvedComparison: value.pending?.suppliedComparison ?? value.comparison)
  }

  private func publicChanges(_ value: AgentReviewWorkspace) -> [ReviewChange] {
    var changes = Array(value.changes.values)
    var included = Set(changes.map(\.reference))
    for batch in batchesByWorkspace[value.id] ?? [] {
      for change in batch.changes where !value.acknowledged.contains(change.reference) {
        if included.insert(change.reference).inserted { changes.append(change) }
      }
    }
    return changes.map { change in
      var change = change
      change.acknowledged = value.acknowledged.contains(change.reference)
      return change
    }.sorted { ($0.id, $0.revision) < ($1.id, $1.revision) }
  }

  private func receivedBatches(session: String) throws -> [ReviewFeedbackBatch] {
    var batches: [ReviewFeedbackBatch] = []
    var bytes = 0
    for batch in undeliveredBySession[session] ?? [] {
      let size = try encoded(batch).count
      guard size <= limits.responseBytes - 1024 else {
        throw failure(
          "A retained feedback batch exceeds the delivery limit; increase the limit to receive it.")
      }
      if bytes + size > limits.responseBytes - 1024 { break }
      batches.append(batch)
      bytes += size
    }
    return batches
  }

  private func ownerIsActive(_ value: AgentReviewWorkspace) -> Bool {
    guard let owner = value.owner else { return false }
    return ownerIsActive(owner, workspaceID: value.id)
  }

  private func ownerIsActive(_ owner: AgentReviewOwner, workspaceID: String) -> Bool {
    if let grace = reconnectGrace[workspaceID], grace > clock() { return true }
    guard let current = activeConnection(owner.sessionID) else { return false }
    return current.clientID == owner.clientID && current.id == owner.connectionID
  }

  private func activeConnection(_ sessionID: String) -> Connection? {
    guard let current = connections[sessionID], current.expiresAt > clock() else { return nil }
    return current
  }

  func connectionIsActive(sessionID: String) -> Bool { activeConnection(sessionID) != nil }

  func connectionIsActive(sessionID: String, clientID: String) -> Bool {
    activeConnection(sessionID)?.clientID == clientID
  }

  private func connection(_ session: String, _ client: String) throws -> Connection {
    guard let current = activeConnection(session), current.clientID == client else {
      throw failure("A current interactive heartbeat is required.")
    }
    return current
  }

  private func containsWorkspace(_ id: String) -> Bool {
    state.workspaces[id] != nil || state.coldWorkspaces[id] != nil
  }

  /// Read-only enumerations need not turn historical rows into resident mutable state.
  private func readWorkspace(_ id: String) throws -> AgentReviewWorkspace? {
    if let value = state.workspaces[id] { return value }
    guard state.coldWorkspaces[id] != nil else { return nil }
    do {
      guard let value = try store.loadWorkspace(id: id) else {
        throw failure("Retained workspace is missing from review storage.")
      }
      failedLookups.remove(id)
      return value
    } catch {
      failedLookups.insert(id)
      persistenceError = error.localizedDescription
      throw error
    }
  }

  private func workspace(_ id: String) throws -> AgentReviewWorkspace {
    if let value = state.workspaces[id] { return value }
    guard let value = try readWorkspace(id) else { throw failure("Unknown review workspace.") }
    state.coldWorkspaces.removeValue(forKey: id)
    state.workspaces[id] = value
    return value
  }

  private func owned(_ id: String, _ session: String, _ client: String, _ epoch: String) throws
    -> AgentReviewWorkspace
  {
    let current = try connection(session, client)
    let value = try workspace(id)
    guard let owner = value.owner, owner.sessionID == session, owner.clientID == client,
      owner.connectionID == current.id, owner.epoch == epoch
    else { throw failure("Workspace ownership or epoch is stale; explicitly claim again.") }
    return value
  }

  func updateBlocker(workspaceID: String) -> ReviewUpdateBlocker? {
    (try? readWorkspace(workspaceID)).flatMap { blocker($0) }
  }

  private func blocker(_ value: AgentReviewWorkspace) -> ReviewUpdateBlocker? {
    ledgerBlocker(value) ?? presentationBlocker(value.id)
  }

  /// Only windows with a published checkpoint past the ledger gates need interaction polling.
  /// readyApplication checks these gates again immediately before preparation and commit.
  func needsPresentationCheck(_ id: String) -> Bool {
    guard let value = state.workspaces[id], value.pendingReady else { return false }
    return ledgerBlocker(value) == nil
  }

  private func ledgerBlocker(_ value: AgentReviewWorkspace) -> ReviewUpdateBlocker? {
    if let persistenceError {
      return ReviewUpdateBlocker(.failure, "Review persistence unavailable: \(persistenceError)")
    }
    if let failure = value.observationFailure { return ReviewUpdateBlocker(.failure, failure) }
    if pendingObservations[value.id] != nil {
      return ReviewUpdateBlocker(.human, "Saving private feedback.")
    }
    if !ownerIsActive(value) || reconnectGrace[value.id] != nil {
      return ReviewUpdateBlocker(
        .reconnect,
        value.owner == nil
          ? "Claim this workspace by ID to update it."
          : "Re-present the intended update from the owning session with this workspaceID to reclaim it."
      )
    }
    if let pending = value.pending, pending.epoch != value.owner?.epoch {
      return ReviewUpdateBlocker(.restage, "Checkpoint belongs to an old lease; stage again.")
    }
    if let pending = value.pending, pending.baseDrafts != value.drafts {
      return ReviewUpdateBlocker(
        .restage, "Workspace attachments changed after staging; stage again.")
    }
    let changes = publicChanges(value).filter { !$0.acknowledged }
    if changes.contains(where: { !$0.saved }) {
      return ReviewUpdateBlocker(.human, "Wait for the reviewer to resolve unsaved edits here.")
    }
    if changes.contains(where: { !$0.submitted && $0.kind != .document }) {
      return ReviewUpdateBlocker(.human, "Waiting on private feedback. Leave it with the reviewer.")
    }
    if changes.contains(where: { $0.kind == .document && !$0.submitted }) {
      return ReviewUpdateBlocker(
        .human,
        "Read and process the saved document edits before acknowledging their exact revisions.")
    }
    if !changes.isEmpty {
      return ReviewUpdateBlocker(
        .human,
        "The recipient must process the submitted feedback before acknowledging its exact revisions."
      )
    }
    return nil
  }

  /// Local coordinator inspection; this does not expose private content over IPC.
  func pendingApplication(workspaceID: String) -> AgentReviewApplication? {
    state.workspaces[workspaceID]?.pending
  }

  /// Rechecks volatile ownership and human gates. No open/focus side effects occur here.
  func readyApplication(workspaceID: String) throws -> AgentReviewApplication? {
    let value = try workspace(workspaceID)
    guard value.pendingReady, let application = value.pending, blocker(value) == nil else {
      return nil
    }
    try validateOwnership(application)
    try validateApplication(application)
    return application
  }

  /// Persist before the coordinator's non-failing presentation step, in the same MainActor turn.
  /// If validation or persistence fails, do not apply. Repeated calls cannot reopen/refocus a review.
  @discardableResult
  func markApplied(
    _ application: AgentReviewApplication, retainingSelection: Bool = false,
    initialComparison: AgentReviewResolvedComparison? = nil
  ) throws -> Bool {
    var value = try workspace(application.workspaceID)
    if value.displayedCheckpointID == application.checkpoint.id,
      value.displayedEpoch == application.epoch
    {
      return false
    }
    guard try readyApplication(workspaceID: value.id) == application else {
      throw failure("Checkpoint is no longer ready to apply.")
    }
    value.drafts = application.drafts
    value.title = application.checkpoint.title ?? value.title
    var presentation = value.presentation ?? AgentReviewPresentation()
    if let target = try application.checkpoint.validatedTarget() {
      presentation.targetChange = AgentReviewTargetChange(target: target)
    }
    if let resolved = application.suppliedComparison {
      // Pi's comparison replaces the displayed one only while the human follows Pi.
      var preference = value.preferredComparison
      value.agentComparison = resolved
      if let base = ReviewComparisonPreference.namedBase(of: resolved.selection) {
        preference.base = ReviewBaseChoice(ref: base, source: .pi)
      }
      if preference.view == .pi {
        value.comparison = resolved
        value.comparisonPinned = true
        presentation.usesLegacyComparisonMetadata = nil
        preference.agentUnseen = false
      } else {
        preference.agentUnseen = true
      }
      value.comparisonPreference = preference
    } else if let request = comparisonToPrepare(application) {
      guard let initialComparison, initialComparison.selection == request.selection else {
        throw failure("Initial comparison preparation is missing or stale.")
      }
      // The first comparison-less checkpoint opened the checkout. Its ordinary GUI fallback
      // follows HEAD, not stage-time pins, and will follow Pi's first actual comparison.
      value.comparisonPreference = ReviewComparisonPreference()
      value.comparison = initialComparison
      value.comparisonPinned = false
    }
    presentation.revision = UUID().uuidString
    presentation.resourceIDs = Dictionary(
      uniqueKeysWithValues: value.drafts.map {
        ($0.path, presentation.resourceIDs[$0.path] ?? UUID().uuidString)
      })
    let selected =
      retainingSelection
      ? presentation.selectedDraftPath
      : application.checkpoint.selected ?? (value.root == nil ? value.drafts.first?.path : nil)
    presentation.selectedDraftPath = selected.flatMap { path in
      value.drafts.contains { $0.path == path } ? path : nil
    }
    value.presentation = presentation
    value.presentationVersion = 1
    value.displayedCheckpointID = application.checkpoint.id
    value.displayedSessionID = application.ownerSessionID
    value.displayedEpoch = application.epoch
    value.pending = nil
    value.pendingReady = false
    value.isOpen = true
    try commitWorkspace(value)
    return true
  }

  /// The ledger owns committed composition. Session rows contribute layout only at a matching
  /// revision. Legacy rows have no ordering evidence: prefer their session once (including closes
  /// and removals), then persist the migration. Never promote modern claim-only/pending rows.
  func restorePresentations(
    _ saved: [ReviewWorkspaceSession],
    hasLegacyComparisonMetadata: (String) -> Bool = { _ in false }
  ) throws -> [ReviewWorkspaceSession] {
    try requirePersistence()
    let sessions = Dictionary(saved.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    for id in Set(sessions.keys).union(state.workspaces.keys).sorted() {
      guard !isRetired(workspaceID: id) else { continue }
      let value = state.workspaces[id]
      guard state.coldWorkspaces[id] == nil, value?.presentationVersion == nil else { continue }
      if let session = sessions[id] {
        try observePresentation(
          session,
          usingLegacyComparisonMetadata: session.root.map(hasLegacyComparisonMetadata) ?? false)
      } else if let value, value.isOpen || value.displayedCheckpointID != nil {
        try observeWorkspace(
          workspaceID: id, drafts: value.drafts, isOpen: value.isOpen,
          root: value.root, title: value.title)
      }
    }
    return workspaceIDs.sorted().compactMap { id in
      guard var result = presentation(workspaceID: id) else { return nil }
      if let saved = sessions[id] {
        if result.frame == nil { result.frame = saved.frame }
        if saved.presentationRevision == result.presentationRevision {
          result.frame = saved.frame ?? result.frame
          result.selectedDraftPath = saved.selectedDraftPath.flatMap { path in
            result.drafts.contains { $0.path == path } ? path : nil
          }
        }
      }
      return result
    }
  }

  func presentation(workspaceID: String) -> ReviewWorkspaceSession? {
    state.workspaces[workspaceID]?.presentationSession
      ?? state.coldWorkspaces[workspaceID]?.presentation
  }

  func committedTargetChange(workspaceID: String) -> AgentReviewTargetChange? {
    (try? readWorkspace(workspaceID))?.presentation?.targetChange
  }

  func committedComparison(workspaceID: String) -> RepositoryReviewComparisonState? {
    guard let value = try? readWorkspace(workspaceID),
      value.presentation?.usesLegacyComparisonMetadata != true, let comparison = value.comparison
    else {
      return nil
    }
    return RepositoryReviewComparisonState(
      selection: comparison.selection,
      endpoints: value.comparisonPinned == false ? nil : comparison.endpoints,
      preference: value.preferredComparison, agentComparison: value.latestAgentComparison)
  }

  /// Whether a ready checkpoint's comparison would replace the displayed one.
  func followsAgentComparison(workspaceID: String) -> Bool {
    ((try? readWorkspace(workspaceID))?.preferredComparison.view ?? .pi) == .pi
  }

  /// A comparison-less checkpoint retains an existing view without Git reads. For a first
  /// presentation prepare the default without pins, with the same failure gates as a Pi view.
  func comparisonToPrepare(_ application: AgentReviewApplication) -> AgentReviewDisplayComparison? {
    guard let value = state.workspaces[application.workspaceID], value.root != nil else {
      return nil
    }
    if let supplied = application.suppliedComparison {
      guard followsAgentComparison(workspaceID: value.id) else { return nil }
      let base =
        ReviewComparisonPreference.namedBase(of: supplied.selection)
        ?? value.preferredComparison.base?.ref
      return AgentReviewDisplayComparison(
        selection: supplied.selection, endpoints: supplied.endpoints, base: base)
    }
    guard value.comparison == nil, value.presentation?.usesLegacyComparisonMetadata != true else {
      return nil
    }
    return AgentReviewDisplayComparison(selection: GitReviewSelection(), endpoints: nil, base: nil)
  }

  func comparisonPreference(workspaceID: String) -> ReviewComparisonPreference? {
    (try? readWorkspace(workspaceID))?.comparisonPreference
  }

  /// A GUI comparison commits before installation, just like an agent checkpoint. A failed write
  /// keeps the displayed comparison and its cache; it never falls back to older metadata on restart.
  func commitComparison(
    workspaceID: String, comparison: AgentReviewResolvedComparison, pinned: Bool,
    preference: ReviewComparisonPreference? = nil
  ) throws {
    try requirePersistence()
    var value = try workspace(workspaceID)
    guard value.root != nil else { throw failure("A document workspace is not a Git checkout.") }
    guard
      value.comparison != comparison || value.comparisonPinned != pinned
        || value.presentation?.usesLegacyComparisonMetadata == true
        || (preference != nil && value.comparisonPreference != preference)
    else { return }
    value.agentComparison = value.latestAgentComparison
    value.presentation?.usesLegacyComparisonMetadata = nil
    value.comparison = comparison
    value.comparisonPinned = pinned
    if let preference { value.comparisonPreference = preference }
    value.presentation?.revision = UUID().uuidString
    try commitWorkspace(value)
  }

  /// A close can still be refused before destroying its window. Unlike an already observed human
  /// edit, a failed close must not remain as an in-memory intent that a later retry could persist.
  func closePresentations(_ saved: [ReviewWorkspaceSession]) throws {
    guard !saved.isEmpty else { return }
    try requirePersistence()
    var affected = Set(saved.map(\.id))
    let previous = state
    do {
      for session in saved {
        var value = try workspace(session.id)
        try updateClosedPresentation(&value, saved: session)
        state.workspaces[session.id] = value
      }
      affected.formUnion(try persist())
    } catch {
      state = previous
      throw error
    }
    didChange(affected)
  }

  private func updateClosedPresentation(
    _ value: inout AgentReviewWorkspace, saved: ReviewWorkspaceSession
  ) throws {
    try updatePresentation(
      &value,
      drafts: saved.drafts.map {
        ReviewAttachment(path: $0.path, role: $0.role, unavailableReason: $0.unavailableReason)
      }, isOpen: false, title: saved.title, saved: saved)
  }

  /// Only live GUI observations or the one-time legacy migration call this API, never claim.
  /// A pending checkpoint based on a different attachment list is blocked until explicitly restaged.
  func observePresentation(
    _ saved: ReviewWorkspaceSession, usingLegacyComparisonMetadata: Bool = false
  ) throws {
    try observeWorkspace(
      workspaceID: saved.id,
      drafts: saved.drafts.map {
        ReviewAttachment(path: $0.path, role: $0.role, unavailableReason: $0.unavailableReason)
      }, isOpen: saved.isOpen, root: saved.root, title: saved.title, presentation: saved,
      usingLegacyComparisonMetadata: usingLegacyComparisonMetadata)
  }

  func observeWorkspace(
    workspaceID: String, drafts: [ReviewAttachment], isOpen: Bool,
    comparison: AgentReviewResolvedComparison? = nil, root: String? = nil, title: String? = nil,
    reopeningRetiredReview: Bool = false, presentation saved: ReviewWorkspaceSession? = nil,
    usingLegacyComparisonMetadata: Bool = false
  ) throws {
    let isNew = !containsWorkspace(workspaceID)
    if isNew {
      try requirePersistence()
      guard reopeningRetiredReview || !isRetired(workspaceID: workspaceID) else {
        throw failure("Retired review history cannot be restored from stale session metadata.")
      }
      try identifier(workspaceID)
      var created = AgentReviewWorkspace(
        id: workspaceID, title: title ?? "Document review", root: root)
      if isRetired(workspaceID: workspaceID) { created.annotations = [] }
      state.workspaces[workspaceID] = created
    }
    try humanMutation(workspaceID, forcePersistence: isNew) { value in
      try updatePresentation(
        &value, drafts: drafts, isOpen: isOpen, comparison: comparison, title: title,
        saved: saved, usingLegacyComparisonMetadata: usingLegacyComparisonMetadata)
    }
  }

  private func updatePresentation(
    _ value: inout AgentReviewWorkspace, drafts: [ReviewAttachment], isOpen: Bool,
    comparison: AgentReviewResolvedComparison? = nil, title: String?,
    saved: ReviewWorkspaceSession?, usingLegacyComparisonMetadata: Bool = false
  ) throws {
    guard drafts.count <= limits.attachments, drafts.filter({ $0.role == .body }).count <= 1
    else {
      throw failure("Invalid live workspace attachments.")
    }
    let drafts = try drafts.map { draft in
      var draft = draft
      draft.path = try markdownPath(draft.path)
      return draft
    }
    guard Set(drafts.map(\.path)).count == drafts.count else {
      throw failure("Duplicate live attachments.")
    }
    if comparison != nil && value.root == nil {
      throw failure("A document workspace is not a Git checkout.")
    }
    var presentation = value.presentation ?? AgentReviewPresentation()
    if usingLegacyComparisonMetadata { presentation.usesLegacyComparisonMetadata = true }
    if value.drafts != drafts || value.isOpen != isOpen
      || value.comparison != (comparison ?? value.comparison)
      || value.title != (title ?? value.title)
      || (saved != nil
        && (presentation.selectedDraftPath != saved?.selectedDraftPath
          || presentation.frame != saved?.frame))
    {
      presentation.revision = UUID().uuidString
    }
    presentation.resourceIDs = Dictionary(
      uniqueKeysWithValues: drafts.map { draft in
        let resourceID =
          saved?.drafts.first { $0.path == draft.path }?.resourceID
          ?? presentation.resourceIDs[draft.path]
          ?? value.changes.values.first {
            $0.kind == .document && $0.path == draft.path
              && !value.externalChangeIDs.contains($0.id)
          }?.id
          ?? UUID().uuidString
        return (draft.path, resourceID)
      })
    if let saved {
      presentation.selectedDraftPath = saved.selectedDraftPath
      presentation.frame = saved.frame
    }
    if let path = presentation.selectedDraftPath, !drafts.contains(where: { $0.path == path }) {
      presentation.selectedDraftPath = nil
    }
    value.drafts = drafts
    value.title = title ?? value.title
    value.isOpen = isOpen
    value.comparison = comparison ?? value.comparison
    if comparison != nil { value.comparisonPinned = true }
    value.presentation = presentation
    value.presentationVersion = 1
  }

  /// Viewer-originated edits use a resource ID independent of path and a revision supplied by the editor.
  /// Only metadata is retained; editor text is neither accepted nor exposed over IPC.
  func observeDocument(
    workspaceID: String, resourceID: String, path: String, revision: String, saved: Bool
  ) throws {
    try humanMutation(workspaceID) { value in
      try identifier(resourceID)
      try identifier(revision)
      let path = try markdownPath(path)
      let change = ReviewChange(
        id: resourceID, revision: revision, kind: .document, path: path, saved: saved)
      guard value.changes[resourceID] == nil || value.changes[resourceID]?.kind == .document else {
        throw failure("A Markdown resource cannot replace private feedback metadata.")
      }
      try self.reserveChange(resourceID, in: value)
      if value.changes[resourceID]?.reference != change.reference
        || value.changes[resourceID]?.saved != saved
      {
        value.acknowledged.remove(change.reference)
      }
      value.changes[resourceID] = change
      value.externalChangeIDs.remove(resourceID)
      if saved { value.savedDocumentChanges[resourceID] = change }
    }
  }

  /// Discard restores the last viewer-saved revision's gate, rather than acknowledging that revision.
  func discardDocumentBuffer(workspaceID: String, resourceID: String) throws {
    try humanMutation(workspaceID) { value in
      guard value.changes[resourceID]?.kind == .document,
        value.changes[resourceID]?.saved == false
      else { return }
      value.changes[resourceID] = value.savedDocumentChanges[resourceID]
    }
  }

  /// An unknown filesystem write is separate from the human editor resource, even at the same path.
  func observeExternalFileChange(workspaceID: String, path: String, revision: String) throws {
    try humanMutation(workspaceID, updatesWritten: true) { value in
      let path = try absolutePath(path)
      try identifier(revision)
      let id =
        value.externalChangeIDs.first { value.changes[$0]?.path == path }
        ?? "external-" + UUID().uuidString
      if self.state.written.contains(where: {
        $0.path == path && $0.revision == revision && $0.sessionID == value.owner?.sessionID
      }) {
        return
      }
      self.state.written.removeAll { $0.path == path && $0.sessionID == value.owner?.sessionID }
      try self.reserveChange(id, in: value)
      let change = ReviewChange(
        id: id, revision: revision, kind: .document, path: path, saved: true)
      if value.changes[id]?.reference != change.reference {
        value.acknowledged.remove(change.reference)
      }
      value.changes[id] = change
      value.externalChangeIDs.insert(id)
    }
  }

  /// Non-document text is stored privately until submitFeedback; IPC exposes only change metadata.
  func observeFeedbackDraft(
    workspaceID: String, resourceID: String, revision: String, kind: ReviewChange.Kind = .feedback,
    path: String? = nil, text: String, deferPersistence: Bool = false
  ) throws {
    try humanMutation(workspaceID, updatesPrivateBytes: true, deferPersistence: deferPersistence) {
      value in
      guard kind != .document else {
        throw failure("Use observeDocument for Markdown edit metadata.")
      }
      try identifier(resourceID)
      try identifier(revision)
      guard value.annotations?.contains(where: { $0.resourceID == resourceID }) != true else {
        throw failure("Use structured annotation editing for this resource.")
      }
      guard text.utf8.count <= limits.feedbackBytes else {
        throw failure(
          "Private feedback capacity exceeded; reconcile human drafts before applying updates.")
      }
      if let path { try identifier(path) }
      try self.reserveChange(resourceID, in: value)
      guard value.changes[resourceID]?.kind != .document else {
        throw self.failure("A feedback resource cannot replace Markdown edit metadata.")
      }
      let change = ReviewChange(
        id: resourceID, revision: revision, kind: kind, path: path, saved: true)
      let digest = Self.digest(Data(text.utf8))
      if value.changes[resourceID]?.reference != change.reference {
        value.acknowledged.remove(change.reference)
      } else if let priorDigest = value.draftDigests[resourceID], priorDigest != digest {
        throw self.failure("A changed feedback draft requires a new revision.")
      } else if value.changes[resourceID]?.submitted == true {
        return
      }
      value.draftDigests[resourceID] = digest
      value.changes[resourceID] = change
      self.state.privateDrafts[workspaceID, default: [:]][resourceID] = text
    }
  }

  /// Import once. Missing/stale copies never express deletion; unmatched ledger text stays recoverable.
  func loadAnnotations(workspaceID: String, legacy: [ReviewNote]?) throws -> [ReviewNote] {
    if let notes = try workspace(workspaceID).annotations { return notes }
    guard let legacy else {
      throw failure(
        "Cannot load legacy annotation metadata. Saved ledger drafts are retained; repair the metadata and retry."
      )
    }
    try humanMutation(workspaceID, updatesPrivateBytes: true) { value in
      var imported: [ReviewNote] = []
      for original in legacy {
        var note = original
        let change = try note.change()
        if let retained = state.privateDrafts[workspaceID]?[note.resourceID] {
          if value.changes[note.resourceID]?.reference == change.reference
            && (equalUTF8(retained, note.feedbackText)
              || equalUTF8(retained, note.legacyFeedbackText))
          {
            state.privateDrafts[workspaceID]?.removeValue(forKey: note.resourceID)
          } else {
            // A submitted metadata version is already retained in immutable history. Otherwise
            // preserve both disagreeing drafts under distinct IDs rather than guessing which won.
            if (batchesByWorkspace[workspaceID] ?? []).contains(where: {
              $0.changes.contains(where: { $0.reference == change.reference })
            }) {
              continue
            }
            note.id = "recovered-metadata-" + change.revision
          }
        }
        imported.append(note)
      }
      for change in try validatedAnnotationChanges(imported) {
        try recordAnnotation(change, in: &value, restoring: true)
      }
      value.annotations = imported
    }
    return try workspace(workspaceID).annotations ?? []
  }

  /// Record the live inventory, including the final Send/retry check. An identical observation
  /// still goes through humanMutation so a previous failed disk write can be retried.
  func setAnnotations(workspaceID: String, notes: [ReviewNote]) throws {
    try humanMutation(workspaceID, updatesPrivateBytes: true) { value in
      guard let previous = value.annotations else {
        throw failure("Load annotation storage before editing.")
      }
      let changes = try validatedAnnotationChanges(notes)
      let active = Set(changes.map(\.id))
      for note in previous where !active.contains(note.resourceID) {
        if value.changes[note.resourceID]?.submitted == false {
          value.changes.removeValue(forKey: note.resourceID)
          value.draftDigests.removeValue(forKey: note.resourceID)
        }
      }
      for change in changes { try recordAnnotation(change, in: &value) }
      value.annotations = notes
    }
  }

  private func validatedAnnotationChanges(_ notes: [ReviewNote]) throws -> [ReviewChange] {
    guard notes.count <= limits.changesPerWorkspace, Set(notes.map(\.id)).count == notes.count
    else {
      throw failure("Annotations require unique IDs and a bounded inventory.")
    }
    return try notes.compactMap { note in
      try identifier(note.id)
      return try note.validatedChange(maximumBytes: limits.feedbackBytes)
    }
  }

  private func recordAnnotation(
    _ change: ReviewChange, in value: inout AgentReviewWorkspace, restoring: Bool = false
  ) throws {
    var change = change
    guard value.changes[change.id] == nil || value.changes[change.id]?.kind == .annotation else {
      throw failure("An annotation cannot replace another kind of resource.")
    }
    try reserveChange(change.id, in: value)
    if let current = value.changes[change.id], current.reference == change.reference {
      change.submitted = current.submitted
    } else if restoring
      && (batchesByWorkspace[value.id] ?? []).contains(where: {
        $0.changes.contains(where: { $0.reference == change.reference })
      })
    {
      change.submitted = true
    } else {
      value.acknowledged.remove(change.reference)
    }
    value.changes[change.id] = change
    value.draftDigests.removeValue(forKey: change.id)
  }

  private func privateFeedbackBytes(in value: AgentReviewWorkspace, drafts: [String: String]?)
    -> Int
  {
    let textBytes = drafts?.values.reduce(0) { $0 + $1.utf8.count } ?? 0
    return (value.annotations ?? []).reduce(into: textBytes) { total, note in
      if !note.isEmpty, value.changes[note.resourceID]?.submitted != true {
        total += note.feedbackText.utf8.count
      }
    }
  }

  func recoveredAnnotations(workspaceID: String) -> [RecoveredReviewAnnotation] {
    ((try? readWorkspace(workspaceID))?.changes.values.map { $0 } ?? []).compactMap { change in
      guard change.kind == .annotation, !change.submitted,
        let text = state.privateDrafts[workspaceID]?[change.id]
      else { return nil }
      return RecoveredReviewAnnotation(change: change, text: text)
    }.sorted { $0.change.id < $1.change.id }
  }

  func privateFeedbackDraft(workspaceID: String, resourceID: String) -> String? {
    if let value = try? readWorkspace(workspaceID), value.changes[resourceID]?.submitted == false,
      let note = value.annotations?.first(where: {
        $0.resourceID == resourceID
      }),
      !note.isEmpty
    {
      return note.feedbackText
    }
    return state.privateDrafts[workspaceID]?[resourceID]
  }

  func discardFeedbackDraft(workspaceID: String, resourceID: String, deferPersistence: Bool = false)
    throws
  {
    try humanMutation(workspaceID, updatesPrivateBytes: true, deferPersistence: deferPersistence) {
      value in
      guard value.annotations?.contains(where: { $0.resourceID == resourceID }) != true else {
        throw failure("Remove annotations through their editor.")
      }
      guard value.changes[resourceID]?.kind != .document,
        value.changes[resourceID]?.submitted == false
      else { return }
      value.changes.removeValue(forKey: resourceID)
      value.draftDigests.removeValue(forKey: resourceID)
      self.state.privateDrafts[workspaceID]?.removeValue(forKey: resourceID)
    }
  }

  func submittedBatches(workspaceID: String) -> [ReviewFeedbackBatch] {
    (batchesByWorkspace[workspaceID] ?? []).map { batch in
      var batch = batch
      batch.delivered = state.receipts.contains(batch.id)
      return batch
    }
  }

  /// Viewer-only history in submission order. Batches keep their original content and recipient;
  /// receipt and exact processing evidence are separate from the current workspace revision gate.
  func submittedFeedback(workspaceID: String) -> [ReviewSubmittedFeedback] {
    submittedBatches(workspaceID: workspaceID).map { batch in
      ReviewSubmittedFeedback(
        batch: batch, acknowledged: state.batchAcknowledgments[batch.id] ?? [])
    }
  }

  /// The latest explicit submission of this exact revision owns its lifecycle, so a forward or
  /// resend starts at submitted without erasing older batches' history. Unsubmitted saved document
  /// acknowledgments use the workspace's positive evidence; unknown/private revisions are drafts.
  func feedbackPhase(workspaceID: String, reference: ReviewChangeReference) -> ReviewFeedbackPhase {
    if let batch = (batchesByWorkspace[workspaceID] ?? []).last(where: {
      $0.changes.contains { $0.reference == reference }
    }) {
      if state.batchAcknowledgments[batch.id]?.contains(reference) == true { return .acknowledged }
      return state.receipts.contains(batch.id) ? .received : .submitted
    }
    return (try? readWorkspace(workspaceID))?.acknowledged.contains(reference) == true
      ? .acknowledged : .draft
  }

  func feedbackRecipient(workspaceID: String) -> String? {
    state.workspaces[workspaceID]?.displayedSessionID ?? state.coldWorkspaces[workspaceID]?
      .displayedSessionID
      ?? ownerSessionID(workspaceID: workspaceID)
  }

  /// Human UI only. The caller supplies reviewed text with exact anchors and explicit resource revisions.
  /// expectedRecipient prevents a stale submit button from silently targeting a different session.
  /// allowCurrentOwner is an explicit human opt-in; it also requires a healthy, reclaimed owner.
  @discardableResult
  func submitFeedback(
    workspaceID: String, expectedRecipient: String, changes: [ReviewChangeReference], text: String,
    submissionID: String = UUID().uuidString, allowCurrentOwner: Bool = false
  ) throws -> ReviewFeedbackBatch {
    try requirePersistence()
    try identifier(submissionID)
    let submissionKey = Self.digest(try encoded([workspaceID, submissionID]))
    struct Submission: Encodable {
      let recipient: String
      let changes: [ReviewChangeReference]
      let text: String
      let allowCurrentOwner: Bool?
    }
    let digest = Self.digest(
      try encoded(
        Submission(
          recipient: expectedRecipient, changes: changes, text: text,
          allowCurrentOwner: allowCurrentOwner ? true : nil)))
    if let previous = state.submissions[submissionKey] {
      guard previous == digest, let batch = state.batches.first(where: { $0.id == submissionKey })
      else {
        throw failure("Submission ID was reused with different feedback.")
      }
      return batch
    }
    var value = try workspace(workspaceID)
    if allowCurrentOwner {
      try requireHealthyRecipient(value, expectedRecipient)
    } else if feedbackRecipient(workspaceID: workspaceID) != expectedRecipient {
      throw failure("Feedback recipient changed; confirm the displayed session before submitting.")
    }
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      text.utf8.count <= limits.feedbackBytes, !changes.isEmpty,
      changes.count <= limits.changesPerWorkspace, Set(changes).count == changes.count
    else { throw failure("Submit bounded feedback text and exact saved change references.") }
    guard state.batches.count < limits.batches else {
      throw failure("Feedback outbox is full; no submitted feedback was discarded.")
    }
    let oldBytes = privateFeedbackBytes(in: value, drafts: state.privateDrafts[workspaceID])
    var submitted: [ReviewChange] = []
    for reference in changes {
      guard var change = value.changes[reference.id], change.reference == reference, change.saved
      else {
        throw failure("Unsaved or superseded changes cannot be submitted.")
      }
      change.submitted = true
      change.acknowledged = false
      value.acknowledged.remove(reference)
      value.changes[reference.id] = change
      submitted.append(change)
    }
    let batch = ReviewFeedbackBatch(
      id: submissionKey, workspaceID: workspaceID, recipientSessionID: expectedRecipient,
      checkpointID: value.displayedCheckpointID,
      createdAt: ISO8601DateFormatter().string(from: clock()), changes: submitted, text: text,
      delivered: false)
    guard try encoded(batch).count <= limits.responseBytes - 1024 else {
      throw failure("Feedback batch exceeds the delivery limit.")
    }
    let previous = state
    state.workspaces[workspaceID] = value
    state.batches.append(batch)
    state.submissions[submissionKey] = digest
    for reference in changes { state.privateDrafts[workspaceID]?.removeValue(forKey: reference.id) }
    let alsoSaved: Set<String>
    do { alsoSaved = try persist() } catch {
      state = previous
      throw error
    }
    privateBytes +=
      privateFeedbackBytes(in: value, drafts: state.privateDrafts[workspaceID]) - oldBytes
    batchesByWorkspace[workspaceID, default: []].append(batch)
    undeliveredBySession[batch.recipientSessionID, default: []].append(batch)
    didChange(alsoSaved.union([workspaceID]))
    return batch
  }

  /// Explicit human forwarding only: copy the original anchors, not the current resource revisions.
  /// No existing batch or recipient changes, and acknowledgment never applies to a newer revision.
  @discardableResult
  func forwardFeedback(
    workspaceID: String, batchID: String, expectedRecipient: String,
    submissionID: String = UUID().uuidString
  ) throws -> ReviewFeedbackBatch {
    try requirePersistence()
    try identifier(submissionID)
    var value = try workspace(workspaceID)
    guard let original = state.batches.first(where: { $0.id == batchID }),
      original.workspaceID == workspaceID,
      !original.changes.isEmpty, original.changes.allSatisfy(\.saved),
      Set(original.changes.map(\.reference)).count == original.changes.count
    else { throw failure("Submitted batch does not belong to this workspace.") }
    let key = Self.digest(try encoded([workspaceID, submissionID]))
    let digest = Self.digest(try encoded(["forward", batchID, expectedRecipient]))
    if let previous = state.submissions[key] {
      guard previous == digest, let batch = state.batches.first(where: { $0.id == key }) else {
        throw failure("Submission ID was reused with different feedback.")
      }
      return batch
    }
    try requireHealthyRecipient(value, expectedRecipient)
    guard state.batches.count < limits.batches else {
      throw failure("Feedback outbox is full; no submitted feedback was discarded.")
    }
    let batch = ReviewFeedbackBatch(
      id: key, workspaceID: workspaceID, recipientSessionID: expectedRecipient,
      checkpointID: original.checkpointID,
      createdAt: ISO8601DateFormatter().string(from: clock()), changes: original.changes,
      text: original.text, delivered: false)
    guard try encoded(batch).count <= limits.responseBytes - 1024 else {
      throw failure("Feedback batch exceeds the delivery limit.")
    }
    let previous = state
    for change in original.changes { value.acknowledged.remove(change.reference) }
    state.workspaces[workspaceID] = value
    state.batches.append(batch)
    state.submissions[key] = digest
    let alsoSaved: Set<String>
    do { alsoSaved = try persist() } catch {
      state = previous
      throw error
    }
    batchesByWorkspace[workspaceID, default: []].append(batch)
    undeliveredBySession[batch.recipientSessionID, default: []].append(batch)
    didChange(alsoSaved.union([workspaceID]))
    return batch
  }

  private func requireHealthyRecipient(_ value: AgentReviewWorkspace, _ recipient: String) throws {
    guard value.owner?.sessionID == recipient, ownerIsActive(value), reconnectGrace[value.id] == nil
    else {
      throw failure(
        "Current agent changed or disconnected; confirm a healthy owner before sending.")
    }
  }

  /// Rename live metadata only. Already submitted text, paths, revisions and recipients are immutable.
  func renameResourcePaths(from oldPath: String, to newPath: String) throws {
    try requirePersistence()
    let oldPath = try absolutePath(oldPath)
    let newPath = try absolutePath(newPath)
    guard oldPath != newPath else { return }
    let owners = state.workspaces.values.filter {
      $0.drafts.contains { $0.path == oldPath }
        || $0.pending?.drafts.contains { $0.path == oldPath } == true
    }
    if !owners.isEmpty
      || state.coldWorkspaces.values.contains(where: { $0.draftPaths.contains(oldPath) })
    {
      _ = try markdownPath(newPath)
    }
    if owners.contains(where: { reservedPaths($0).contains(oldPath) }),
      state.workspaces.values.contains(where: { value in
        !owners.contains(where: { $0.id == value.id }) && reservedPaths(value).contains(newPath)
      })
    {
      throw failure("Rename collides with another workspace's attachment.")
    }
    let previous = state
    var candidate = state
    var affected: Set<String> = []
    // Stream historical rows: a closed review can retain a renamed change even without a draft.
    for id in workspaceIDs {
      guard let original = try readWorkspace(id) else { continue }
      var value = original
      func renamed(_ path: String) -> String { path == oldPath ? newPath : path }
      func attachments(_ values: [ReviewAttachment]) -> [ReviewAttachment] {
        values.map {
          var value = $0
          value.path = renamed(value.path)
          return value
        }
      }
      let paths = Set(value.drafts.map(\.path) + (value.pending?.drafts.map(\.path) ?? []))
      if paths.contains(oldPath) && paths.contains(newPath) {
        throw failure("Rename collides with an existing attachment.")
      }
      value.drafts = attachments(value.drafts)
      if let resourceID = value.presentation?.resourceIDs.removeValue(forKey: oldPath) {
        value.presentation?.resourceIDs[newPath] = resourceID
        value.presentation?.revision = UUID().uuidString
      }
      if value.presentation?.selectedDraftPath == oldPath {
        value.presentation?.selectedDraftPath = newPath
      }
      if var pending = value.pending {
        pending.baseDrafts = attachments(pending.baseDrafts)
        pending.drafts = attachments(pending.drafts)
        pending.checkpoint.drafts = pending.checkpoint.drafts.map(attachments)
        pending.checkpoint.remove = pending.checkpoint.remove?.map(renamed)
        pending.checkpoint.detach = pending.checkpoint.detach?.map(renamed)
        pending.checkpoint.order = pending.checkpoint.order?.map(renamed)
        pending.checkpoint.selected = pending.checkpoint.selected.map(renamed)
        value.pending = pending
      }
      var oldResourcePath = oldPath
      var newResourcePath = newPath
      if let root = value.root, oldPath.hasPrefix(root + "/") {
        oldResourcePath = String(oldPath.dropFirst(root.count + 1))
        if newPath.hasPrefix(root + "/") {
          newResourcePath = String(newPath.dropFirst(root.count + 1))
        }
      }
      for resource in value.changes.keys {
        if value.changes[resource]?.path == oldPath {
          value.changes[resource]?.path = newPath
        } else if value.changes[resource]?.path == oldResourcePath {
          value.changes[resource]?.path = newResourcePath
        }
      }
      for resource in value.savedDocumentChanges.keys {
        if value.savedDocumentChanges[resource]?.path == oldPath {
          value.savedDocumentChanges[resource]?.path = newPath
        }
      }
      if value != original {
        candidate.coldWorkspaces.removeValue(forKey: id)
        candidate.workspaces[id] = value
        affected.insert(id)
      }
    }
    candidate.written.removeAll { $0.path == oldPath || $0.path == newPath }
    state = candidate
    do { affected.formUnion(try persist()) } catch {
      state = previous
      throw error
    }
    didChange(affected)
  }

  /// Durable negative authority for session restoration. A fresh explicit checkout claim/open may
  /// create a new review at the same identity; old request/submission fences remain permanent.
  func isRetired(workspaceID: String) -> Bool {
    !containsWorkspace(workspaceID)
      && state.requests[AgentReviewRetirement.workspaceKey(workspaceID)]?.isRetirementTombstone
        == true
  }

  func retirementCandidates() -> [AgentReviewRetirementCandidate] {
    guard persistenceError == nil else { return [] }
    do {
      return try workspaceIDs.compactMap { id in
        guard let value = try readWorkspace(id), retirementReason(value) == nil else { return nil }
        return AgentReviewRetirementCandidate(
          workspaceID: id, title: value.title,
          completedBatchCount: batchesByWorkspace[id]?.count ?? 0,
          revision: retirementRevision)
      }.sorted { ($0.title, $0.workspaceID) < ($1.title, $1.workspaceID) }
    } catch { return [] }
  }

  private func retirementReason(_ value: AgentReviewWorkspace) -> String? {
    if persistenceError != nil { return "Review persistence is unavailable." }
    if pendingObservations[value.id] != nil { return "Private feedback has not finished saving." }
    if value.isOpen { return "Close the review before retiring it." }
    if ownerIsActive(value) { return "The review still has an active owner lease." }
    if value.pending != nil || value.pendingReady { return "A checkpoint is still pending." }
    if let reason = value.observationFailure { return reason }
    if !(state.privateDrafts[value.id] ?? [:]).isEmpty {
      return "The review contains private feedback drafts."
    }
    if value.root != nil && value.annotations == nil {
      return "Legacy annotations must be loaded and reconciled before retirement."
    }
    if (value.annotations ?? []).contains(where: {
      !$0.isEmpty && value.changes[$0.resourceID]?.submitted != true
    }) {
      return "The review still contains nonempty annotation drafts."
    }
    if (Array(value.changes.values) + Array(value.savedDocumentChanges.values)).contains(where: {
      !$0.saved || !value.acknowledged.contains($0.reference)
    }) {
      return "The review has unsaved or unacknowledged changes."
    }
    for batch in batchesByWorkspace[value.id] ?? [] {
      if !state.receipts.contains(batch.id)
        || !batch.changes.allSatisfy({
          $0.saved && state.batchAcknowledgments[batch.id]?.contains($0.reference) == true
        })
      {
        return "Every retained batch must be delivered and explicitly acknowledged."
      }
    }
    return retirementBlocker(value.id) ?? presentationBlocker(value.id)?.message
  }

  /// Human confirmation only. No file deletion or editor mutation; one atomic ledger write removes
  /// completed history and installs replay/session fences before local session metadata is forgotten.
  func retireReview(_ candidate: AgentReviewRetirementCandidate) throws {
    try requirePersistence()
    guard candidate.revision == retirementRevision, containsWorkspace(candidate.workspaceID)
    else { throw failure("Retirement confirmation is stale; review the candidates again.") }
    let value = try workspace(candidate.workspaceID)
    if let reason = retirementReason(value) { throw failure(reason) }
    let previous = state
    let batchIDs = Set((batchesByWorkspace[value.id] ?? []).map(\.id))
    var clearedPaths = Set(retirementPaths(value))
    for id in workspaceIDs where id != value.id && !clearedPaths.isEmpty {
      if let other = try readWorkspace(id) { clearedPaths.subtract(retirementPaths(other)) }
    }
    state.workspaces.removeValue(forKey: value.id)
    state.privateDrafts.removeValue(forKey: value.id)
    removeCompletedBatches(batchIDs)
    state.written.removeAll { clearedPaths.contains($0.path) }
    for (key, record) in state.requests {
      if record.workspaceIDs == [value.id] || record.scope?.workspaceID == value.id
        || record.writtenPath.map(clearedPaths.contains) == true
      {
        state.requests[key] = AgentReviewRetirement.tombstone
      }
    }
    state.requests[AgentReviewRetirement.workspaceKey(value.id)] = AgentReviewRetirement.tombstone
    let alsoSaved: Set<String>
    do { alsoSaved = try persist() } catch {
      state = previous
      throw error
    }
    batchesByWorkspace.removeValue(forKey: value.id)
    reconnectGrace.removeValue(forKey: value.id)
    if let owner = value.owner { removeOwnerIndex(value.id, session: owner.sessionID) }
    didChange(alsoSaved.union([value.id]))
  }

  /// Recover a cleanup interrupted after the durable receipt and acknowledgment, even if the
  /// window stays closed on the next launch.
  var completedFeedbackWorkspaceIDs: Set<String> {
    Set(state.batches.filter { feedbackIsComplete($0) }.map(\.workspaceID))
  }

  private func feedbackIsComplete(_ batch: ReviewFeedbackBatch) -> Bool {
    state.receipts.contains(batch.id) && !batch.changes.isEmpty
      && batch.changes.allSatisfy {
        $0.saved && state.batchAcknowledgments[batch.id]?.contains($0.reference) == true
      }
  }

  /// Prunes delivered batches whose every item Pi acknowledged, together with each note still at
  /// the revision it was sent at. Undelivered or partly acknowledged batches, notes revised after
  /// sending, notes another retained batch still references, and document records are kept.
  /// Returns the IDs of the removed notes.
  @discardableResult
  func pruneAcknowledgedFeedback(workspaceID: String) throws -> Set<String> {
    guard persistenceError == nil else { return [] }
    let complete = (batchesByWorkspace[workspaceID] ?? []).filter { feedbackIsComplete($0) }
    guard !complete.isEmpty else { return [] }
    let current = try workspace(workspaceID)
    guard current.root == nil || current.annotations != nil, current.observationFailure == nil
    else { return [] }
    let batchIDs = Set(complete.map(\.id))
    let retained = Set(
      state.batches.filter { !batchIDs.contains($0.id) }.flatMap(\.changes).map(\.reference))
    var removed: Set<String> = []
    var value = current
    for change in complete.flatMap(\.changes)
    where change.kind == .annotation && !retained.contains(change.reference) {
      let noteID = String(change.id.dropFirst("annotation-".count))
      guard value.changes[change.id]?.submitted == true,
        let note = value.annotations?.first(where: { $0.id == noteID }),
        (try? note.change().reference) == change.reference
      else { continue }
      value.annotations?.removeAll { $0.id == noteID }
      value.changes.removeValue(forKey: change.id)
      value.draftDigests.removeValue(forKey: change.id)
      value.acknowledged.remove(change.reference)
      removed.insert(noteID)
    }
    compactAcknowledgments(
      &value, batches: (batchesByWorkspace[workspaceID] ?? []).filter { !batchIDs.contains($0.id) })
    // One atomic ledger write, rolled back on failure like retirement.
    let previous = state
    state.workspaces[workspaceID] = value
    removeCompletedBatches(batchIDs)
    let alsoSaved: Set<String>
    do { alsoSaved = try persist() } catch {
      state = previous
      throw error
    }
    batchesByWorkspace[workspaceID]?.removeAll { batchIDs.contains($0.id) }
    didChange(alsoSaved.union([workspaceID]))
    return removed
  }

  // Outside the payload-digest namespace. Neither a live submission digest nor a legacy empty
  // fence proves receipt. The batch-specific hash avoids retaining the recipient's identity.
  private static let receiptFencePrefix = "received-v1:"
  private static func receiptFence(_ batchID: String, recipient: String) -> String {
    receiptFencePrefix + digest(Data("\(batchID)\0\(recipient)".utf8))
  }

  /// Both cleanup paths have checked receipt and acknowledgment. Preserve the request digests
  /// for exact replay, plus one submission fence for a recipient retry with a fresh request ID.
  private func removeCompletedBatches(_ ids: Set<String>) {
    for batch in state.batches where ids.contains(batch.id) {
      state.submissions[batch.id] = Self.receiptFence(batch.id, recipient: batch.recipientSessionID)
      state.batchAcknowledgments.removeValue(forKey: batch.id)
    }
    state.receipts.subtract(ids)
    state.batches.removeAll { ids.contains($0.id) }
  }

  private func retirementPaths(_ value: AgentReviewWorkspace) -> [String] {
    value.drafts.map(\.path) + (value.pending?.drafts.map(\.path) ?? [])
      + value.changes.values.compactMap(\.path)
      + value.savedDocumentChanges.values.compactMap(\.path)
  }

  private func reserveChange(_ id: String, in value: AgentReviewWorkspace) throws {
    guard value.changes[id] != nil || value.changes.count < limits.changesPerWorkspace else {
      throw failure(
        "Human change metadata is full; reconcile human changes before applying updates.")
    }
  }

  /// Set a durable safety latch when live human state cannot be represented. Clear only after the
  /// coordinator has reconciled that state; a successful disk retry alone must not drop this gate.
  func blockHumanObservation(workspaceID: String, reason: String?) throws {
    try humanMutation(workspaceID) { $0.observationFailure = reason }
  }

  private func bounded(_ result: ReviewControlResult) throws -> ReviewControlResult {
    guard try encoded(result).count <= limits.responseBytes else {
      throw failure("Review response exceeds the delivery limit; query a specific workspace.")
    }
    return result
  }

  /// Heartbeats renew one connection, not each of its workspaces. Capture the effective lease
  /// alongside savedAt so a restart can grant grace only to owners live at this save.
  private func snapshotForPersistence() -> AgentReviewPersistedState {
    var snapshot = state
    snapshot.savedAt = clock()
    for (session, connection) in connections {
      for id in ownedWorkspaceIDs(session: session)
      where snapshot.workspaces[id]?.owner?.connectionID == connection.id {
        snapshot.workspaces[id]?.owner?.expiresAt = connection.expiresAt
      }
    }
    return snapshot
  }

  /// A multi-domain transaction also commits any staged observations. Notify their windows
  /// after the caller has updated its volatile lease and feedback indexes.
  private func persist() throws -> Set<String> {
    let snapshot = snapshotForPersistence()
    do { try store.save(snapshot) } catch {
      persistenceError = error.localizedDescription
      throw error
    }
    state = snapshot
    retirementRevision = UUID()
    let saved = Set(pendingObservations.keys)
    pendingObservations.removeAll()
    return saved
  }

  private func requirePersistence() throws {
    if let persistenceError { throw failure("Review persistence unavailable: \(persistenceError)") }
  }

  private func humanMutation(
    _ id: String, forcePersistence: Bool = false, updatesWritten: Bool = false,
    updatesPrivateBytes: Bool = false, deferPersistence: Bool = false,
    _ update: (inout AgentReviewWorkspace) throws -> Void
  ) throws {
    if failedToLoad { try requirePersistence() }
    // Keep rollback local. Retaining a copy of the whole state here would force a copy of the
    // workspace and private draft dictionaries on every keystroke.
    let previous = try workspace(id)
    let previousDrafts = state.privateDrafts[id]
    let previousWritten = updatesWritten ? state.written : nil
    var value = previous
    do {
      try update(&value)
      if updatesPrivateBytes {
        let oldBytes = privateFeedbackBytes(in: previous, drafts: previousDrafts)
        let newBytes = privateFeedbackBytes(in: value, drafts: state.privateDrafts[id])
        let total = privateBytes + newBytes - oldBytes
        guard total <= limits.privateDraftBytes || newBytes <= oldBytes else {
          throw failure(
            "Private feedback capacity exceeded; reconcile human drafts before applying updates.")
        }
        privateBytes = total
      }
    } catch {
      state.privateDrafts[id] = previousDrafts
      if let previousWritten { state.written = previousWritten }
      state.workspaces[id]?.observationFailure =
        previous.observationFailure ?? error.localizedDescription
      pendingObservations[id] = UUID()
      retirementRevision = UUID()
      // Even if persistence fails, retain the latch until the UI reconciles the human edit.
      if deferPersistence { didChange([id]) } else { try? flushWorkspaceFeedback(workspaceID: id) }
      throw error
    }
    let writtenChanged = previousWritten.map { $0 != state.written } ?? false
    if forcePersistence || value != previous || state.privateDrafts[id] != previousDrafts
      || writtenChanged
    {
      compactAcknowledgments(&value, batches: batchesByWorkspace[id] ?? [])
      state.workspaces[id] = value
      pendingObservations[id] = UUID()
      retirementRevision = UUID()
    } else if pendingObservations[id] == nil && persistenceError == nil {
      return
    }
    if deferPersistence {
      didChange([id])
    } else {
      try flushObservation(id, writtenChanged: writtenChanged)
    }
  }

  /// Only capture the changed workspace. In particular an idle write may suspend while the
  /// user keeps typing; it must not share the controller's top-level copy-on-write dictionaries.
  private func observationSnapshot(_ value: AgentReviewWorkspace, writtenChanged: Bool)
    -> AgentReviewPersistedState
  {
    let id = value.id
    var snapshot = AgentReviewPersistedState(profile: profile, savedAt: clock())
    snapshot.workspaces[id] = value
    snapshot.privateDrafts[id] = state.privateDrafts[id]
    if writtenChanged { snapshot.written = state.written }
    return snapshot
  }

  private var leaseExpirations: [String: Date] {
    Dictionary(uniqueKeysWithValues: connections.values.map { ($0.id, $0.expiresAt) })
  }

  /// A synchronous barrier seals the latest staged revision, never an older timer snapshot.
  func flushWorkspaceFeedback(workspaceID: String) throws {
    try flushObservation(workspaceID, writtenChanged: false)
  }

  private func flushObservation(_ id: String, writtenChanged: Bool) throws {
    if persistenceError != nil {
      if failedToLoad { try requirePersistence() }
      // Failed human writes may span multiple workspaces and written receipts. Reconcile all
      // retained intent atomically before reopening the global persistence gate.
      do { try retryPersistence() } catch {
        didChange(Set(state.workspaces.keys))
        throw error
      }
      return
    }
    guard pendingObservations[id] != nil else { return }
    try commitWorkspace(workspace(id), writtenChanged: writtenChanged)
  }

  private func commitWorkspace(_ value: AgentReviewWorkspace, writtenChanged: Bool = false) throws {
    let id = value.id
    let snapshot = observationSnapshot(value, writtenChanged: writtenChanged)
    do {
      try store.saveObservation(
        snapshot, workspaceID: id, writtenChanged: writtenChanged,
        leaseExpirations: leaseExpirations)
    } catch {
      persistenceError = error.localizedDescription
      didChange(Set(state.workspaces.keys))
      throw error
    }
    state.workspaces[id] = value
    retirementRevision = UUID()
    pendingObservations.removeValue(forKey: id)
    didChange([id])
  }

  func flushWorkspaceFeedbackWhenIdle(workspaceID id: String) async throws {
    guard let generation = pendingObservations[id] else { return }
    // Global failures require an explicit retry or synchronous barrier, never blind background recovery.
    try requirePersistence()
    let snapshot = try observationSnapshot(workspace(id), writtenChanged: false)
    do {
      try await store.saveObservationWhenIdle(
        snapshot, workspaceID: id, writtenChanged: false, leaseExpirations: leaseExpirations)
    } catch {
      guard pendingObservations[id] == generation else { return }
      persistenceError = error.localizedDescription
      didChange(Set(state.workspaces.keys))
      throw error
    }
    guard pendingObservations[id] == generation else { return }
    retirementRevision = UUID()
    pendingObservations.removeValue(forKey: id)
    didChange([id])
  }

  private func identifier(_ value: String) throws {
    guard !value.isEmpty, value.utf8.count <= 4096, !value.contains("\0") else {
      throw failure("Identifiers must be nonempty and bounded.")
    }
  }

  private func validateAbsolutePath(_ value: String) throws {
    try identifier(value)
    guard value.hasPrefix("/") else { throw failure("A local absolute path is required.") }
  }

  private func absolutePath(_ value: String) throws -> String {
    try validateAbsolutePath(value)
    return URL(fileURLWithPath: value).standardizedFileURL.resolvingSymlinksInPath().path
  }

  private func markdownPath(_ value: String) throws -> String {
    let path = try absolutePath(value)
    guard ["md", "markdown"].contains(URL(fileURLWithPath: path).pathExtension.lowercased()) else {
      throw failure("Review attachments must be Markdown documents.")
    }
    return path
  }

  private func encoded<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(value)
  }

  private static func digest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  private func failure(_ message: String) -> AgentReviewError { AgentReviewError(message: message) }
}
