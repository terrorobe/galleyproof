import Foundation

struct PersistedDocumentPostingState: Codable, Sendable {
  var binding: RemotePostingBinding?
  var matchedFingerprint: String?
  var state: DraftPostingState
  var firstObservedAt: Date
  var hotUntil: Date?
  var nextFallbackAt: Date?
  var upToDateSince: Date?
  var staleSince: Date?
  var lastCheckedAt: Date?
  var lastFocusedAt: Date?
  var deselectedAt: Date?
  var detail: String?
}

struct PersistedHostPostingState: Codable, Sendable {
  var login: String?
  var etag: String?
  var minimumPollInterval: TimeInterval
  var consecutiveFailures: Int?
  var retryNotBefore: Date?
  var lastFeedCheckAt: Date?
  var nextFeedCheckAt: Date?
}

private struct PersistedPostingState: Codable {
  let schemaVersion: Int
  var documents: [String: PersistedDocumentPostingState]
  var hosts: [String: PersistedHostPostingState]
}

@MainActor
final class PostingStateStore {
  private let fileURL: URL
  private let fileManager: FileManager
  private let encoder: PropertyListEncoder
  private let decoder = PropertyListDecoder()

  init(
    fileURL: URL = PostingStateStore.defaultFileURL,
    fileManager: FileManager = .default
  ) {
    self.fileURL = fileURL
    self.fileManager = fileManager
    encoder = PropertyListEncoder()
    encoder.outputFormat = .binary
  }

  func load() -> (
    documents: [String: PersistedDocumentPostingState],
    hosts: [String: PersistedHostPostingState]
  ) {
    guard
      let data = try? Data(contentsOf: fileURL),
      let state = try? decoder.decode(PersistedPostingState.self, from: data),
      state.schemaVersion == 1
    else { return ([:], [:]) }
    return (state.documents, state.hosts)
  }

  func save(
    documents: [String: PersistedDocumentPostingState],
    hosts: [String: PersistedHostPostingState]
  ) {
    let state = PersistedPostingState(
      schemaVersion: 1,
      documents: documents,
      hosts: hosts
    )
    guard let data = try? encoder.encode(state) else { return }
    do {
      let directory = fileURL.deletingLastPathComponent()
      try fileManager.createDirectory(
        at: directory,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
      )
      try fileManager.setAttributes(
        [.posixPermissions: 0o700],
        ofItemAtPath: directory.path
      )
      try data.write(to: fileURL, options: .atomic)
      try fileManager.setAttributes(
        [.posixPermissions: 0o600],
        ofItemAtPath: fileURL.path
      )
    } catch {
      return
    }
  }

  private static var defaultFileURL: URL {
    ViewerProfile.supportDirectory.appendingPathComponent("PostingState.plist")
  }
}
