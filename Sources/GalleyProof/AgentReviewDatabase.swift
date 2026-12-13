import Darwin
import Foundation
import SQLite3

/// One connection confined to the ledger writer queue. SQL is static; all user values are bound.
final class AgentReviewDatabase {
  enum Value {
    case text(String)
    case blob(Data)
    case int(Int)
    case real(Double)
    case null

    static func json(_ value: some Encodable) throws -> Self {
      .blob(try JSONEncoder().encode(value))
    }
  }

  struct Row {
    fileprivate let statement: OpaquePointer

    func text(_ column: Int32) throws -> String {
      guard sqlite3_column_type(statement, column) == SQLITE_TEXT,
        let bytes = sqlite3_column_text(statement, column),
        let value = String(
          bytes: UnsafeBufferPointer(
            start: bytes,
            count: Int(sqlite3_column_bytes(statement, column))), encoding: .utf8)
      else { throw AgentReviewDatabase.inconsistent }
      return value
    }

    func json<T: Decodable>(_ column: Int32, as type: T.Type = T.self) throws -> T {
      guard sqlite3_column_type(statement, column) == SQLITE_BLOB,
        let p = sqlite3_column_blob(statement, column)
      else { throw AgentReviewDatabase.inconsistent }
      return try JSONDecoder().decode(
        type,
        from: Data(bytes: p, count: Int(sqlite3_column_bytes(statement, column))))
    }

    func int(_ column: Int32) -> Int { Int(sqlite3_column_int64(statement, column)) }
    func real(_ column: Int32) -> Double { sqlite3_column_double(statement, column) }
  }

  static let inconsistent = AgentReviewError(
    message: "Inconsistent review persistence; data was retained.")
  static let mismatch = AgentReviewError(
    message: "Review persistence schema or profile mismatch; data was retained.")
  private let connection: OpaquePointer
  private var statements: [String: OpaquePointer] = [:]

  /// Do not let SQLite create a database with ambient umask permissions. SQLite derives the
  /// permissions of new WAL and SHM files from the main database.
  init?(url: URL, profile: String, now: Date, create: Bool) throws {
    if create {
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(),
        withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    let created =
      create ? Darwin.open(url.path, O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_CREAT | O_EXCL, 0o600) : -1
    if create && created < 0 && errno != EEXIST { throw Self.posixError() }
    if created >= 0 { Darwin.close(created) }
    // Never open and close a second descriptor on an existing SQLite file: POSIX close can
    // release another connection's process-wide advisory locks on that inode.
    for suffix in ["", "-wal", "-shm"] {
      let path = url.path + suffix
      var info = stat()
      if lstat(path, &info) != 0 {
        if errno == ENOENT, suffix != "" { continue }
        if errno == ENOENT, !create { return nil }
        throw Self.posixError()
      }
      guard (info.st_mode & S_IFMT) == S_IFREG else { throw Self.inconsistent }
      if info.st_mode & 0o777 != 0o600, fchmodat(AT_FDCWD, path, 0o600, AT_SYMLINK_NOFOLLOW) != 0 {
        throw Self.posixError()
      }
    }

    var db: OpaquePointer?
    // SQLite's NOFOLLOW checks the whole path; /var and /tmp are symlinks on macOS.
    // Resolve only the directory, keeping the final database component no-follow.
    guard let directory = realpath(url.deletingLastPathComponent().path, nil) else {
      throw Self.posixError()
    }
    defer { free(directory) }
    let path = String(cString: directory) + "/" + url.lastPathComponent
    let rc = sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil)
    guard rc == SQLITE_OK, let db else {
      let reason = db.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
      sqlite3_close(db)
      throw AgentReviewError(message: "Review database: \(reason)")
    }
    connection = db
    sqlite3_busy_timeout(db, 1000)
    if created < 0 {
      guard try integer("PRAGMA user_version") == 1,
        try integer("PRAGMA application_id") == Self.applicationID
      else { throw Self.mismatch }
      var stored: String?
      try rows("SELECT profile FROM metadata WHERE id=1") { stored = try $0.text(0) }
      guard stored == profile else { throw Self.mismatch }
    }
    var journal: String?
    try rows("PRAGMA journal_mode=WAL") { journal = try $0.text(0) }
    guard journal == "wal" else { throw AgentReviewError(message: "Review database requires WAL.") }
    try exec("PRAGMA synchronous=FULL; PRAGMA foreign_keys=ON;")
    if created >= 0 {
      try transaction(write: true) {
        try createSchema()
        try run(
          "INSERT INTO metadata VALUES(1,?,?,0,0)",
          [.text(profile), .real(now.timeIntervalSinceReferenceDate)])
      }
    }
  }

