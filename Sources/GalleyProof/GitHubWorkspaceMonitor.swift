import Foundation

/// A read-only poll of one named object. An error (including partial GraphQL data or a page
/// limit) invalidates the entire observation. Never replace last-known state with empty results.
struct GitHubWorkspaceMonitor: Sendable {
  typealias Request = @Sendable ([String], TimeInterval) async throws -> Data
  private let request: Request

  init(executableURL: URL? = GitHubMetadataResolver.findGHExecutable()) {
    request = { arguments, timeout in
      guard let executableURL else { throw MonitorError.unavailable }
      let result = try await OwnedSubprocess.run(
        executableURL: executableURL, arguments: arguments,
        limits: .init(timeout: timeout, stdoutBytes: 8 * 1024 * 1024))
      guard result.exitStatus == 0 else { throw MonitorError.requestFailed }
      return result.stdout
    }
  }

  init(request: @escaping Request) { self.request = request }

  func lifecycle(of target: GitHubWorkspaceTarget) async throws -> GitHubWorkspaceLifecycle {
    try await Poll(target: target, request: request).lifecycle()
  }

  func poll(target: GitHubWorkspaceTarget, excludingRequiredChecks: Set<String> = []) async throws
    -> GitHubWorkspaceObservation
  {
    try await Poll(target: target, request: request).collect(excluding: excludingRequiredChecks)
  }
}

private enum MonitorError: LocalizedError {
  case unavailable, requestFailed, incomplete, changed, limit

  var errorDescription: String? {
    switch self {
    case .unavailable: "GitHub CLI is not available."
    case .requestFailed:
      "GitHub could not read this target. Check CLI authentication and repository access."
    case .incomplete: "GitHub returned an incomplete workspace observation."
    case .changed: "The target or GitHub account changed during the poll."
    case .limit: "The GitHub poll exceeded its time or page limit."
    }
  }
}

private func required<T>(_ value: T?) throws -> T {
  guard let value else { throw MonitorError.incomplete }
  return value
}

private struct Actor: Decodable { let login: String }
private struct PageInfo: Decodable {
  let more: Bool
  let cursor: String?
}
private struct Page<T: Decodable>: Decodable {
  let nodes: [T]
  let pageInfo: PageInfo

  func nextCursor() throws -> String? {
    pageInfo.more ? try required(pageInfo.cursor) : nil
  }
}
private struct TimelineEntry: Decodable {
  struct Comments: Decodable { let totalCount: Int }
  let kind: String
  let id: String
  let author: Actor?
  let actor: Actor?
  let createdAt: Date?
  let submittedAt: Date?
  let body: String?
  let comments: Comments?

  func record(in evidence: inout GitHubWorkspaceEvidence) throws -> Date? {
    let timestamp: Date
    let login: String?
    switch kind {
    case "IssueComment":
      timestamp = try required(createdAt)
      login = author?.login
    case "RenamedTitleEvent":
      timestamp = try required(createdAt)
      login = actor?.login
    case "PullRequestReview":
      guard let submittedAt else { return nil }  // Pending reviews aren't new published text.
      timestamp = submittedAt
      // Inline comments drafted earlier become visible together at submission, even when
      // their REST creation dates precede an already-seen inline comment.
      let text = try required(body).trimmingCharacters(in: .whitespacesAndNewlines)
      let inlineCount = try required(comments).totalCount
      login = !text.isEmpty || inlineCount > 0 ? author?.login : nil
    default: throw MonitorError.incomplete
    }
    evidence.record(collection: "timeline", actor: login, id: id, at: timestamp)
    return timestamp
  }
}
private struct Edit: Decodable {
  let id: String
  let editor: Actor?
  let editedAt: Date
}
private struct ReviewComment: Decodable {
  let id: String
  let actor: String?
  let created: Date
}
private struct ThreadState: Decodable { let isResolved: Bool }
private struct Check: Decodable {
  let kind: String
  let isRequired: Bool
  let name: String?
  let conclusion: String?
  let status: String?
  let context: String?
  let state: String?

  func record(in evidence: inout GitHubWorkspaceEvidence) throws {
    switch kind {
    case "CheckRun":
      // Queued or running checks have no conclusion; don't classify them as failures.
      if try required(status) == "COMPLETED" {
        evidence.check(
          name: try required(name), required: isRequired, status: try required(conclusion))
      }
    case "StatusContext":
      evidence.check(name: try required(context), required: isRequired, status: try required(state))
    default: throw MonitorError.incomplete
    }
  }
}
private struct CommitConnection: Decodable {
  struct Node: Decodable {
    struct Commit: Decodable {
      struct Rollup: Decodable { let contexts: Page<Check> }
      let oid: String
      let statusCheckRollup: Rollup?
    }
    let commit: Commit
  }
  let nodes: [Node]
}
private struct Item: Decodable {
  let id: String
  let state: String
  let headRefOid: String?
  let timelineItems: Page<TimelineEntry>?
  let includesCreatedEdit: Bool?
  let userContentEdits: Page<Edit>?
  let reviewThreads: Page<ThreadState>?
  let commits: CommitConnection?
}
private struct GraphResponse: Decodable {
  struct Payload: Decodable {
    struct Repository: Decodable { let item: Item? }
    let viewer: Actor
    let repository: Repository?
  }
  struct GraphError: Decodable {}
  let data: Payload?
  let errors: [GraphError]?
}

