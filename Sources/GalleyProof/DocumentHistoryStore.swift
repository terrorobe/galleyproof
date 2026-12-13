import CryptoKit
import Foundation

private struct PersistedDocumentHistory: Codable, Equatable {
  let schemaVersion: Int
  let filePath: String
  var versions: [PersistedDocumentVersion]
}

private struct PersistedDocumentVersion: Codable, Equatable {
  let number: Int
  let capturedAt: Date
  let data: Data
  let isSyntheticBaseline: Bool

  init(_ version: DocumentVersion) {
    number = version.number
    capturedAt = version.capturedAt
    data = version.data
    isSyntheticBaseline = version.isSyntheticBaseline
  }

  var documentVersion: DocumentVersion {
    DocumentVersion(
      number: number,
      capturedAt: capturedAt,
      data: data,
      isSyntheticBaseline: isSyntheticBaseline
    )
  }
}

private struct PendingHistoryMove: Codable {
  let destinationPath: String
  // A digest binds the prepared copy to the source; commitment permits only source cleanup.
  var sourceDigest: String?
  var destinationCommitted = false
}

@MainActor
final class DocumentHistoryStore {
  nonisolated static let defaultRetentionInterval: TimeInterval = 30 * 24 * 60 * 60
  nonisolated static let defaultMaximumVersionCount = 20

  let retentionInterval: TimeInterval
  let maximumVersionCount: Int

  private let directoryURL: URL
  private let fileManager: FileManager
  private let encoder: PropertyListEncoder
  private let decoder = PropertyListDecoder()
  private let writeData: (Data, URL) throws -> Void
  private var pendingMoves: [String: PendingHistoryMove] = [:]
  private var pendingMovesNeedSave = false
  private var pendingMovesReadable = true

  init(
    directoryURL: URL = DocumentHistoryStore.defaultDirectoryURL,
    retentionInterval: TimeInterval = DocumentHistoryStore.defaultRetentionInterval,
    maximumVersionCount: Int = DocumentHistoryStore.defaultMaximumVersionCount,
    fileManager: FileManager = .default,
    writeData: @escaping (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }
  ) {
    self.directoryURL = directoryURL
    self.retentionInterval = retentionInterval
    self.maximumVersionCount = max(1, maximumVersionCount)
    self.fileManager = fileManager
    self.writeData = writeData
    encoder = PropertyListEncoder()
    encoder.outputFormat = .binary
    if fileManager.fileExists(atPath: pendingMovesURL.path) {
      if let data = try? Data(contentsOf: pendingMovesURL) {
        if let restored = try? decoder.decode([String: PendingHistoryMove].self, from: data) {
          pendingMoves = restored
        } else if let legacy = try? decoder.decode([String: String].self, from: data) {
          pendingMoves = legacy.mapValues { PendingHistoryMove(destinationPath: $0) }
        } else {
          pendingMovesReadable = false
        }
      } else {
        pendingMovesReadable = false
      }
    }
  }

  func load(for fileURL: URL) -> [DocumentVersion]? {
    let canonicalURL = fileURL.canonicalFileURL
    guard
      let data = try? Data(contentsOf: historyURL(for: canonicalURL)),
      let history = try? decoder.decode(PersistedDocumentHistory.self, from: data),
      history.schemaVersion == 1,
      history.filePath == canonicalURL.path,
      !history.versions.isEmpty
    else { return nil }

    return history.versions.map(\.documentVersion)
  }

  @discardableResult
  func save(_ versions: [DocumentVersion], for fileURL: URL) -> Bool {
    let canonicalURL = fileURL.canonicalFileURL
    guard flushPendingMoves(), commitPendingCopies(to: canonicalURL.path) else { return false }
    let retainedVersions = Array(versions.suffix(maximumVersionCount))
    let destination = historyURL(for: canonicalURL)
    guard !retainedVersions.isEmpty else {
      guard fileManager.fileExists(atPath: destination.path) else { return true }
      do {
        try fileManager.removeItem(at: destination)
        return true
      } catch {
        return false
      }
    }

    let history = PersistedDocumentHistory(
      schemaVersion: 1,
      filePath: canonicalURL.path,
      versions: retainedVersions.map(PersistedDocumentVersion.init)
    )
    return write(history, to: destination)
  }

