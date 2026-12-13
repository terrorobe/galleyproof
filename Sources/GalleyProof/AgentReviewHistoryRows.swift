import Foundation

extension AgentReviewDatabase {
  func readState(profile: String, now: Date, maximumBytes: Int) throws -> AgentReviewPersistedState
  {
    var state = AgentReviewPersistedState(profile: profile, savedAt: now)
    try rows("SELECT profile,saved_at,logical_bytes FROM metadata WHERE id=1") { row in
      guard try row.text(0) == profile else { throw Self.mismatch }
      guard row.int(2) <= maximumBytes else {
        throw AgentReviewError(
          message: "Review persistence exceeds its size limit; data was retained.")
      }
      state.savedAt = Date(timeIntervalSinceReferenceDate: row.real(1))
    }
    try rows(
      """
      SELECT w.id,summary,hot,coalesce(l.expires_at,w.expires_at),drafts_present FROM workspaces w
        LEFT JOIN leases l USING(connection_id)
      """
    ) { row in
      let id = try row.text(0)
      var summary: AgentReviewWorkspaceSummary = try row.json(1)
      guard summary.id == id else { throw Self.inconsistent }
      summary.owner?.expiresAt = Date(timeIntervalSinceReferenceDate: row.real(3))
      if row.int(2) != 0 || summary.owner.map({ $0.expiresAt > state.savedAt }) == true {
        guard let details = try workspaceRows(id: id),
          AgentReviewWorkspaceSummary(details.workspace) == summary
        else { throw Self.inconsistent }
        state.workspaces[id] = details.workspace
        state.privateDrafts[id] = details.drafts
      } else {
        state.coldWorkspaces[id] = summary
        if row.int(4) != 0 { state.privateDrafts[id] = [:] }
      }
    }
    try rows(
      "SELECT id,workspace_id,recipient,payload,acks_present,position FROM batches ORDER BY position"
    ) { row in
      let batch: ReviewFeedbackBatch = try row.json(3)
      guard row.int(5) == state.batches.count, batch.id == (try row.text(0)),
        batch.workspaceID == (try row.text(1)),
        batch.recipientSessionID == (try row.text(2)),
        state.workspaces[batch.workspaceID] != nil || state.coldWorkspaces[batch.workspaceID] != nil
      else { throw Self.inconsistent }
      state.batches.append(batch)
      if row.int(4) != 0 { state.batchAcknowledgments[batch.id] = [] }
    }
    try rows("SELECT batch_id,resource_id,revision FROM batch_acks") { row in
      let id = try row.text(0)
      guard state.batchAcknowledgments[id] != nil else { throw Self.inconsistent }
      state.batchAcknowledgments[id]?.insert(try .init(id: row.text(1), revision: row.text(2)))
    }
    try rows("SELECT id FROM receipts") { state.receipts.insert(try $0.text(0)) }
    try Self.validateAcknowledgments(state)
    try rows("SELECT key,payload FROM requests") { state.requests[try $0.text(0)] = try $0.json(1) }
    try rows("SELECT key,digest FROM submissions") {
      state.submissions[try $0.text(0)] = try $0.text(1)
    }
    try rows("SELECT session,path,revision,position FROM written ORDER BY position") { row in
      guard row.int(3) == state.written.count else { throw Self.inconsistent }
      state.written.append(
        try .init(sessionID: row.text(0), path: row.text(1), revision: row.text(2)))
    }
    return state
  }

  private static func validateAcknowledgments(_ state: AgentReviewPersistedState) throws {
    let batches = try indexed(state.batches, id: \.id)
    for (id, references) in state.batchAcknowledgments {
      guard let batch = batches[id]?.element else { throw inconsistent }
      let eligible = batch.changes.lazy.filter {
        $0.saved && ($0.kind == .document || state.receipts.contains(id))
      }
      guard references.isSubset(of: Set(eligible.map(\.reference))) else {
        throw AgentReviewError(
          message: "Inconsistent feedback acknowledgment history; data was retained.")
      }
    }
  }

  func putHistory(_ state: AgentReviewPersistedState, replacing old: AgentReviewPersistedState)
    throws
  {
    if state.batches != old.batches || state.batchAcknowledgments != old.batchAcknowledgments
      || state.receipts != old.receipts
    {
      try Self.validateAcknowledgments(state)
      let prior = try Self.indexed(old.batches, id: \.id)
      let next = try Self.indexed(state.batches, id: \.id)
      for key in prior.keys where next[key] == nil {
        try run("DELETE FROM batches WHERE id=?", [.text(key)])
      }
      for (id, entry) in next {
        let batch = entry.element
        let position = entry.offset
        let present = state.batchAcknowledgments[id] != nil
        if prior[id]?.element != batch {
          try run(
            """
            INSERT INTO batches VALUES(?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET workspace_id=excluded.workspace_id,
              recipient=excluded.recipient,position=excluded.position,payload=excluded.payload,acks_present=excluded.acks_present
            """,
            try [
              .text(id), .text(batch.workspaceID), .text(batch.recipientSessionID), .int(position),
              .json(batch), .int(present ? 1 : 0),
            ])
        } else if prior[id]?.offset != position || (old.batchAcknowledgments[id] != nil) != present
        {
          try run(
            "UPDATE batches SET position=?,acks_present=? WHERE id=?",
            [.int(position), .int(present ? 1 : 0), .text(id)])
        }
        try putReferences(
          parent: id, batch: true, old: old.batchAcknowledgments[id] ?? [],
          new: state.batchAcknowledgments[id] ?? [])
      }
      for id in old.receipts.subtracting(state.receipts) {
        try run("DELETE FROM receipts WHERE id=?", [.text(id)])
      }
      for id in state.receipts.subtracting(old.receipts) {
        try run("INSERT INTO receipts VALUES(?)", [.text(id)])
      }
    }
    if state.requests != old.requests {
      for key in old.requests.keys where state.requests[key] == nil {
        try run("DELETE FROM requests WHERE key=?", [.text(key)])
      }
      for (key, value) in state.requests where value != old.requests[key] {
        try run(
          "INSERT INTO requests VALUES(?,?) ON CONFLICT(key) DO UPDATE SET payload=excluded.payload",
          try [.text(key), .json(value)])
      }
    }
    if state.submissions != old.submissions {
      for key in old.submissions.keys where state.submissions[key] == nil {
        try run("DELETE FROM submissions WHERE key=?", [.text(key)])
      }
      for (key, digest) in state.submissions where digest != old.submissions[key] {
        try run(
          "INSERT INTO submissions VALUES(?,?) ON CONFLICT(key) DO UPDATE SET digest=excluded.digest",
          [.text(key), .text(digest)])
      }
    }
    try putWritten(state.written, replacing: old.written)
  }

  func putWritten(
    _ written: [AgentReviewWrittenReceipt], replacing old: [AgentReviewWrittenReceipt]
  ) throws {
    if written.count < old.count {
      try run("DELETE FROM written WHERE position>=?", [.int(written.count)])
    }
    for (position, receipt) in written.enumerated()
    where position >= old.count || old[position] != receipt {
      try run(
        """
        INSERT INTO written VALUES(?,?,?,?) ON CONFLICT(position) DO UPDATE SET session=excluded.session,
          path=excluded.path,revision=excluded.revision
        """,
        [.int(position), .text(receipt.sessionID), .text(receipt.path), .text(receipt.revision)])
    }
  }
}
