import Foundation
import SQLite3

/// Inspect committed rows from a separate connection, including transactions that reside in a WAL.
/// Do not use database-file bytes as a proxy for the logical contents of the ledger.
struct ReviewDatabaseFixture {
  let url: URL

  typealias Rows = [String: [[Data?]]]

  func rows() throws -> Rows {
    try withConnection(flags: SQLITE_OPEN_READONLY) { db in
      // Pin the same committed snapshot for every table until this connection closes.
      guard sqlite3_exec(db, "BEGIN", nil, nil, nil) == SQLITE_OK else { throw error(db) }
      let names = try query("SELECT name FROM sqlite_schema WHERE type = 'table'", on: db)
      var result: Rows = [:]
      for row in names {
        let name = String(decoding: row[0]!, as: UTF8.self)
        let escaped = name.replacingOccurrences(of: "\"", with: "\"\"")
        result[name] = try query("SELECT * FROM \"\(escaped)\"", on: db)
      }
      return result
    }
  }

  func integer(_ sql: String) throws -> Int {
    try withConnection(flags: SQLITE_OPEN_READONLY) { db in
      let values = try query(sql, on: db)
      guard values.count == 1, values[0].count == 1, let bytes = values[0][0],
        let value = Int(String(decoding: bytes, as: UTF8.self))
      else { throw NSError(domain: "ReviewDatabaseFixture: expected one integer", code: 1) }
      return value
    }
  }

  /// Mutate a temporary fixture directly, so load-failure tests do not depend on save accepting
  /// an invalid state. Deliberately do not create a database if the fixture path is wrong.
  func execute(_ sql: String) throws {
    try withConnection(flags: SQLITE_OPEN_READWRITE) { db in
      guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw error(db) }
    }
  }

  private func withConnection<T>(flags: Int32, _ body: (OpaquePointer) throws -> T) throws -> T {
    var connection: OpaquePointer?
    let status = sqlite3_open_v2(url.path, &connection, flags, nil)
    defer { sqlite3_close(connection) }
    guard status == SQLITE_OK, let connection else { throw error(connection) }
    return try body(connection)
  }

  private func query(_ sql: String, on db: OpaquePointer) throws -> [[Data?]] {
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw error(db) }
    defer { sqlite3_finalize(statement) }
    var rows: [[Data?]] = []
    while true {
      switch sqlite3_step(statement) {
      case SQLITE_ROW:
        rows.append(
          (0..<sqlite3_column_count(statement)).map { column in
            guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
            guard let bytes = sqlite3_column_blob(statement, column) else { return Data() }
            return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
          })
      case SQLITE_DONE: return rows
      default: throw error(db)
      }
    }
  }

  private func error(_ db: OpaquePointer?) -> NSError {
    NSError(
      domain: "ReviewDatabaseFixture", code: Int(sqlite3_errcode(db)),
      userInfo: [
        NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))
      ])
  }
}
