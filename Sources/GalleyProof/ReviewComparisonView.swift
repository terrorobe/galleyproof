import Foundation

/// The comparison bar's views. Pi shows the latest applied checkpoint comparison; Other is any
/// comparison chosen from More (staged, unstaged, or explicit revisions).
enum ReviewComparisonView: String, Codable, CaseIterable, Sendable {
  case pi, uncommitted, commits, base, other
}

/// An explicit pick in the Commits view: one commit, or an inclusive first-parent range.
struct ReviewCommitPick: Codable, Equatable, Sendable {
  var oldest: String
  var newest: String
  /// HEAD when the pick was made. Once HEAD moves, Commits returns to the newest commit.
  var head: String

  var isRange: Bool { oldest != newest }
}

/// The branch base for the vs-base view and where it came from. The latest explicit choice wins,
/// whether it is a Pi checkpoint's named base or the human's.
struct ReviewBaseChoice: Codable, Equatable, Sendable {
  enum Source: String, Codable, Sendable { case detected, pi, human }
  var ref: String
  var source: Source
}

/// The human's comparison bar state, persisted per workspace with the displayed comparison.
struct ReviewComparisonPreference: Codable, Equatable, Sendable {
  var view: ReviewComparisonView = .pi
  /// Nil shows the newest commit.
  var commits: ReviewCommitPick?
  var base: ReviewBaseChoice?
  var includeUntracked = true
  /// A Pi checkpoint arrived while another view was shown.
  var agentUnseen = false

  init(
    view: ReviewComparisonView = .pi, commits: ReviewCommitPick? = nil,
    base: ReviewBaseChoice? = nil, includeUntracked: Bool = true, agentUnseen: Bool = false
  ) {
    self.view = view
    self.commits = commits
    self.base = base
    self.includeUntracked = includeUntracked
    self.agentUnseen = agentUnseen
  }

  private enum CodingKeys: String, CodingKey {
    case view, commits, base, includeUntracked, agentUnseen
  }

  /// Unknown views and missing fields decode to defaults, so newer rows never block a restore.
  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    view = (try? c.decodeIfPresent(ReviewComparisonView.self, forKey: .view)) ?? .pi
    commits = try? c.decodeIfPresent(ReviewCommitPick.self, forKey: .commits)
    base = try? c.decodeIfPresent(ReviewBaseChoice.self, forKey: .base)
    includeUntracked = (try? c.decodeIfPresent(Bool.self, forKey: .includeUntracked)) ?? true
    agentUnseen = (try? c.decodeIfPresent(Bool.self, forKey: .agentUnseen)) ?? false
  }

  /// The Git selection of a fixed view. Pi and Other use their own stored comparison.
  func selection(for view: ReviewComparisonView) -> GitReviewSelection? {
    switch view {
    case .uncommitted:
      return GitReviewSelection(scope: .uncommitted, includeUntracked: includeUntracked)
    case .commits:
      let pick = commits
      return GitReviewSelection(
        scope: .custom, base: (pick?.oldest ?? "HEAD") + "^", target: pick?.newest ?? "HEAD",
        sinceDivergence: false, includeUntracked: false)
    case .base:
      guard let base else { return nil }
      return GitReviewSelection(
        scope: .branchAndLocal, base: base.ref, sinceDivergence: true,
        includeUntracked: includeUntracked)
    case .pi, .other:
      return nil
    }
  }

  /// With no stored bar preference, an unpinned default selection carries no evidence of a
  /// human choice. Show Uncommitted until Pi presents a comparison; keep non-default choices.
  static func restored(from selection: GitReviewSelection, pinned: Bool, agent: Bool) -> Self {
    if !pinned, selection == GitReviewSelection() { return Self() }
    return inferred(from: selection, agent: agent)
  }

  /// The bar segment corresponding to a concrete selection.
  static func inferred(from selection: GitReviewSelection, agent: Bool) -> Self {
    var preference = Self(includeUntracked: selection.includeUntracked)
    if agent {
      preference.view = .pi
    } else if selection.scope == .uncommitted {
      preference.view = .uncommitted
    } else if selection.scope == .branchAndLocal, selection.sinceDivergence {
      preference.view = .base
      preference.base = ReviewBaseChoice(ref: selection.base, source: .human)
    } else if selection.scope == .custom, selection.base == selection.target + "^",
      selection.target == "HEAD"
    {
      preference.view = .commits
    } else {
      preference.view = .other
    }
    return preference
  }

  /// A Pi base suitable as a branch name; commit IDs and revision expressions are not bases.
  static func namedBase(of selection: GitReviewSelection) -> String? {
    guard [.branchAndLocal, .committed].contains(selection.scope) else { return nil }
    let base = selection.base
    guard !base.isEmpty, base != "HEAD",
      base.rangeOfCharacter(from: CharacterSet(charactersIn: "~^:@{}* \t\n")) == nil,
      base.range(of: "\\A[0-9a-fA-F]{7,64}\\z", options: .regularExpression) == nil
    else { return nil }
    return base
  }
}
