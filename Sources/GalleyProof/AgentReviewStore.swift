import Foundation

/// Main-actor submissions share one FIFO, including idle saves. A synchronous durability barrier
/// waits for its own commit (and earlier idle writes); encoding and SQLite I/O run on the writer.
@MainActor
final class AgentReviewStore {
  let fileURL: URL
  private let writer: AgentReviewWriter
  private let queue = DispatchQueue(
    label: "io.github.terrorobe.GalleyProof.review-ledger", qos: .userInitiated)
  private let beforeCommit: ((AgentReviewPersistedState) throws -> Void)?

  init(
    fileURL: URL = ReviewMetadataStore().agentStateURL,
    maximumBytes: Int = AgentReviewLimits().persistenceBytes,
    beforeCommit: ((AgentReviewPersistedState) throws -> Void)? = nil
  ) {
    self.fileURL = fileURL
    self.beforeCommit = beforeCommit
    writer = AgentReviewWriter(url: fileURL, maximumBytes: maximumBytes)
  }

  private final class Barrier<T: Sendable>: @unchecked Sendable {
    let completed = DispatchSemaphore(value: 0)
    var result: Result<T, Error>?
  }

  private func sync<T: Sendable>(_ work: @escaping @Sendable (AgentReviewWriter) throws -> T) throws
    -> T
  {
    let barrier = Barrier<T>()
    queue.async { [writer] in
      barrier.result = Result { try work(writer) }
      barrier.completed.signal()
    }
    barrier.completed.wait()
    return try barrier.result!.get()
  }

  func load(profile: String, now: Date) throws -> AgentReviewPersistedState {
    try sync { try $0.load(profile: profile, now: now) }
  }

  func loadWorkspace(id: String) throws -> AgentReviewWorkspace? {
    try sync { try $0.workspace(id: id) }
  }

  func save(_ state: AgentReviewPersistedState) throws {
    try beforeCommit?(state)
    try sync { try $0.save(state) }
  }

  func saveObservation(
    _ state: AgentReviewPersistedState, workspaceID: String, writtenChanged: Bool,
    leaseExpirations: [String: Date]
  ) throws {
    try beforeCommit?(state)
    let patch = try AgentReviewObservation(
      state, id: workspaceID, writtenChanged: writtenChanged, leases: leaseExpirations)
    try sync { try $0.save(patch) }
  }

  func saveObservationWhenIdle(
    _ state: AgentReviewPersistedState, workspaceID: String, writtenChanged: Bool,
    leaseExpirations: [String: Date]
  ) async throws {
    try beforeCommit?(state)
    let patch = try AgentReviewObservation(
      state, id: workspaceID, writtenChanged: writtenChanged, leases: leaseExpirations)
    try await withCheckedThrowingContinuation { continuation in
      queue.async { [writer] in continuation.resume(with: Result { try writer.save(patch) }) }
    }
  }
}

private struct AgentReviewObservation: Sendable {
  let profile: String
  let savedAt: Date
  let workspace: AgentReviewWorkspace
  let drafts: [String: String]?
  let written: [AgentReviewWrittenReceipt]?
  let leases: [String: Date]

  init(_ state: AgentReviewPersistedState, id: String, writtenChanged: Bool, leases: [String: Date])
    throws
  {
    guard let value = state.workspaces[id], value.id == id else {
      throw AgentReviewDatabase.inconsistent
    }
    profile = state.profile
    savedAt = state.savedAt
    workspace = value
    drafts = state.privateDrafts[id]
    written = writtenChanged ? state.written : nil
    self.leases = leases
  }
}

/// Access only from the store's serial queue. The comparison base advances *after* COMMIT.
private final class AgentReviewWriter: @unchecked Sendable {
  let url: URL
  let maximumBytes: Int
  private var database: AgentReviewDatabase?
  private var baseline: AgentReviewPersistedState?
  private var generation = 0

  init(url: URL, maximumBytes: Int) {
    self.url = url
    self.maximumBytes = maximumBytes
  }

  func load(profile: String, now: Date) throws -> AgentReviewPersistedState {
    // Explicit recovery must reopen the path, including a file repaired/replaced by the user.
    database = nil
    baseline = nil
    generation = 0
    guard let db = try AgentReviewDatabase(url: url, profile: profile, now: now, create: false)
    else {
      let empty = AgentReviewPersistedState(profile: profile, savedAt: now)
      baseline = empty
      return empty
    }
    let state = try readBaseline(db, profile: profile, now: now)
    database = db
    return state
  }

  private func readBaseline(_ db: AgentReviewDatabase, profile: String, now: Date) throws
    -> AgentReviewPersistedState
  {
    let (version, state) = try db.transaction(write: false) {
      (
        try db.integer("SELECT generation FROM metadata WHERE id=1"),
        try db.readState(profile: profile, now: now, maximumBytes: maximumBytes)
      )
    }
    remember(state)
    generation = version
    return state
  }

  private func remember(_ state: AgentReviewPersistedState) {
    // Keep independently mutable directories: updating the targeted baseline after an idle
    // write must not COW-copy the controller's entire workspace/private-drafts dictionaries.
    baseline = state
    baseline!.workspaces = state.workspaces.mapValues { $0 }
    baseline!.coldWorkspaces = state.coldWorkspaces.mapValues { $0 }
    baseline!.privateDrafts = state.privateDrafts.mapValues { $0 }
  }

