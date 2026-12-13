import Foundation

struct GitHubPostingAPIRequestError: LocalizedError, Sendable {
  let status: Int
  let retryAfter: TimeInterval?
  let minimumPollInterval: TimeInterval?

  var errorDescription: String? {
    "GitHub API returned HTTP \(status)."
  }
}

struct GitHubActivityFeed: Sendable {
  let candidates: [RemotePostingCandidate]
  let etag: String?
  let minimumPollInterval: TimeInterval
}

protocol GitHubPostingAPIProtocol: Sendable {
  func authenticatedLogin(host: String) async throws -> String
  func activityFeed(host: String, login: String, etag: String?) async throws
    -> GitHubActivityFeed
  func fetch(
    binding: RemotePostingBinding,
    descriptor: DraftPostingDescriptor
  ) async throws -> RemotePostingCandidate?
  func fetchNumbered(_ descriptor: DraftPostingDescriptor) async throws
    -> RemotePostingCandidate?
  func discover(
    _ descriptor: DraftPostingDescriptor,
    login: String,
    since: Date
  ) async throws -> [RemotePostingCandidate]
}

actor GitHubPostingAPI: GitHubPostingAPIProtocol {
  private enum APIError: Error {
    case executableUnavailable
    case invalidResponse
    case commandFailed
    case timedOut
  }

  private let executableURL: URL?
  private let commandTimeout: TimeInterval
  private var anchorDates: [String: Date] = [:]

  init(
    executableURL: URL? = GitHubMetadataResolver.findGHExecutable(),
    commandTimeout: TimeInterval = 12
  ) {
    self.executableURL = executableURL
    self.commandTimeout = commandTimeout
  }

  func authenticatedLogin(host: String) async throws -> String {
    let value = try await json(
      host: host,
      arguments: ["api", "--hostname", host, "/user"]
    )
    guard let user = value as? [String: Any], let login = user["login"] as? String else {
      throw APIError.invalidResponse
    }
    return login
  }

  func activityFeed(
    host: String,
    login: String,
    etag: String?
  ) async throws -> GitHubActivityFeed {
    var arguments = [
      "api", "--hostname", host, "--include",
      "-H", "Accept: application/vnd.github+json",
    ]
    if let etag {
      arguments += ["-H", "If-None-Match: \(etag)"]
    }
    arguments.append("/users/\(login)/events?per_page=100")
    let data = try await run(arguments, allowNonZeroExit: true)
    let response = try Self.parseIncludedResponse(data)
    let interval = TimeInterval(response.headers["x-poll-interval"] ?? "60") ?? 60
    guard response.status == 200 else {
      if response.status == 304 {
        return GitHubActivityFeed(
          candidates: [],
          etag: response.headers["etag"] ?? etag,
          minimumPollInterval: interval
        )
      }
      throw Self.requestError(for: response)
    }

    guard var events = try JSONSerialization.jsonObject(with: response.body) as? [[String: Any]]
    else { throw APIError.invalidResponse }
    if events.count == 100 {
      for page in 2...3 {
        let value = try await json(
          host: host,
          arguments: [
            "api", "--hostname", host,
            "/users/\(login)/events?per_page=100&page=\(page)",
          ]
        )
        guard let pageEvents = value as? [[String: Any]] else {
          throw APIError.invalidResponse
        }
        events.append(contentsOf: pageEvents)
        if pageEvents.count < 100 { break }
      }
    }
    var candidates = events.compactMap(Self.candidate(fromEvent:))
    for event in events {
      guard Self.candidate(fromEvent: event) == nil,
        let target = Self.minimalPullRequestTarget(fromEvent: event)
      else { continue }
      let value = try await json(
        host: host,
        arguments: [
          "api", "--hostname", host,
          "/repos/\(target.repository)/issues/\(target.number)",
        ]
      )
      guard let object = value as? [String: Any],
        let candidate = Self.candidate(
          from: object,
          repository: target.repository,
          artifactKind: .pullRequest,
          artifactNumber: target.number,
          contentKind: .body
        )
      else { continue }
      candidates.append(candidate)
    }
    return GitHubActivityFeed(
      candidates: candidates,
      etag: response.headers["etag"] ?? etag,
      minimumPollInterval: interval
    )
  }

  func fetch(
    binding: RemotePostingBinding,
    descriptor: DraftPostingDescriptor
  ) async throws -> RemotePostingCandidate? {
    let value = try await json(
      host: descriptor.repository.host,
      arguments: ["api", "--hostname", descriptor.repository.host, binding.apiURL]
    )
    guard let object = value as? [String: Any] else { throw APIError.invalidResponse }
    return Self.candidate(
      from: object,
      repository: descriptor.repositoryNameWithOwner,
      artifactKind: descriptor.artifactKind,
      artifactNumber: descriptor.artifactNumber ?? Self.artifactNumber(from: object),
      contentKind: binding.kind
    )
  }

  func fetchNumbered(_ descriptor: DraftPostingDescriptor) async throws
    -> RemotePostingCandidate?
  {
    guard descriptor.contentKind == .body, let number = descriptor.artifactNumber else {
      return nil
    }
    let endpoint = "/repos/\(descriptor.repositoryNameWithOwner)/issues/\(number)"
    let value = try await json(
      host: descriptor.repository.host,
      arguments: ["api", "--hostname", descriptor.repository.host, endpoint]
    )
    guard let object = value as? [String: Any] else { throw APIError.invalidResponse }
    let actualKind: DraftPostingDescriptor.ArtifactKind =
      object["pull_request"] == nil ? .issue : .pullRequest
    guard actualKind == descriptor.artifactKind else { return nil }
    return Self.candidate(
      from: object,
      repository: descriptor.repositoryNameWithOwner,
      artifactKind: actualKind,
      artifactNumber: number,
      contentKind: .body
    )
  }

  func discover(
    _ descriptor: DraftPostingDescriptor,
    login: String,
    since: Date
  ) async throws -> [RemotePostingCandidate] {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    let timestamp =
      formatter.string(from: since)
      .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
    let endpoint: String
    switch descriptor.contentKind {
    case .body:
      endpoint =
        "/repos/\(descriptor.repositoryNameWithOwner)/issues?state=all&creator=\(login)&since=\(timestamp)&per_page=100"
    case .issueComment:
      guard let number = descriptor.artifactNumber else { return [] }
      endpoint =
        "/repos/\(descriptor.repositoryNameWithOwner)/issues/\(number)/comments?since=\(timestamp)&per_page=100"
    case .reviewComment:
      guard let number = descriptor.artifactNumber else { return [] }
      endpoint =
        "/repos/\(descriptor.repositoryNameWithOwner)/pulls/\(number)/comments?since=\(timestamp)&per_page=100"
    }

    let pages = try await paginatedJSON(host: descriptor.repository.host, endpoint: endpoint)
    let candidates = pages.compactMap { object in
      let kind: DraftPostingDescriptor.ArtifactKind
      if descriptor.contentKind == .body {
        kind = object["pull_request"] == nil ? .issue : .pullRequest
      } else {
        kind = descriptor.artifactKind
      }
      return Self.candidate(
        from: object,
        repository: descriptor.repositoryNameWithOwner,
        artifactKind: kind,
        artifactNumber: descriptor.artifactNumber ?? Self.artifactNumber(from: object),
        contentKind: descriptor.contentKind
      )
    }
    guard let anchorCommentID = descriptor.anchorCommentID else { return candidates }
    switch descriptor.contentKind {
    case .reviewComment:
      return candidates.filter { $0.inReplyToID == anchorCommentID }
    case .issueComment:
      let createdAt = try await anchorDate(
        commentID: anchorCommentID,
        descriptor: descriptor
      )
      return candidates.filter {
        $0.databaseID != anchorCommentID
          && ($0.createdAt.map { $0 >= createdAt } ?? false)
      }
    case .body:
      return candidates
    }
  }

  private func anchorDate(
    commentID: Int,
    descriptor: DraftPostingDescriptor
  ) async throws -> Date {
    let key = "\(descriptor.repository.host):\(descriptor.contentKind.rawValue):\(commentID)"
    if let cached = anchorDates[key] { return cached }
    let endpoint: String
    switch descriptor.contentKind {
    case .issueComment:
      endpoint = "/repos/\(descriptor.repositoryNameWithOwner)/issues/comments/\(commentID)"
    case .reviewComment:
      endpoint = "/repos/\(descriptor.repositoryNameWithOwner)/pulls/comments/\(commentID)"
    case .body:
      throw APIError.invalidResponse
    }
    let value = try await json(
      host: descriptor.repository.host,
      arguments: ["api", "--hostname", descriptor.repository.host, endpoint]
    )
    guard let object = value as? [String: Any],
      let timestamp = object["created_at"] as? String,
      let date = Self.parseDate(timestamp)
    else { throw APIError.invalidResponse }
    anchorDates[key] = date
    return date
  }

  private func json(host: String, arguments: [String]) async throws -> Any {
    var includedArguments = arguments
    guard includedArguments.first == "api" else { throw APIError.invalidResponse }
    includedArguments.insert("--include", at: 1)
    let data = try await run(includedArguments, allowNonZeroExit: true)
    let response = try Self.parseIncludedResponse(data)
    guard response.status == 200 else { throw Self.requestError(for: response) }
    return try JSONSerialization.jsonObject(with: response.body)
  }

  private func paginatedJSON(host: String, endpoint: String) async throws -> [[String: Any]] {
    var result: [[String: Any]] = []
    var page = 1
    while true {
      let separator = endpoint.contains("?") ? "&" : "?"
      let value = try await json(
        host: host,
        arguments: [
          "api", "--hostname", host, "\(endpoint)\(separator)page=\(page)",
        ]
      )
      guard let objects = value as? [[String: Any]] else {
        throw APIError.invalidResponse
      }
      result.append(contentsOf: objects)
      guard objects.count == 100 else { return result }
      page += 1
    }
  }

  private func run(
    _ arguments: [String],
    allowNonZeroExit: Bool = false
  ) async throws -> Data {
    guard let executableURL else { throw APIError.executableUnavailable }
    let result: OwnedSubprocess.Result
    do {
      result = try await OwnedSubprocess.run(
        executableURL: executableURL, arguments: arguments,
        limits: .init(timeout: commandTimeout))
    } catch OwnedSubprocess.Failure.timedOut {
      throw APIError.timedOut
    } catch OwnedSubprocess.Failure.outputLimitExceeded {
      throw APIError.commandFailed
    }
    guard allowNonZeroExit || result.exitStatus == 0 else {
      throw APIError.commandFailed
    }
    return result.stdout
  }

  private static func parseIncludedResponse(_ data: Data) throws -> (
    status: Int, headers: [String: String], body: Data
  ) {
    let separators = [Data("\r\n\r\n".utf8), Data("\n\n".utf8)]
    guard
      let separator = separators.first(where: { data.range(of: $0) != nil }),
      let range = data.range(of: separator),
      let headerText = String(data: data[..<range.lowerBound], encoding: .utf8),
      let statusLine = headerText.split(whereSeparator: \Character.isNewline).first,
      let status = Int(statusLine.split(separator: " ").dropFirst().first ?? "")
    else { throw APIError.invalidResponse }

    var headers: [String: String] = [:]
    for line in headerText.split(whereSeparator: \Character.isNewline).dropFirst() {
      guard let colon = line.firstIndex(of: ":") else { continue }
      headers[String(line[..<colon]).lowercased()] = String(line[line.index(after: colon)...])
        .trimmingCharacters(in: .whitespaces)
    }
    return (status, headers, Data(data[range.upperBound...]))
  }

  private static func requestError(
    for response: (status: Int, headers: [String: String], body: Data)
  ) -> GitHubPostingAPIRequestError {
    let retryAfter = response.headers["retry-after"].flatMap(TimeInterval.init)
    // GitHub includes the reset timestamp even on ordinary errors with quota remaining.
    let rateLimitDelay: TimeInterval? =
      if response.headers["x-ratelimit-remaining"] == "0",
        let reset = response.headers["x-ratelimit-reset"].flatMap(TimeInterval.init)
      {
        reset - Date().timeIntervalSince1970
      } else {
        nil
      }
    return GitHubPostingAPIRequestError(
      status: response.status,
      retryAfter: [retryAfter, rateLimitDelay].compactMap { $0 }.filter { $0.isFinite && $0 > 0 }
        .max(),
      minimumPollInterval: response.headers["x-poll-interval"].flatMap(TimeInterval.init)
    )
  }

  private static func minimalPullRequestTarget(
    fromEvent event: [String: Any]
  ) -> (repository: String, number: Int)? {
    guard event["type"] as? String == "PullRequestEvent",
      let repository = (event["repo"] as? [String: Any])?["name"] as? String,
      let payload = event["payload"] as? [String: Any],
      let action = payload["action"] as? String,
      action == "opened" || action == "edited",
      let pullRequest = payload["pull_request"] as? [String: Any],
      let number = artifactNumber(from: pullRequest) ?? payload["number"] as? Int
    else { return nil }
    return (repository, number)
  }

  private static func candidate(fromEvent event: [String: Any]) -> RemotePostingCandidate? {
    guard
      let type = event["type"] as? String,
      let repository = (event["repo"] as? [String: Any])?["name"] as? String,
      let payload = event["payload"] as? [String: Any]
    else { return nil }

    let action = payload["action"] as? String
    switch type {
    case "IssuesEvent":
      guard action == "opened" || action == "edited",
        let issue = payload["issue"] as? [String: Any]
      else { return nil }
      return candidate(
        from: issue,
        repository: repository,
        artifactKind: issue["pull_request"] == nil ? .issue : .pullRequest,
        artifactNumber: artifactNumber(from: issue),
        contentKind: .body
      )
    case "PullRequestEvent":
      guard action == "opened" || action == "edited",
        let pullRequest = payload["pull_request"] as? [String: Any]
      else { return nil }
      return candidate(
        from: pullRequest,
        repository: repository,
        artifactKind: .pullRequest,
        artifactNumber: artifactNumber(from: pullRequest) ?? payload["number"] as? Int,
        contentKind: .body
      )
    case "IssueCommentEvent":
      guard
        action == "created" || action == "edited",
        let issue = payload["issue"] as? [String: Any],
        let comment = payload["comment"] as? [String: Any]
      else { return nil }
      return candidate(
        from: comment,
        repository: repository,
        artifactKind: issue["pull_request"] == nil ? .issue : .pullRequest,
        artifactNumber: artifactNumber(from: issue),
        contentKind: .issueComment
      )
    case "PullRequestReviewCommentEvent":
      guard action == "created" || action == "edited",
        let comment = payload["comment"] as? [String: Any]
      else { return nil }
      let pullRequest = payload["pull_request"] as? [String: Any]
      return candidate(
        from: comment,
        repository: repository,
        artifactKind: .pullRequest,
        artifactNumber: pullRequest.flatMap(artifactNumber(from:))
          ?? artifactNumber(from: comment),
        contentKind: .reviewComment
      )
    default:
      return nil
    }
  }

  private static func candidate(
    from object: [String: Any],
    repository: String,
    artifactKind: DraftPostingDescriptor.ArtifactKind,
    artifactNumber: Int?,
    contentKind: DraftPostingDescriptor.ContentKind
  ) -> RemotePostingCandidate? {
    guard
      let artifactNumber,
      let author = (object["user"] as? [String: Any])?["login"] as? String,
      let htmlURL = object["html_url"] as? String,
      let apiURL = object["url"] as? String
    else { return nil }
    let body = object["body"] as? String ?? ""
    let title = contentKind == .body ? object["title"] as? String : nil
    if contentKind == .body, title == nil { return nil }
    return RemotePostingCandidate(
      repository: repository,
      artifactKind: artifactKind,
      artifactNumber: artifactNumber,
      contentKind: contentKind,
      author: author,
      title: title,
      body: body,
      htmlURL: htmlURL,
      apiURL: apiURL,
      databaseID: object["id"] as? Int,
      inReplyToID: object["in_reply_to_id"] as? Int,
      createdAt: (object["created_at"] as? String).flatMap(parseDate)
    )
  }

  private static func parseDate(_ value: String) -> Date? {
    ISO8601DateFormatter().date(from: value)
  }

  private static func artifactNumber(from object: [String: Any]) -> Int? {
    if let number = object["number"] as? Int { return number }
    for key in ["issue_url", "pull_request_url", "html_url"] {
      guard let value = object[key] as? String else { continue }
      let components = value.split(separator: "/")
      for component in components.reversed() {
        if let number = Int(component) { return number }
      }
    }
    return nil
  }

}
