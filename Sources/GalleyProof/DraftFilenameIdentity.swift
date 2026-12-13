import Foundation

/// The filename namespace identifies a repository and target, not attachment ownership.
/// Consumers decide which artifacts, extensions, and content suffixes they support.
struct DraftFilenameIdentity: Equatable, Sendable {
  enum TargetKind: String, Sendable {
    case issue
    case pullRequest = "pr"
    case discussion
  }

  let repository: GitHubRepositoryContext
  let targetKind: TargetKind
  let targetNumber: Int?
  let suffix: [String]

  static func parse(
    _ fileURL: URL, accepting: (DraftFilenameIdentity) -> Bool = { _ in true }
  ) -> DraftFilenameIdentity? {
    let components = fileURL.deletingPathExtension().lastPathComponent.components(
      separatedBy: "--")
    // Only the grammar's target positions are candidates. Prefer the explicit-host form when
    // both positions look like targets (for example a hosted repository named issue-new).
    for targetIndex in [3, 2] where components.indices.contains(targetIndex) {
      let host = targetIndex == 3 ? components[0] : "github.com"
      let owner = components[targetIndex - 2]
      let repository = components[targetIndex - 1]
      guard isValidName(owner), isValidName(repository), isValidHost(host) else { continue }
      let target = components[targetIndex].split(
        separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
      guard target.count == 2, let kind = TargetKind(rawValue: String(target[0])) else {
        continue
      }
      let value = String(target[1])
      let number = Int(value)
      guard number.map({ $0 > 0 }) ?? (value == "new" || value.hasPrefix("new-")) else {
        continue
      }
      let identity = DraftFilenameIdentity(
        repository: GitHubRepositoryContext(
          host: host.lowercased(), owner: owner, repository: repository),
        targetKind: kind, targetNumber: number,
        suffix: Array(components.dropFirst(targetIndex + 1)))
      if accepting(identity) { return identity }
    }
    return nil
  }

  private static func isValidName(_ value: String) -> Bool {
    !value.isEmpty
      && value.unicodeScalars.allSatisfy {
        CharacterSet.alphanumerics.contains($0) || ".-_".unicodeScalars.contains($0)
      }
  }

  private static func isValidHost(_ value: String) -> Bool {
    !value.isEmpty
      && value.unicodeScalars.allSatisfy {
        CharacterSet.alphanumerics.contains($0) || ".-".unicodeScalars.contains($0)
      }
  }
}