  deinit {
    for statement in statements.values { sqlite3_finalize(statement) }
    sqlite3_close(connection)
  }

  private static func posixError() -> POSIXError {
    POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
  }
  private static let applicationID = 0x4746_5256  // GFRV

  private func checked(_ result: Int32) throws {
    if result != SQLITE_OK {
      throw AgentReviewError(
        message: "Review database: \(String(cString: sqlite3_errmsg(connection)))")
    }
  }

  private func exec(_ sql: String) throws {
    try checked(sqlite3_exec(connection, sql, nil, nil, nil))
  }

  func transaction<T>(write: Bool, _ work: () throws -> T) throws -> T {
    try exec(write ? "BEGIN IMMEDIATE" : "BEGIN")
    do {
      let result = try work()
      try exec("COMMIT")
      return result
    } catch {
      try? exec("ROLLBACK")
      throw error
    }
  }

  func rows(_ sql: String, _ values: [Value] = [], _ read: (Row) throws -> Void) throws {
    let statement: OpaquePointer
    if let cached = statements[sql] {
      statement = cached
    } else {
      var prepared: OpaquePointer?
      try checked(sqlite3_prepare_v2(connection, sql, -1, &prepared, nil))
      guard let prepared else { throw Self.inconsistent }
      statements[sql] = prepared
      statement = prepared
    }
    defer {
      sqlite3_reset(statement)
      sqlite3_clear_bindings(statement)
    }
    let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    for (offset, value) in values.enumerated() {
      let i = Int32(offset + 1)
      switch value {
      case .text(let s):
        try checked(
          sqlite3_bind_text64(statement, i, s, UInt64(s.utf8.count), copy, UInt8(SQLITE_UTF8)))
      case .blob(let data):
        try checked(
          data.withUnsafeBytes {
            sqlite3_bind_blob64(statement, i, $0.baseAddress, UInt64($0.count), copy)
          })
      case .real(let n): try checked(sqlite3_bind_double(statement, i, n))
      case .int(let n): try checked(sqlite3_bind_int64(statement, i, Int64(n)))
      case .null: try checked(sqlite3_bind_null(statement, i))
      }
    }
    while true {
      let rc = sqlite3_step(statement)
      if rc == SQLITE_DONE { return }
      guard rc == SQLITE_ROW else {
        try checked(rc)
        throw Self.inconsistent
      }
      try read(Row(statement: statement))
    }
  }

  func run(_ sql: String, _ values: [Value] = []) throws { try rows(sql, values) { _ in } }
  func integer(_ sql: String) throws -> Int {
    var result: Int?
    try rows(sql) { result = $0.int(0) }
    guard let result else { throw Self.inconsistent }
    return result
  }

