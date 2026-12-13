import Foundation

extension AgentReviewDatabase {
  typealias WorkspaceRows = (workspace: AgentReviewWorkspace, drafts: [String: String]?)

  func workspaceRows(id: String, cold: AgentReviewWorkspaceSummary? = nil) throws -> WorkspaceRows?
  {
    var core: AgentReviewWorkspace?
    var drafts: [String: String]?
    try rows(
      """
      SELECT core,coalesce(l.expires_at,w.expires_at),drafts_present FROM workspaces w
        LEFT JOIN leases l USING(connection_id) WHERE w.id=?
      """, [.text(id)]
    ) { row in
      core = try row.json(0)
      core?.owner?.expiresAt = Date(timeIntervalSinceReferenceDate: row.real(1))
      drafts = row.int(2) != 0 ? [:] : nil
    }
    guard var value = core else { return nil }
    guard value.id == id, value == value.separateCore else { throw Self.inconsistent }
    try rows("SELECT kind,key,payload FROM workspace_entries WHERE workspace_id=?", [.text(id)]) {
      row in
      let key = try row.text(1)
      switch try row.text(0) {
      case "change": value.changes[key] = try row.json(2)
      case "savedDocument": value.savedDocumentChanges[key] = try row.json(2)
      case "external": value.externalChangeIDs.insert(key)
      case "draftDigest": value.draftDigests[key] = try row.json(2)
      case "checkpointDigest": value.checkpointDigests[key] = try row.json(2)
      case "privateDraft":
        guard drafts != nil else { throw Self.inconsistent }
        drafts?[key] = try row.json(2)
      default: throw Self.inconsistent
      }
    }
    try rows(
      "SELECT id,payload,position FROM notes WHERE workspace_id=? ORDER BY position", [.text(id)]
    ) { row in
      let note: ReviewNote = try row.json(1)
      guard value.annotations?.count == row.int(2), note.id == (try row.text(0)) else {
        throw Self.inconsistent
      }
      value.annotations?.append(note)
    }
    try rows("SELECT resource_id,revision FROM workspace_acks WHERE workspace_id=?", [.text(id)]) {
      row in
      value.acknowledged.insert(try .init(id: row.text(0), revision: row.text(1)))
    }
    try Self.validate(workspace: value, drafts: drafts, previous: nil)
    if var summary = cold {
      // Connection-wide observations can renew the expiry after this summary was read. Every
      // other routing field must still agree, and a cold row must not hide a draft or blocker.
      if let expiry = value.owner?.expiresAt { summary.owner?.expiresAt = expiry }
      guard AgentReviewWorkspaceSummary(value) == summary, !value.requiresStartupDetails,
        drafts?.isEmpty != false
      else { throw Self.inconsistent }
    }
    return (value, drafts)
  }

  private static func validate(
    workspace: AgentReviewWorkspace, drafts: [String: String]?, previous: AgentReviewWorkspace?
  ) throws {
    for key in (drafts ?? [:]).keys {
      guard let change = workspace.changes[key], change.kind != .document, change.saved,
        !change.submitted
      else { throw Self.inconsistent }
    }
    guard let notes = workspace.annotations, !notes.isEmpty,
      previous?.annotations != notes || previous?.changes != workspace.changes
    else { return }
    let prior = try indexed(previous?.annotations ?? [], id: \.id)
    var ids = Set<String>()
    for note in notes {
      guard ids.insert(note.id).inserted else { throw Self.inconsistent }
      if note.isEmpty { continue }
      let reference = workspace.changes[note.resourceID]?.reference
      if prior[note.id]?.element == note, reference == previous?.changes[note.resourceID]?.reference
      {
        continue
      }
      guard try note.change().reference == reference else { throw Self.inconsistent }
    }
  }

