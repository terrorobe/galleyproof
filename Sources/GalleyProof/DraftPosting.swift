import CryptoKit
import Foundation

struct DraftPostingDescriptor: Codable, Equatable, Sendable {
  enum ArtifactKind: String, Codable, Sendable {
    case issue
    case pullRequest
  }

  enum ContentKind: String, Codable, Sendable {
    case body
    case issueComment
    case reviewComment
  }

  let repository: GitHubRepositoryContext
  let artifactKind: ArtifactKind
  let artifactNumber: Int?
  let contentKind: ContentKind
  let anchorCommentID: Int?

  static func parse(_ fileURL: URL) -> DraftPostingDescriptor? {
    guard fileURL.pathExtension.lowercased() == "md" else { return nil }
    let stem = fileURL.deletingPathExtension().lastPathComponent
    guard !stem.hasSuffix(".redraft") else { return nil }
    guard
      let identity = DraftFilenameIdentity.parse(
        fileURL,
        accepting: {
          $0.targetKind != .discussion
            && ($0.suffix.first.map(isContentSuffixComponent) ?? false)
        }),
      let suffix = identity.suffix.first
    else { return nil }
    let artifactKind: ArtifactKind
    switch identity.targetKind {
    case .issue: artifactKind = .issue
    case .pullRequest: artifactKind = .pullRequest
    case .discussion: return nil
    }
    let artifactNumber = identity.targetNumber
    let contentKind: ContentKind
    let anchorCommentID: Int?
    if suffix == "body", identity.suffix.count == 1 {
      contentKind = .body
      anchorCommentID = nil
    } else if artifactNumber != nil, suffix == "comment-initial" {
      contentKind = .issueComment
      anchorCommentID = nil
    } else if artifactNumber != nil,
      let commentID = numericSuffix(in: suffix, prefix: "comment-after-issuecomment-")
    {
      contentKind = .issueComment
      anchorCommentID = commentID
    } else if artifactNumber != nil,
      let commentID = numericSuffix(in: suffix, prefix: "reply-issuecomment-")
    {
      contentKind = .issueComment
      anchorCommentID = commentID
    } else if artifactNumber != nil,
      let commentID = numericSuffix(in: suffix, prefix: "reply-reviewcomment-")
    {
      contentKind = .reviewComment
      anchorCommentID = commentID
    } else {
      return nil
    }

    return DraftPostingDescriptor(
      repository: identity.repository,
      artifactKind: artifactKind,
      artifactNumber: artifactNumber,
      contentKind: contentKind,
      anchorCommentID: anchorCommentID
    )
  }

  var repositoryNameWithOwner: String {
    "\(repository.owner)/\(repository.repository)"
  }

  func isCompatibleRenameContinuation(of previous: DraftPostingDescriptor) -> Bool {
    guard repository == previous.repository,
      artifactKind == previous.artifactKind,
      contentKind == previous.contentKind,
      anchorCommentID == previous.anchorCommentID
    else { return false }
    if artifactNumber == previous.artifactNumber { return true }
    return contentKind == .body && previous.artifactNumber == nil && artifactNumber != nil
  }

  private static func isContentSuffixComponent(_ value: String) -> Bool {
    value == "body" || value == "comment-initial"
      || value.hasPrefix("comment-after-issuecomment-")
      || value.hasPrefix("reply-issuecomment-")
      || value.hasPrefix("reply-reviewcomment-")
  }

  private static func numericSuffix(in value: String, prefix: String) -> Int? {
    guard value.hasPrefix(prefix), let result = Int(value.dropFirst(prefix.count)), result > 0
    else { return nil }
    return result
  }
}

struct DraftPostingSnapshot: Codable, Equatable, Hashable, Sendable {
  let title: String?
  let body: String
  let fingerprint: String

  init(data: Data, descriptor: DraftPostingDescriptor) {
    let source = String(decoding: data, as: UTF8.self)
      .replacingOccurrences(of: "\r\n", with: "\n")
    if descriptor.contentKind == .body {
      if let newline = source.firstIndex(of: "\n") {
        let rawTitle = source[..<newline].trimmingCharacters(in: .whitespaces)
        var body = source[source.index(after: newline)...]
        if body.first == "\n" { body = body.dropFirst() }
        self.init(title: rawTitle.isEmpty ? nil : rawTitle, body: String(body))
      } else {
        let rawTitle = source.trimmingCharacters(in: .whitespacesAndNewlines)
        self.init(title: rawTitle.isEmpty ? nil : rawTitle, body: "")
      }
    } else {
      self.init(title: nil, body: source)
    }
  }

  init(title: String?, body: String) {
    self.title = title?.trimmingCharacters(in: .whitespaces)
    var normalizedBody = body.replacingOccurrences(of: "\r\n", with: "\n")
    if normalizedBody.hasSuffix("\n") { normalizedBody.removeLast() }
    self.body = normalizedBody

    var fingerprintData = Data((self.title ?? "").utf8)
    fingerprintData.append(0)
    fingerprintData.append(Data(normalizedBody.utf8))
    fingerprint = SHA256.hash(data: fingerprintData)
      .map { String(format: "%02x", $0) }
      .joined()
  }
}

enum DraftPostingState: String, Codable, Equatable, Sendable {
  case checking
  case unposted
  case stale
  case upToDate
  case unableToVerify
}

struct DraftPostingStatus: Equatable, Sendable {
  let state: DraftPostingState
  let remoteURL: URL?
  let detail: String?
  let lastCheckedAt: Date?
  let nextCheckAt: Date?

  static let checking = DraftPostingStatus(
    state: .checking,
    remoteURL: nil,
    detail: nil,
    lastCheckedAt: nil,
    nextCheckAt: nil
  )
}

struct RemotePostingBinding: Codable, Equatable, Sendable {
  let htmlURL: String
  let apiURL: String
  let kind: DraftPostingDescriptor.ContentKind
}

struct RemotePostingCandidate: Equatable, Sendable {
  let repository: String
  let artifactKind: DraftPostingDescriptor.ArtifactKind
  let artifactNumber: Int
  let contentKind: DraftPostingDescriptor.ContentKind
  let author: String
  let title: String?
  let body: String
  let htmlURL: String
  let apiURL: String
  let databaseID: Int?
  let inReplyToID: Int?
  let createdAt: Date?

  var binding: RemotePostingBinding {
    RemotePostingBinding(htmlURL: htmlURL, apiURL: apiURL, kind: contentKind)
  }

  func snapshot() -> DraftPostingSnapshot {
    DraftPostingSnapshot(title: title, body: body)
  }
}