  private func createSchema() throws {
    try exec(
      """
      PRAGMA application_id=\(Self.applicationID); PRAGMA user_version=1;
      CREATE TABLE metadata(id INTEGER PRIMARY KEY CHECK(id=1), profile TEXT NOT NULL,
        saved_at REAL NOT NULL, generation INTEGER NOT NULL, logical_bytes INTEGER NOT NULL) STRICT;
      CREATE TABLE workspaces(id TEXT PRIMARY KEY, summary BLOB NOT NULL, core BLOB NOT NULL,
        hot INTEGER NOT NULL, connection_id TEXT, expires_at REAL, drafts_present INTEGER NOT NULL) STRICT;
      CREATE INDEX owner_leases ON workspaces(connection_id) WHERE connection_id IS NOT NULL;
      CREATE TABLE leases(connection_id TEXT PRIMARY KEY, expires_at REAL NOT NULL) STRICT, WITHOUT ROWID;
      CREATE TABLE workspace_entries(workspace_id TEXT REFERENCES workspaces ON DELETE CASCADE,
        kind TEXT, key TEXT, payload BLOB NOT NULL, PRIMARY KEY(workspace_id,kind,key)) STRICT, WITHOUT ROWID;
      CREATE TABLE notes(workspace_id TEXT REFERENCES workspaces ON DELETE CASCADE, id TEXT,
        position INTEGER NOT NULL, payload BLOB NOT NULL, PRIMARY KEY(workspace_id,id)) STRICT, WITHOUT ROWID;
      CREATE INDEX note_order ON notes(workspace_id,position);
      CREATE TABLE workspace_acks(workspace_id TEXT REFERENCES workspaces ON DELETE CASCADE,
        resource_id TEXT, revision TEXT, PRIMARY KEY(workspace_id,resource_id,revision)) STRICT, WITHOUT ROWID;
      CREATE TABLE batches(id TEXT PRIMARY KEY, workspace_id TEXT NOT NULL REFERENCES workspaces ON DELETE CASCADE,
        recipient TEXT NOT NULL, position INTEGER NOT NULL, payload BLOB NOT NULL, acks_present INTEGER NOT NULL) STRICT;
      CREATE INDEX batch_order ON batches(position);
      CREATE INDEX workspace_batches ON batches(workspace_id,position);
      CREATE INDEX recipient_batches ON batches(recipient,position);
      CREATE TABLE batch_acks(batch_id TEXT REFERENCES batches ON DELETE CASCADE,
        resource_id TEXT, revision TEXT, PRIMARY KEY(batch_id,resource_id,revision)) STRICT, WITHOUT ROWID;
      CREATE TABLE receipts(id TEXT PRIMARY KEY) STRICT, WITHOUT ROWID;
      CREATE TABLE requests(key TEXT PRIMARY KEY, payload BLOB NOT NULL) STRICT, WITHOUT ROWID;
      CREATE TABLE written(position INTEGER PRIMARY KEY, session TEXT NOT NULL, path TEXT NOT NULL, revision TEXT NOT NULL) STRICT;
      CREATE INDEX written_path ON written(path,session);
      CREATE TABLE submissions(key TEXT PRIMARY KEY, digest TEXT NOT NULL) STRICT, WITHOUT ROWID;
      """)
    // Account for key bytes as well as payloads. Updating one draft never scans other rows or
    // charges SQLite's page slack/free list against retained data. Cascades run the same triggers.
    let tables = [
      "workspaces": ["id", "summary", "core", "connection_id"], "leases": ["connection_id"],
      "workspace_entries": ["workspace_id", "kind", "key", "payload"],
      "notes": ["workspace_id", "id", "payload"],
      "workspace_acks": ["workspace_id", "resource_id", "revision"],
      "batches": ["id", "workspace_id", "recipient", "payload"],
      "batch_acks": ["batch_id", "resource_id", "revision"],
      "receipts": ["id"], "requests": ["key", "payload"],
      "written": ["session", "path", "revision"], "submissions": ["key", "digest"],
    ]
    for (table, columns) in tables {
      func size(_ row: String) -> String {
        (["1"] + columns.map { "coalesce(length(CAST(\(row).\($0) AS BLOB)),0)" }).joined(
          separator: "+")
      }
      let new = size("NEW")
      let old = size("OLD")
      for (verb, delta) in [
        ("INSERT", "+(\(new))"), ("DELETE", "-(\(old))"),
        ("UPDATE OF " + columns.joined(separator: ","), "+(\(new))-(\(old))"),
      ] {
        let name = verb.split(separator: " ")[0]
        try exec(
          """
          CREATE TRIGGER count_\(table)_\(name) AFTER \(verb) ON \(table) BEGIN
            UPDATE metadata SET logical_bytes=logical_bytes\(delta) WHERE id=1;
          END;
          """)
      }
    }
  }
}