  @discardableResult
  func moveHistory(from oldURL: URL, to newURL: URL) -> Bool {
    let oldCanonicalURL = oldURL.canonicalFileURL
    let newCanonicalURL = newURL.canonicalFileURL
    guard oldCanonicalURL != newCanonicalURL else { return true }
    guard flushPendingMoves(), commitPendingCopies(to: oldCanonicalURL.path) else { return false }
    if let move = pendingMoves[oldCanonicalURL.path] {
      guard move.destinationPath == newCanonicalURL.path else { return false }
    } else {
      guard fileManager.fileExists(atPath: historyURL(for: oldCanonicalURL).path) else {
        return true
      }
      pendingMoves[oldCanonicalURL.path] = PendingHistoryMove(
        destinationPath: newCanonicalURL.path)
      pendingMovesNeedSave = true
      guard flushPendingMoves() else { return false }
    }
    return performMoveHistory(from: oldCanonicalURL.path)
  }

  func retryPendingMoves() {
    guard flushPendingMoves() else { return }
    for oldPath in Array(pendingMoves.keys) {
      _ = performMoveHistory(from: oldPath)
      guard !pendingMovesNeedSave else { return }
    }
  }

  func pruneExpiredHistory(referenceDate: Date = Date()) {
    guard flushPendingMoves() else { return }
    // Sources are recovery evidence. Uncommitted destinations must remain comparable to them.
    let protectedPaths = Set(pendingMoves.keys).union(
      pendingMoves.values.filter { !$0.destinationCommitted }.map(\.destinationPath))
    guard
      let historyURLs = try? fileManager.contentsOfDirectory(
        at: directoryURL,
        includingPropertiesForKeys: nil,
        options: [.skipsHiddenFiles]
      )
    else { return }

    let cutoff = referenceDate.addingTimeInterval(-retentionInterval)
    for historyURL in historyURLs where historyURL.pathExtension == "plist" {
      guard
        let data = try? Data(contentsOf: historyURL),
        var history = try? decoder.decode(PersistedDocumentHistory.self, from: data),
        history.schemaVersion == 1,
        !protectedPaths.contains(history.filePath)
      else { continue }

      let originalCount = history.versions.count
      history.versions = Array(
        history.versions
          .filter { $0.capturedAt >= cutoff }
          .suffix(maximumVersionCount)
      )
      if history.versions.isEmpty {
        try? fileManager.removeItem(at: historyURL)
      } else if history.versions.count != originalCount {
        _ = write(history, to: historyURL)
      }
    }
  }

  private func commitPendingCopies(to path: String) -> Bool {
    // Neither a save nor another move may erase the exact-copy evidence before commitment.
    for (oldPath, move) in Array(pendingMoves)
    where move.destinationPath == path && !move.destinationCommitted {
      _ = performMoveHistory(from: oldPath)
      guard !pendingMovesNeedSave,
        pendingMoves[oldPath] == nil || pendingMoves[oldPath]?.destinationCommitted == true
      else { return false }
    }
    return true
  }

