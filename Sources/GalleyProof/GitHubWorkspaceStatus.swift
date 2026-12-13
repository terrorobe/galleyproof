import Foundation

/// Bind only an explicitly selected issue or PR. Never infer a host from a checkout or draft.
struct GitHubWorkspaceTarget: Hashable, Codable, Sendable {
  enum Kind: String, Codable, Sendable {
    case issue = "issues"
    case pullRequest = "pull"
  }

  let host: String
  let owner: String
  let repository: String
  let kind: Kind
  let number: Int

  var url: URL { URL(string: "https://\(host)/\(owner)/\(repository)/\(kind.rawValue)/\(number)")! }

  init?(url: URL) {
    guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
      parts.scheme?.lowercased() == "https", let host = parts.host?.lowercased(),
      parts.user == nil, parts.password == nil, parts.port == nil,
      host.range(
        of: #"^[a-z0-9]+(?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9]+(?:[a-z0-9-]*[a-z0-9])?)*$"#,
        options: .regularExpression) != nil
    else { return nil }
    var path = parts.percentEncodedPath.components(separatedBy: "/")
    if path.last == "" { path.removeLast() }
    guard path.count == 5, path[0].isEmpty,
      path[1...2].allSatisfy({ name in
        name != "." && name != ".."
          && name.range(of: #"^[a-zA-Z0-9._-]+$"#, options: .regularExpression) != nil
      }), let kind = Kind(rawValue: path[3]), path[4].allSatisfy({ $0.isASCII && $0.isNumber }),
      let number = Int(path[4]), number > 0, number <= Int32.max
    else { return nil }
    self.host = host
    self.owner = path[1].lowercased()
    self.repository = path[2].lowercased()
    self.kind = kind
    self.number = number
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    guard let target = try Self(url: container.decode(URL.self)) else {
      throw DecodingError.dataCorruptedError(
        in: container, debugDescription: "Invalid GitHub target URL.")
    }
    self = target
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(url)
  }
}

enum GitHubWorkspaceLifecycle: String, Codable, Sendable { case open, closed, merged }

/// Keep all identities at the newest instant: GitHub timestamps can tie across pages or polls.
struct GitHubWorkspaceActivity: Codable, Equatable, Sendable {
  let timestamp: Date
  let ids: Set<String>

  func merging(_ other: Self) -> Self {
    guard timestamp == other.timestamp else { return timestamp > other.timestamp ? self : other }
    return Self(timestamp: timestamp, ids: ids.union(other.ids))
  }
}

struct GitHubWorkspaceObservation: Codable, Equatable, Sendable {
  let lifecycle: GitHubWorkspaceLifecycle
  let viewerLogin: String
  let hasUnresolvedThreads: Bool
  let failingRequiredChecks: [String]
  // Independently fetched collections need independent cursors. Seeing a newer event in one
  // collection must not acknowledge an event not yet returned by another.
  let activity: [String: GitHubWorkspaceActivity]

  var latestActivity: GitHubWorkspaceActivity? {
    activity.values.reduce(nil) { $0?.merging($1) ?? $1 }
  }
}

/// Scoped to a single explicit binding. A failed/incomplete poll must not call observe.
struct GitHubWorkspaceReadState: Codable, Equatable, Sendable {
  private var viewerLogin: String?
  private var observed: [String: GitHubWorkspaceActivity] = [:]
  private var seen: [String: GitHubWorkspaceActivity] = [:]

  var isUnread: Bool { seen != observed }

  mutating func observe(_ observation: GitHubWorkspaceObservation) {
    let viewer = observation.viewerLogin.lowercased()
    if viewerLogin != viewer {
      viewerLogin = viewer
      observed = observation.activity
      markSeen()
    } else {
      observed.merge(observation.activity) { $0.merging($1) }
    }
  }

  mutating func markSeen() { seen = observed }
}

struct GitHubWorkspaceEvidence {
  let viewerLogin: String
  var activity: [String: GitHubWorkspaceActivity] = [:]
  var unresolved = false
  var failures: Set<String> = []

  mutating func record(collection: String, actor: String?, id: String, at timestamp: Date) {
    guard let actor, !actor.isEmpty, actor.caseInsensitiveCompare(viewerLogin) != .orderedSame
    else { return }
    let event = GitHubWorkspaceActivity(timestamp: timestamp, ids: [id])
    activity[collection] = activity[collection]?.merging(event) ?? event
  }

  mutating func check(name: String, required: Bool, status: String) {
    // Match the fail bucket of `gh pr checks`, not every non-passing or cancelled run.
    if required, ["ERROR", "FAILURE", "TIMED_OUT", "ACTION_REQUIRED"].contains(status) {
      failures.insert(name)
    }
  }

  func observation(lifecycle: GitHubWorkspaceLifecycle, excluding: Set<String>)
    -> GitHubWorkspaceObservation
  {
    GitHubWorkspaceObservation(
      lifecycle: lifecycle, viewerLogin: viewerLogin,
      hasUnresolvedThreads: lifecycle == .open && unresolved,
      failingRequiredChecks: lifecycle == .open ? failures.subtracting(excluding).sorted() : [],
      activity: activity)
  }
}
