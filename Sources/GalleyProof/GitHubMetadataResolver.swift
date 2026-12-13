import Foundation

struct GitHubRepositoryContext: Codable, Equatable, Sendable {
  let host: String
  let owner: String
  let repository: String
}

enum GitHubReferenceResource: String, Codable, Hashable, Sendable {
  case discussion
}

struct GitHubReference: Codable, Hashable, Sendable {
  let host: String
  let owner: String
  let repository: String
  let number: Int
  let resource: GitHubReferenceResource?

  init(
    host: String, owner: String, repository: String, number: Int,
    resource: GitHubReferenceResource? = nil
  ) {
    self.host = host
    self.owner = owner
    self.repository = repository
    self.number = number
    self.resource = resource
  }
}

struct GitHubReferenceMetadata: Codable, Equatable, Sendable {
  let reference: GitHubReference
  let title: String
  let url: String
  let kind: String
  let state: String
  let stateReason: String?
  let isDraft: Bool?
}

protocol GitHubMetadataResolving: Sendable {
  func resolve(_ references: [GitHubReference]) async -> [GitHubReferenceMetadata]
}

extension GitHubMetadataResolving {
  func resolve(_ references: [GitHubReference], for documentURL: URL) async
    -> [GitHubReferenceMetadata]
  {
    let draftHost = DraftRepositoryParser.repository(for: documentURL)?.host
    let allowed = references.filter { reference in
      let host = reference.host.lowercased()
      return host == "github.com" || host == draftHost
    }
    guard !allowed.isEmpty else { return [] }
    return await resolve(allowed)
  }
}

enum DraftRepositoryParser {
  static func repository(for fileURL: URL) -> GitHubRepositoryContext? {
    DraftFilenameIdentity.parse(fileURL)?.repository
  }
}

actor GitHubMetadataResolver: GitHubMetadataResolving {
  static let shared = GitHubMetadataResolver()

  private struct CacheEntry: Sendable {
    let metadata: GitHubReferenceMetadata
    let expiresAt: Date
  }

  private let executableURL: URL?
  private let cacheLifetime: TimeInterval
  private let commandTimeout: TimeInterval
  private var cache: [GitHubReference: CacheEntry] = [:]

  init(
    executableURL: URL? = GitHubMetadataResolver.findGHExecutable(),
    cacheLifetime: TimeInterval = 15 * 60,
    commandTimeout: TimeInterval = 12
  ) {
    self.executableURL = executableURL
    self.cacheLifetime = cacheLifetime
    self.commandTimeout = commandTimeout
  }

  func resolve(_ references: [GitHubReference]) async -> [GitHubReferenceMetadata] {
    guard let executableURL else { return [] }
    let uniqueReferences = Array(Set(references)).sorted {
      ($0.host, $0.owner, $0.repository, $0.number, $0.resource?.rawValue ?? "")
        < ($1.host, $1.owner, $1.repository, $1.number, $1.resource?.rawValue ?? "")
    }
    let now = Date()
    cache = cache.filter { $0.value.expiresAt > now }

    var resolved: [GitHubReferenceMetadata] = []
    var missing: [GitHubReference] = []
    for reference in uniqueReferences {
      if let entry = cache[reference] {
        resolved.append(entry.metadata)
      } else {
        missing.append(reference)
      }
    }

    for group in Dictionary(grouping: missing, by: \.host) {
      guard !Task.isCancelled else { return resolved }
      let host = group.key
      let referencesForHost = group.value
      guard
        let result = try? await OwnedSubprocess.run(
          executableURL: executableURL,
          arguments: Self.arguments(host: host, references: referencesForHost),
          limits: .init(timeout: commandTimeout)
        )
      else { continue }

      // GraphQL can return usable partial data with a nonzero command exit status.
      let fetched = Self.parseResponse(result.stdout, references: referencesForHost)
      for metadata in fetched {
        cache[metadata.reference] = CacheEntry(
          metadata: metadata,
          expiresAt: now.addingTimeInterval(cacheLifetime)
        )
      }
      resolved.append(contentsOf: fetched)
    }

    return resolved
  }

  nonisolated static func findGHExecutable(
    environment: [String: String] = ProcessInfo.processInfo.environment,
    fileManager: FileManager = .default
  ) -> URL? {
    var candidates: [String] = []
    if let override = environment["GALLEY_GH_PATH"] {
      candidates.append(override)
    }
    if let path = environment["PATH"] {
      candidates.append(contentsOf: path.split(separator: ":").map { "\($0)/gh" })
    }
    candidates.append(contentsOf: ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"])

    for candidate in candidates where fileManager.isExecutableFile(atPath: candidate) {
      return URL(fileURLWithPath: candidate)
    }
    return nil
  }

  private static func arguments(host: String, references: [GitHubReference]) -> [String] {
    ["api", "graphql", "--hostname", host, "-f", "query=\(query(references))"]
  }

  private static func query(_ references: [GitHubReference]) -> String {
    let fields = references.enumerated().map { index, reference in
      let item =
        reference.resource == .discussion
        ? "discussion(number: \(reference.number)) { __typename title url closedAt }"
        : """
        issueOrPullRequest(number: \(reference.number)) {
          __typename
          ... on Issue { title url state stateReason }
          ... on PullRequest { title url state isDraft }
        }
        """
      return """
          ref\(index): repository(owner: \(graphQLString(reference.owner)), name: \(graphQLString(reference.repository))) {
            item: \(item)
          }
        """
    }
    return "query {\n\(fields.joined(separator: "\n"))\n}"
  }

  private static func graphQLString(_ value: String) -> String {
    guard
      let data = try? JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed),
      let encoded = String(data: data, encoding: .utf8)
    else { return "\"\"" }
    return encoded
  }

  private static func parseResponse(
    _ data: Data,
    references: [GitHubReference]
  ) -> [GitHubReferenceMetadata] {
    guard
      let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let responseData = root["data"] as? [String: Any]
    else { return [] }

    return references.enumerated().compactMap { index, reference in
      guard
        let repository = responseData["ref\(index)"] as? [String: Any],
        let item = repository["item"] as? [String: Any],
        let title = item["title"] as? String,
        let url = item["url"] as? String,
        let typeName = item["__typename"] as? String
      else { return nil }
      let kind: String
      let state: String
      switch typeName {
      case "PullRequest", "Issue":
        guard reference.resource == nil, let value = item["state"] as? String else { return nil }
        kind = typeName == "Issue" ? "Issue" : "Pull request"
        state = value
      case "Discussion":
        guard reference.resource == .discussion else { return nil }
        kind = "Discussion"
        state = item["closedAt"] as? String == nil ? "OPEN" : "CLOSED"
      default: return nil
      }
      return GitHubReferenceMetadata(
        reference: reference,
        title: title,
        url: url,
        kind: kind,
        state: state,
        stateReason: item["stateReason"] as? String,
        isDraft: item["isDraft"] as? Bool
      )
    }
  }
}