  private func performMoveHistory(from oldPath: String) -> Bool {
    guard var move = pendingMoves[oldPath], !pendingMovesNeedSave else { return false }
    let oldHistoryURL = historyURL(for: URL(fileURLWithPath: oldPath))
    let destination = historyURL(for: URL(fileURLWithPath: move.destinationPath))
    if fileManager.fileExists(atPath: oldHistoryURL.path) {
      guard let sourceData = try? Data(contentsOf: oldHistoryURL) else { return false }
      let sourceDigest = Self.digest(sourceData)
      if !move.destinationCommitted {
        guard
          let sourceHistory = try? decoder.decode(PersistedDocumentHistory.self, from: sourceData),
          sourceHistory.schemaVersion == 1, sourceHistory.filePath == oldPath,
          !sourceHistory.versions.isEmpty
        else { return false }
        let history = PersistedDocumentHistory(
          schemaVersion: sourceHistory.schemaVersion, filePath: move.destinationPath,
          versions: sourceHistory.versions)
        if move.sourceDigest == nil {
          // Legacy/unprepared intents cannot establish ownership of an existing destination.
          guard !fileManager.fileExists(atPath: destination.path) else { return false }
          move.sourceDigest = sourceDigest
          guard record(move, from: oldPath) else { return false }
        }
        guard move.sourceDigest == sourceDigest else { return false }
        if fileManager.fileExists(atPath: destination.path) {
          // Recover a copy committed before its journal update, without merging or renumbering.
          guard let data = try? Data(contentsOf: destination),
            let copied = try? decoder.decode(PersistedDocumentHistory.self, from: data),
            copied == history
          else { return false }
          do {
            try fileManager.setAttributes(
              [.posixPermissions: 0o600], ofItemAtPath: destination.path)
          } catch {
            return false
          }
        } else {
          guard write(history, to: destination) else { return false }
        }
        move.destinationCommitted = true
        guard record(move, from: oldPath) else { return false }
      }
      // A committed move never writes the destination again, even if it is now empty or absent.
      // A reused/changed source is not ours to delete.
      guard move.sourceDigest == sourceDigest else { return false }
      do {
        try fileManager.removeItem(at: oldHistoryURL)
      } catch {
        return false
      }
    }
    pendingMoves.removeValue(forKey: oldPath)
    pendingMovesNeedSave = true
    return flushPendingMoves()
  }

  private func record(_ move: PendingHistoryMove, from oldPath: String) -> Bool {
    pendingMoves[oldPath] = move
    pendingMovesNeedSave = true
    return flushPendingMoves()
  }

  private func flushPendingMoves() -> Bool {
    guard pendingMovesReadable else { return false }
    guard pendingMovesNeedSave else { return true }
    if pendingMoves.isEmpty {
      do {
        if fileManager.fileExists(atPath: pendingMovesURL.path) {
          try fileManager.removeItem(at: pendingMovesURL)
        }
      } catch {
        return false
      }
    } else {
      guard let data = try? encoder.encode(pendingMoves), write(data, to: pendingMovesURL) else {
        return false
      }
    }
    // Keep an uncertain write's intended state in memory and gate further mutations on retry.
    // Rolling it back could regress an already committed journal after a write-then-error.
    pendingMovesNeedSave = false
    return true
  }

  private func write(_ history: PersistedDocumentHistory, to destination: URL) -> Bool {
    guard let data = try? encoder.encode(history) else { return false }
    return write(data, to: destination)
  }

  private func write(_ data: Data, to destination: URL) -> Bool {
    do {
      try fileManager.createDirectory(
        at: directoryURL,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
      )
      try fileManager.setAttributes(
        [.posixPermissions: 0o700],
        ofItemAtPath: directoryURL.path
      )
      try writeData(data, destination)
      try fileManager.setAttributes(
        [.posixPermissions: 0o600],
        ofItemAtPath: destination.path
      )
      return true
    } catch {
      return false
    }
  }

  private var pendingMovesURL: URL {
    directoryURL.appendingPathComponent("PendingMoves.plist")
  }

  private func historyURL(for fileURL: URL) -> URL {
    directoryURL.appendingPathComponent("\(Self.digest(Data(fileURL.path.utf8))).plist")
  }

  private static func digest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  private static var defaultDirectoryURL: URL {
    ViewerProfile.supportDirectory.appendingPathComponent("History", isDirectory: true)
  }
}