private final class Poll {
  let target: GitHubWorkspaceTarget
  let request: GitHubWorkspaceMonitor.Request
  private let deadline = ProcessInfo.processInfo.systemUptime + 60
  private var requests = Set<[String]>()
  private let decoder: JSONDecoder = {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return decoder
  }()
  private var initial: (viewer: String, id: String, state: String, head: String?)?

  init(target: GitHubWorkspaceTarget, request: @escaping GitHubWorkspaceMonitor.Request) {
    self.target = target
    self.request = request
  }

  private static let forwardPage = "pageInfo { more: hasNextPage cursor: endCursor }"
  private var timelineFields: String {
    let pr = target.kind == .pullRequest
    let types = pr ? "ISSUE_COMMENT, PULL_REQUEST_REVIEW" : "ISSUE_COMMENT, RENAMED_TITLE_EVENT"
    let extra =
      pr
      ? "... on PullRequestReview { id author { login } submittedAt body comments(first: 1) { totalCount } }"
      : "... on RenamedTitleEvent { id actor { login } createdAt }"
    return """
      timelineItems(last: 100, before: $cursor, itemTypes: [\(types)]) {
        nodes { kind: __typename ... on IssueComment { id author { login } createdAt } \(extra) }
        pageInfo { more: hasPreviousPage cursor: startCursor }
      }
      """
  }
  private let editsFields = """
    includesCreatedEdit
    userContentEdits(first: 100, after: $cursor) {
      nodes { id editor { login } editedAt } \(forwardPage)
    }
    """
  private let threadsFields = """
    reviewThreads(first: 100, after: $cursor) { nodes { isResolved } \(forwardPage) }
    """
  private let checksFields = """
    commits(last: 1) { nodes { commit { oid statusCheckRollup {
      contexts(first: 100, after: $cursor) {
        nodes {
          kind: __typename
          ... on CheckRun { isRequired(pullRequestId: $pr) name status conclusion }
          ... on StatusContext { isRequired(pullRequestId: $pr) context state }
        }
        \(forwardPage)
      }
    } } } }
    """

  private func load<T: Decodable>(_ type: T.Type, arguments: [String]) async throws -> T {
    try Task.checkCancellation()
    let remaining = deadline - ProcessInfo.processInfo.systemUptime
    guard remaining > 0, requests.count < 64 else { throw MonitorError.limit }
    guard requests.insert(arguments).inserted else { throw MonitorError.incomplete }
    let data = try await request(arguments, min(12, remaining))
    return try decoder.decode(type, from: data)
  }

  private func graph(_ fields: String, cursor: String? = nil, pr: String? = nil) async throws
    -> Item
  {
    let isPR = target.kind == .pullRequest
    let cursorVariable = fields.isEmpty ? "" : ", $cursor: String"
    let query = """
      query($owner: String!, $repo: String!, $number: Int!\(cursorVariable)\(pr == nil ? "" : ", $pr: ID!")) {
        viewer { login }
        repository(owner: $owner, name: $repo) {
          item: \(isPR ? "pullRequest" : "issue")(number: $number) { id state \(isPR ? "headRefOid" : "") \(fields) }
        }
      }
      """
    var arguments = [
      "api", "graphql", "--hostname", target.host, "-f", "query=\(query)",
      "-f", "owner=\(target.owner)", "-f", "repo=\(target.repository)", "-F",
      "number=\(target.number)",
    ]
    if let cursor { arguments += ["-f", "cursor=\(cursor)"] }
    if let pr { arguments += ["-f", "pr=\(pr)"] }
    let response = try await load(GraphResponse.self, arguments: arguments)
    guard response.errors?.isEmpty != false, let viewer = response.data?.viewer.login,
      !viewer.isEmpty,
      let item = response.data?.repository?.item, !isPR || item.headRefOid != nil
    else { throw MonitorError.incomplete }
    if let initial {
      guard (viewer, item.id, item.state, item.headRefOid) == initial else {
        throw MonitorError.changed
      }
    } else {
      initial = (viewer, item.id, item.state, item.headRefOid)
    }
    return item
  }