  /// Only encode and bind payloads for inserted/changed records. Lease renewal has its own
  /// indexed column so renewing a connection never rewrites another workspace's JSON.
  func putWorkspace(
    _ value: AgentReviewWorkspace, drafts: [String: String]?,
    replacing previous: AgentReviewWorkspace?, previousDrafts: [String: String]?
  ) throws {
    let id = value.id
    try Self.validate(workspace: value, drafts: drafts, previous: previous)
    let core = value.separateCore
    let hot = value.requiresStartupDetails || drafts?.isEmpty == false
    var priorCore = previous?.separateCore
    if let expiry = value.owner?.expiresAt { priorCore?.owner?.expiresAt = expiry }
    if core != priorCore {
      try run(
        """
        INSERT INTO workspaces(id,summary,core,hot,connection_id,expires_at,drafts_present) VALUES(?,?,?,?,?,?,?)
        ON CONFLICT(id) DO UPDATE SET summary=excluded.summary,core=excluded.core,hot=excluded.hot,
          connection_id=excluded.connection_id,expires_at=excluded.expires_at,drafts_present=excluded.drafts_present
        """,
        try [
          .text(id), .json(AgentReviewWorkspaceSummary(value)), .json(core), .int(hot ? 1 : 0),
          value.owner.map { .text($0.connectionID) } ?? .null,
          value.owner.map { .real($0.expiresAt.timeIntervalSinceReferenceDate) } ?? .null,
          .int(drafts == nil ? 0 : 1),
        ])
    } else {
      if hot != previous.map({ $0.requiresStartupDetails || previousDrafts?.isEmpty == false })
        || (drafts == nil) != (previousDrafts == nil)
      {
        try run(
          "UPDATE workspaces SET hot=?,drafts_present=? WHERE id=?",
          [.int(hot ? 1 : 0), .int(drafts == nil ? 0 : 1), .text(id)])
      }
      if let owner = value.owner {
        let expiry = Value.real(owner.expiresAt.timeIntervalSinceReferenceDate)
        try run(
          "UPDATE workspaces SET expires_at=? WHERE id=? AND expires_at IS NOT ?",
          [expiry, .text(id), expiry])
      }
    }
    func entries<T: Encodable & Equatable>(
      _ kind: String, _ old: [String: T], _ new: [String: T],
      equal: (T, T) -> Bool
    ) throws {
      for key in old.keys where new[key] == nil {
        try run(
          "DELETE FROM workspace_entries WHERE workspace_id=? AND kind=? AND key=?",
          [.text(id), .text(kind), .text(key)])
      }
      for (key, item) in new where old[key].map({ !equal($0, item) }) ?? true {
        try run(
          """
          INSERT INTO workspace_entries VALUES(?,?,?,?) ON CONFLICT(workspace_id,kind,key)
            DO UPDATE SET payload=excluded.payload
          """, try [.text(id), .text(kind), .text(key), .json(item)])
      }
    }
    try entries("change", previous?.changes ?? [:], value.changes, equal: ==)
    try entries(
      "savedDocument", previous?.savedDocumentChanges ?? [:], value.savedDocumentChanges, equal: ==)
    try entries("draftDigest", previous?.draftDigests ?? [:], value.draftDigests, equal: ==)
    try entries(
      "checkpointDigest", previous?.checkpointDigests ?? [:], value.checkpointDigests, equal: ==)
    try entries(
      "privateDraft", previousDrafts ?? [:], drafts ?? [:],
      equal: { $0.utf8.elementsEqual($1.utf8) })
    let external = previous?.externalChangeIDs ?? []
    for key in external.subtracting(value.externalChangeIDs) {
      try run(
        "DELETE FROM workspace_entries WHERE workspace_id=? AND kind='external' AND key=?",
        [.text(id), .text(key)])
    }
    for key in value.externalChangeIDs.subtracting(external) {
      try run(
        "INSERT INTO workspace_entries VALUES(?,'external',?,?)",
        try [.text(id), .text(key), .json(true)])
    }
    try putReferences(
      parent: id, batch: false, old: previous?.acknowledged ?? [], new: value.acknowledged)
    if previous?.annotations != value.annotations {
      let old = try Self.indexed(previous?.annotations ?? [], id: \.id)
      let new = try Self.indexed(value.annotations ?? [], id: \.id)
      for key in old.keys where new[key] == nil {
        try run("DELETE FROM notes WHERE workspace_id=? AND id=?", [.text(id), .text(key)])
      }
      for (key, entry) in new {
        if let prior = old[key], prior.element == entry.element {
          if prior.offset != entry.offset {
            try run(
              "UPDATE notes SET position=? WHERE workspace_id=? AND id=?",
              [.int(entry.offset), .text(id), .text(key)])
          }
        } else {
          try run(
            """
            INSERT INTO notes VALUES(?,?,?,?) ON CONFLICT(workspace_id,id)
              DO UPDATE SET position=excluded.position,payload=excluded.payload
            """, try [.text(id), .text(key), .int(entry.offset), .json(entry.element)])
        }
      }
    }
  }

  static func indexed<T>(_ items: [T], id: KeyPath<T, String>) throws -> [String: (
    offset: Int, element: T
  )] {
    var result: [String: (offset: Int, element: T)] = [:]
    for entry in items.enumerated() {
      guard result.updateValue(entry, forKey: entry.element[keyPath: id]) == nil else {
        throw inconsistent
      }
    }
    return result
  }

  func putReferences(
    parent: String, batch: Bool, old: Set<ReviewChangeReference>, new: Set<ReviewChangeReference>
  ) throws {
    let table = batch ? "batch_acks" : "workspace_acks"
    let column = batch ? "batch_id" : "workspace_id"
    for item in old.subtracting(new) {
      try run(
        "DELETE FROM \(table) WHERE \(column)=? AND resource_id=? AND revision=?",
        [.text(parent), .text(item.id), .text(item.revision)])
    }
    for item in new.subtracting(old) {
      try run(
        "INSERT INTO \(table) VALUES(?,?,?)", [.text(parent), .text(item.id), .text(item.revision)])
    }
  }
}

extension AgentReviewWorkspace {
  /// Nil vs non-nil annotations is durable (not imported vs authoritatively empty).
  fileprivate var separateCore: Self {
    var core = self
    core.changes = [:]
    core.savedDocumentChanges = [:]
    core.externalChangeIDs = []
    core.draftDigests = [:]
    core.checkpointDigests = [:]
    core.acknowledged = []
    core.annotations = annotations.map { _ in [] }
    return core
  }

  fileprivate var requiresStartupDetails: Bool {
    if isOpen || presentationVersion == nil || pending != nil || pendingReady
      || observationFailure != nil
    {
      return true
    }
    if (annotations ?? []).contains(where: {
      !$0.isEmpty && changes[$0.resourceID]?.submitted != true
    }) {
      return true
    }
    func blocked(_ change: ReviewChange) -> Bool {
      !change.saved || !acknowledged.contains(change.reference)
    }
    return changes.values.contains(where: blocked)
      || savedDocumentChanges.values.contains(where: blocked)
  }
}