  private func writable(profile: String, now: Date) throws -> AgentReviewDatabase {
    if let baseline, baseline.profile != profile { throw AgentReviewDatabase.mismatch }
    if let database { return database }
    guard let db = try AgentReviewDatabase(url: url, profile: profile, now: now, create: true)
    else {
      throw AgentReviewDatabase.inconsistent
    }
    if baseline == nil { _ = try readBaseline(db, profile: profile, now: now) }
    database = db
    return db
  }

  private func checkGeneration(_ db: AgentReviewDatabase) throws {
    guard try db.integer("SELECT generation FROM metadata WHERE id=1") == generation else {
      throw AgentReviewError(
        message: "Review persistence changed in another writer; reload before saving.")
    }
  }

  func workspace(id: String) throws -> AgentReviewWorkspace? {
    guard baseline != nil else {
      throw AgentReviewError(message: "Load the review profile before reading a workspace.")
    }
    guard let db = database else { return nil }
    return try db.transaction(write: false) {
      try checkGeneration(db)
      return try db.workspaceRows(id: id, cold: baseline?.coldWorkspaces[id])?.workspace
    }
  }

  private func commit(db: AgentReviewDatabase, savedAt: Date, _ body: () throws -> Void) throws {
    try IOActivity.measure(.persistence) {
      try db.transaction(write: true) {
        try checkGeneration(db)
        try body()
        guard try db.integer("SELECT logical_bytes FROM metadata WHERE id=1") <= maximumBytes else {
          throw AgentReviewError(message: "Review persistence is full; previous data was retained.")
        }
        try db.run(
          "UPDATE metadata SET generation=generation+1,saved_at=? WHERE id=1",
          [.real(savedAt.timeIntervalSinceReferenceDate)])
      }
    }
    generation += 1
  }

  private func priorWorkspace(_ id: String, db: AgentReviewDatabase) throws -> AgentReviewWorkspace?
  {
    if let value = baseline?.workspaces[id] { return value }
    guard let summary = baseline?.coldWorkspaces[id] else { return nil }
    guard let rows = try db.workspaceRows(id: id, cold: summary) else {
      throw AgentReviewDatabase.inconsistent
    }
    return rows.workspace
  }

  func save(_ patch: AgentReviewObservation) throws {
    let db = try writable(profile: patch.profile, now: patch.savedAt)
    let id = patch.workspace.id
    try commit(db: db, savedAt: patch.savedAt) {
      try db.putWorkspace(
        patch.workspace, drafts: patch.drafts,
        replacing: priorWorkspace(id, db: db), previousDrafts: baseline!.privateDrafts[id])
      if let written = patch.written { try db.putWritten(written, replacing: baseline!.written) }
      for (connection, date) in patch.leases {
        let expiry = AgentReviewDatabase.Value.real(date.timeIntervalSinceReferenceDate)
        try db.run(
          """
          INSERT INTO leases VALUES(?,?) ON CONFLICT(connection_id) DO UPDATE SET expires_at=excluded.expires_at
            WHERE leases.expires_at != excluded.expires_at
          """, [.text(connection), expiry])
      }
    }
    baseline!.workspaces[id] = patch.workspace
    baseline!.coldWorkspaces.removeValue(forKey: id)
    baseline!.privateDrafts[id] = patch.drafts
    if let written = patch.written { baseline!.written = written }
    baseline!.savedAt = patch.savedAt
  }

  func save(_ state: AgentReviewPersistedState) throws {
    let db = try writable(profile: state.profile, now: state.savedAt)
    let old = baseline!
    try commit(db: db, savedAt: state.savedAt) {
      guard state.workspaces.keys.allSatisfy({ state.coldWorkspaces[$0] == nil }),
        state.privateDrafts.keys.allSatisfy({
          state.workspaces[$0] != nil || state.coldWorkspaces[$0] != nil
        })
      else { throw AgentReviewDatabase.inconsistent }
      for (id, summary) in state.coldWorkspaces {
        guard
          old.coldWorkspaces[id] == summary
            || old.workspaces[id].map(AgentReviewWorkspaceSummary.init) == summary,
          state.privateDrafts[id] == old.privateDrafts[id]
        else { throw AgentReviewDatabase.inconsistent }
      }
      // Fold connection-wide observations into their owners on this full snapshot, never on a
      // targeted edit. Preserve the effective expiry even for an unloaded record.
      try db.run(
        """
        UPDATE workspaces SET expires_at=l.expires_at FROM leases l
        WHERE workspaces.connection_id=l.connection_id AND workspaces.expires_at IS NOT l.expires_at
        """)
      try db.run("DELETE FROM leases")
      for (id, workspace) in state.workspaces {
        guard workspace.id == id else { throw AgentReviewDatabase.inconsistent }
        let prior = try priorWorkspace(id, db: db)
        try db.putWorkspace(
          workspace, drafts: state.privateDrafts[id], replacing: prior,
          previousDrafts: old.privateDrafts[id])
      }
      guard
        state.batches.allSatisfy({
          state.workspaces[$0.workspaceID] != nil || state.coldWorkspaces[$0.workspaceID] != nil
        })
      else {
        throw AgentReviewDatabase.inconsistent
      }
      try db.putHistory(state, replacing: old)
      for id in Set(old.workspaces.keys).union(old.coldWorkspaces.keys)
      where state.workspaces[id] == nil && state.coldWorkspaces[id] == nil {
        try db.run("DELETE FROM workspaces WHERE id=?", [.text(id)])
      }
    }
    remember(state)
  }
}