  private func verifyHost() async throws {
    // gh api can use GH_ENTERPRISE_TOKEN for an arbitrary hostname. auth status first
    // checks the host against gh's own configured hosts before contacting it.
    if target.host != "github.com" {
      let known = try await load(
        Bool.self,
        arguments: [
          "auth", "status", "--hostname", target.host, "--active", "--json", "hosts",
          "--jq", "[.hosts[][] | select(.active and .state == \"success\")] | length == 1",
        ])
      guard known else { throw MonitorError.requestFailed }
    }
  }

  private func lifecycle(_ item: Item) throws -> GitHubWorkspaceLifecycle {
    guard let value = GitHubWorkspaceLifecycle(rawValue: item.state.lowercased()),
      target.kind == .pullRequest || value != .merged
    else { throw MonitorError.incomplete }
    return value
  }

  func lifecycle() async throws -> GitHubWorkspaceLifecycle {
    try await verifyHost()
    return try await lifecycle(graph(""))
  }

  func collect(excluding: Set<String>) async throws -> GitHubWorkspaceObservation {
    try await verifyHost()
    let issue = target.kind == .issue
    let item = try await graph(timelineFields + (issue ? "\n" + editsFields : ""))
    var evidence = GitHubWorkspaceEvidence(viewerLogin: try required(initial?.viewer))
    let lifecycle = try lifecycle(item)

    var timeline = try required(item.timelineItems)
    while true {
      let dates = try timeline.nodes.compactMap { try $0.record(in: &evidence) }
      // Read backwards through self/no-text items and across ties at GitHub's timestamp precision.
      if let newest = evidence.activity["timeline"],
        dates.contains(where: { $0 < newest.timestamp })
      {
        break
      }
      guard let cursor = try timeline.nextCursor() else { break }
      timeline = try await required(graph(timelineFields, cursor: cursor).timelineItems)
    }
    if issue {
      var edits = try required(item.userContentEdits)
      let includesCreation = try required(item.includesCreatedEdit)
      while true {
        let next = try edits.nextCursor()
        // The edit history is newest first; its oldest entry can be the original issue body.
        for edit in edits.nodes.dropLast(next == nil && includesCreation ? 1 : 0) {
          evidence.record(
            collection: "edits", actor: edit.editor?.login, id: edit.id, at: edit.editedAt)
        }
        if let latest = evidence.activity["edits"],
          edits.nodes.contains(where: { $0.editedAt < latest.timestamp })
        {
          break
        }
        guard let next else { break }
        edits = try await required(graph(editsFields, cursor: next).userContentEdits)
      }
    } else {
      try await reviewComments(into: &evidence)
      if lifecycle == .open { try await conditions(pr: item.id, into: &evidence) }
    }
    return evidence.observation(lifecycle: lifecycle, excluding: excluding)
  }

  private func reviewComments(into evidence: inout GitHubWorkspaceEvidence) async throws {
    // Flatten all inline conversations (including replies on old or resolved threads). The
    // REST collection can sort by creation; never use edits to comments as unread activity.
    let path = "/repos/\(target.owner)/\(target.repository)/pulls/\(target.number)/comments"
    var page = 1
    while true {
      let rows = try await load(
        [ReviewComment].self,
        arguments: [
          "api", "--hostname", target.host, "--method", "GET",
          "\(path)?sort=created&direction=desc&per_page=100&page=\(page)",
          "--jq", "map({id: .node_id, actor: .user.login, created: .created_at})",
        ])
      for row in rows {
        evidence.record(collection: "inline", actor: row.actor, id: row.id, at: row.created)
      }
      if rows.count < 100 { break }
      if let latest = evidence.activity["inline"],
        rows.contains(where: { $0.created < latest.timestamp })
      {
        break
      }
      page += 1
    }
  }

  private func conditions(pr: String, into evidence: inout GitHubWorkspaceEvidence) async throws {
    let page = try await graph(threadsFields + "\n" + checksFields, pr: pr)
    var threads = try required(page.reviewThreads)
    while true {
      if threads.nodes.contains(where: { !$0.isResolved }) {
        evidence.unresolved = true
        break
      }
      guard let next = try threads.nextCursor() else { break }
      threads = try await required(graph(threadsFields, cursor: next).reviewThreads)
    }
    var item = page
    while true {
      let commit = try required(item.commits?.nodes.last?.commit)
      guard commit.oid == item.headRefOid else { throw MonitorError.changed }
      guard let checks = commit.statusCheckRollup?.contexts else { break }
      for check in checks.nodes { try check.record(in: &evidence) }
      guard let next = try checks.nextCursor() else { break }
      item = try await graph(checksFields, cursor: next, pr: pr)
    }
  }
}
