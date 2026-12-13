import CryptoKit
import Darwin
import Foundation

/// Git names, source and feedback revisions distinguish canonically equivalent UTF-8 spellings.
func equalUTF8(_ lhs: String?, _ rhs: String?) -> Bool {
  switch (lhs, rhs) {
  case (nil, nil): true
  case (let lhs?, let rhs?): lhs.utf8.elementsEqual(rhs.utf8)
  default: false
  }
}

enum GitReviewScope: String, Codable, CaseIterable, Sendable {
  case committed, staged, unstaged, uncommitted, branchAndLocal, custom

  var title: String {
    switch self {
    case .committed: "Committed changes"
    case .staged: "Staged changes"
    case .unstaged: "Unstaged changes"
    case .uncommitted: "All uncommitted changes"
    case .branchAndLocal: "Branch + local changes"
    case .custom: "Custom revisions"
    }
  }

  var hasBase: Bool { self == .committed || self == .branchAndLocal || self == .custom }
  var hasWorkingTree: Bool { self == .unstaged || self == .uncommitted || self == .branchAndLocal }
}

struct GitReviewSelection: Codable, Equatable, Sendable {
  var scope: GitReviewScope = .uncommitted
  var base = "HEAD~1"
  var target = "HEAD"
  var sinceDivergence = false
  var includeUntracked = true
}

struct GitReviewEndpoint: Codable, Equatable, Sendable {
  enum Kind: String, Codable, Sendable { case commit, index, workingTree, empty }
  let kind: Kind
  let revision: String?
  let label: String

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.kind == rhs.kind && equalUTF8(lhs.revision, rhs.revision) && equalUTF8(lhs.label, rhs.label)
  }
}

/// Resolved comparison bounds. Index and working-tree contents remain provisional.
struct GitReviewEndpoints: Codable, Equatable, Sendable {
  let old: GitReviewEndpoint
  let new: GitReviewEndpoint
}

struct GitReviewFile: Codable, Equatable, Identifiable, Sendable {
  let path: String
  let oldPath: String?
  let status: String
  var isUntracked = false
  var oldMode: String?
  var newMode: String?
  var oldObjectID: String?
  var newObjectID: String?
  var id: String { path }

  static func == (lhs: Self, rhs: Self) -> Bool {
    equalUTF8(lhs.path, rhs.path) && equalUTF8(lhs.oldPath, rhs.oldPath)
      && lhs.status == rhs.status && lhs.isUntracked == rhs.isUntracked
      && lhs.oldMode == rhs.oldMode && lhs.newMode == rhs.newMode
      && lhs.oldObjectID == rhs.oldObjectID && lhs.newObjectID == rhs.newObjectID
  }
}

struct ReviewLineCounts: Equatable, Sendable {
  var additions = 0
  var deletions = 0

  static func lines(in source: String?) -> Int {
    guard let source, !source.isEmpty else { return 0 }
    return source.utf8.reduce(0) { $0 + ($1 == 10 ? 1 : 0) }
      + (source.utf8.last == 10 ? 0 : 1)
  }
}

struct GitReviewComparison: Sendable {
  let root: String
  let selection: GitReviewSelection
  let oldEndpoint: GitReviewEndpoint
  let newEndpoint: GitReviewEndpoint
  let files: [GitReviewFile]
  var warnings: [String]
  var patch = ""
  var patchOmitted = false
  var totalLineCounts = ReviewLineCounts()
  /// Untracked files and index entries compared with an unborn base are listed outside the patch.
  var filesAwaitingLineCounts = 0

  /// The committed portion of the displayed comparison; local edits have no commit rows.
  func commitRange(checkoutTip: String?) -> GitReviewCommitRange? {
    guard oldEndpoint.kind == .commit || oldEndpoint.kind == .empty,
      let tip = newEndpoint.kind == .commit ? newEndpoint.revision : checkoutTip,
      oldEndpoint.revision != tip
    else { return nil }
    return GitReviewCommitRange(base: oldEndpoint.revision, tip: tip)
  }

  var identity: String {
    "\(oldEndpoint.kind.rawValue):\(oldEndpoint.revision ?? "")→\(newEndpoint.kind.rawValue):\(newEndpoint.revision ?? "")"
  }
}

struct GitReviewFileContent: Codable, Equatable, Sendable {
  let oldContent: String?
  let newContent: String?
  let notice: String?
  // Omit for ordinary content so existing review anchors retain their exact encoded bytes.
  var loadOnRequest: Bool?

  static func unavailable(_ error: Error) -> Self {
    Self(
      oldContent: nil, newContent: nil, notice: error.localizedDescription,
      loadOnRequest: (error as? GitReviewError)?.canLoadLargeFile == true ? true : nil)
  }

  var byteCount: Int { (oldContent?.utf8.count ?? 0) + (newContent?.utf8.count ?? 0) }
}

struct GitReviewCommitRange: Equatable, Sendable {
  let base: String?  // nil for an empty-tree base
  let tip: String
}

struct GitReviewCommit: Equatable, Sendable {
  let revision: String
  let subject: String
  let date: Date
}

struct GitReviewError: LocalizedError {
  let message: String
  var exitStatus: Int32? = nil
  var canLoadLargeFile = false

  static func fileTooLarge(_ size: Int64) -> Self {
    if size > GitReviewRepository.confirmedFileBytes {
      return Self(message: "File exceeds the 8 MiB maximum per side.")
    }
    return Self(
      message: "File exceeds the 2 MiB display limit. Loading it may be slow.",
      canLoadLargeFile: true)
  }
  var errorDescription: String? { message }
}

/// Read-only Git access. Source text exists only in the active view, never a history store.
struct GitReviewRepository: Sendable {
  static let maximumFileBytes = 2 * 1024 * 1024
  static let confirmedFileBytes = 8 * 1024 * 1024
  static let maximumPatchBytes = 64 * 1024 * 1024
  let root: URL

  static func discover(at url: URL) throws -> Self {
    let input = url.standardizedFileURL.resolvingSymlinksInPath()
    let probe = Self(root: input)
    let path = try probe.text(["rev-parse", "--show-toplevel"]).trimmingCharacters(in: .newlines)
    guard !path.isEmpty else { throw GitReviewError(message: "Not a working Git checkout.") }
    return Self(root: URL(fileURLWithPath: path).resolvingSymlinksInPath())
  }

  func branches() throws -> [String] {
    try text(["for-each-ref", "--format=%(refname:short)", "refs/heads/"])
      .split(separator: "\n").map(String.init)
  }

  /// A missing or unreadable HEAD has no new tip for the Commits view to follow.
  func headRevision() -> String? { try? resolve("HEAD") }

  /// The checked-out branch's short name; nil for a detached or unreadable HEAD.
  func currentBranch() -> String? {
    guard
      let name = try? text(["symbolic-ref", "-q", "--short", "HEAD"])
        .trimmingCharacters(in: .newlines), !name.isEmpty
    else { return nil }
    return name
  }

  /// Remote-tracking branches already present locally; this never fetches.
  func remoteBranches() throws -> [String] {
    try text(["for-each-ref", "--format=%(refname:short)", "refs/remotes/"])
      .split(separator: "\n").map(String.init)
      .filter { $0.contains("/") && !$0.hasSuffix("/HEAD") }
  }

  /// A first-use base: the local origin/HEAD, then a sole local main or master. Nil asks the
  /// human. A topic branch's own upstream is never a base.
  func detectBase() -> String? {
    if let remoteHead = try? text(["symbolic-ref", "-q", "--short", "refs/remotes/origin/HEAD"])
      .trimmingCharacters(in: .newlines), !remoteHead.isEmpty, (try? resolve(remoteHead)) != nil
    {
      return remoteHead
    }
    let local = Set((try? branches()) ?? [])
    let candidates = ["main", "master"].filter(local.contains)
    return candidates.count == 1 ? candidates[0] : nil
  }

  /// The common ancestor of a base and HEAD, or nil when either is missing or unrelated.
  func mergeBase(_ base: String) -> String? {
    guard let base = try? resolve(base), let head = headRevision() else { return nil }
    return try? commonAncestor(base, head)
  }

  private func commonAncestor(_ base: String, _ target: String) throws -> String {
    try text(["merge-base", base, target]).trimmingCharacters(in: .newlines)
  }

  /// The repository's own and common Git directories; linked worktrees keep both outside the
  /// checkout. Automatic refresh watches their HEAD, index, and refs.
  func gitDirectories() -> [URL] {
    guard
      let lines = try? text(["rev-parse", "--absolute-git-dir", "--git-common-dir"])
        .split(separator: "\n").map(String.init), lines.count == 2
    else { return [] }
    let common =
      lines[1].hasPrefix("/")
      ? URL(fileURLWithPath: lines[1]) : root.appendingPathComponent(lines[1])
    let directories = [URL(fileURLWithPath: lines[0]), common].map {
      $0.standardizedFileURL.resolvingSymlinksInPath()
    }
    return directories[0] == directories[1] ? [directories[0]] : directories
  }

  private func scanUntrackedPaths() throws -> [String] {
    try strings(["ls-files", "--others", "--exclude-standard", "-z"])
  }

  /// nil means the selection doesn't use an untracked inventory; [] is an observed empty list.
  func untrackedPaths(
    for selection: GitReviewSelection, endpoints: GitReviewEndpoints?,
    inventory: UntrackedPathInventory? = nil
  ) throws -> [String]? {
    guard selection.includeUntracked,
      endpoints.map({ $0.new.kind == .workingTree }) ?? selection.scope.hasWorkingTree
    else { return nil }
    // A user-level excludes file can live outside the watched roots. Ask Git for its
    // effective path (including config includes) and recheck it before reusing a list.
    guard let inventory else { return try scanUntrackedPaths() }
    let xdg = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"]
    let config = xdg.flatMap { $0.isEmpty ? nil : $0 } ?? "~/.config"
    let result = try run([
      "config", "--null", "--path", "--default", "\(config)/git/ignore", "--get",
      "core.excludesFile",
    ])
    guard result.last == 0, let path = String(data: result.dropLast(), encoding: .utf8) else {
      return try scanUntrackedPaths()
    }
    let absolute = path.hasPrefix("/") ? path : root.appendingPathComponent(path).path
    return try inventory.read(
      externalIgnoreSignature: absolute + "\0" + Self.statSignature(absolute, follow: true),
      scanUntrackedPaths)
  }

  /// Follow the displayed selection's ref expressions only when its endpoints aren't pinned.
  /// A missing ref or merge base is a change signal, not evidence for an empty comparison.
  func changeFingerprint(
    for selection: GitReviewSelection = GitReviewSelection(), endpoints: GitReviewEndpoints? = nil,
    untracked: [String]? = nil
  ) throws -> String {
    var hasher = SHA256()
    func add(_ field: String) { hasher.update(data: Data((field + "\0").utf8)) }
    if endpoints == nil {
      switch selection.scope {
      case .staged, .uncommitted:
        add(headRevision() ?? "-")
      case .unstaged:
        break
      case .committed, .custom, .branchAndLocal:
        let base = try? resolve(selection.base)
        add(base ?? "-")
        if selection.scope != .branchAndLocal || selection.sinceDivergence {
          let target = try? resolve(selection.scope == .custom ? selection.target : "HEAD")
          add(target ?? "-")
          if selection.sinceDivergence, let base, let target {
            add((try? commonAncestor(base, target)) ?? "-")
          }
        }
      }
    }

    let working = endpoints.map { $0.new.kind == .workingTree } ?? selection.scope.hasWorkingTree
    let staged = endpoints.map { $0.new.kind == .index } ?? (selection.scope == .staged)
    if staged || working {
      // Working-tree views also use the index for tracked membership, including unchanged files
      // opened for context. In Unstaged both sides can change together without any diff records.
      add(Self.statSignature(try indexFile().path))
    }
    if working {
      // Compare working-file stats to the index, independent of HEAD. diff-files also reports
      // stat changes that porcelain diff suppresses after normalizing e.g. line endings; the
      // viewer reads literal working bytes.
      var paths = try strings([
        "diff-files", "--name-only", "--no-ext-diff", "--no-textconv", "--no-renames",
        "--ignore-submodules=dirty", "-z", "--",
      ])
      if selection.includeUntracked { paths += try untracked ?? scanUntrackedPaths() }
      for path in paths {
        try Task.checkCancellation()
        add(path)
        add(Self.statSignature(root.appendingPathComponent(path).path))
      }
    }
    try Task.checkCancellation()
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
  }

  private func indexFile() throws -> URL {
    let path = try text(["rev-parse", "--git-path", "index"]).trimmingCharacters(in: .newlines)
    return URL(fileURLWithPath: path, relativeTo: root).absoluteURL
  }

  private static func statSignature(_ path: String, follow: Bool = false) -> String {
    var info = stat()
    guard (follow ? stat(path, &info) : lstat(path, &info)) == 0 else { return "missing" }
    return
      "\(info.st_size):\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec):\(info.st_ino)"
      + ":\(info.st_ctimespec.tv_sec).\(info.st_ctimespec.tv_nsec)"
  }

  /// First-parent history from HEAD, newest first; empty before the first commit.
  func history(limit: Int, reusing rows: [GitReviewCommit] = []) throws -> [GitReviewCommit] {
    guard let head = try? resolve("HEAD") else { return [] }
    if head == rows.first?.revision { return rows }
    return try log(at: head, limit: limit, firstParent: true)
  }

  func history(in range: GitReviewCommitRange, limit: Int) throws -> [GitReviewCommit] {
    try log(at: range.tip, excluding: range.base, limit: limit, firstParent: true)
  }

  @concurrent func baseChoices() async throws -> (local: [String], remote: [String]) {
    try (branches(), remoteBranches())
  }

  /// A pinned review's revision menu must not resolve the current HEAD, even for an empty base.
  @concurrent func revisionChoices(pinned: GitReviewEndpoints?) async throws -> (
    branches: [String], commits: [GitReviewCommit]
  ) {
    let rows: [GitReviewCommit]
    if let pinned {
      rows = try recentCommits(at: pinned.new.kind == .commit ? pinned.new : pinned.old)
    } else {
      rows = try recentCommits()
    }
    return try (branches(), rows)
  }

  func recentCommits(limit: Int = 40) throws -> [GitReviewCommit] {
    guard let head = try? resolve("HEAD") else { return [] }
    return try recentCommits(
      at: GitReviewEndpoint(kind: .commit, revision: head, label: "HEAD"), limit: limit)
  }

  func recentCommits(at endpoint: GitReviewEndpoint, limit: Int = 40) throws -> [GitReviewCommit] {
    guard endpoint.kind == .commit, let revision = endpoint.revision else { return [] }
    return try log(at: revision, limit: limit, firstParent: false)
  }

  private func log(
    at revision: String, excluding base: String? = nil, limit: Int, firstParent: Bool
  ) throws -> [GitReviewCommit] {
    var arguments = ["log", "--no-show-signature", "-z", "--format=%H%x00%s%x00%ct"]
    if firstParent { arguments.append("--first-parent") }
    arguments += ["-n", String(limit), revision]
    if let base { arguments.append("^" + base) }
    let output = try text(arguments + ["--"])
    guard !output.isEmpty else { return [] }
    let invalid = GitReviewError(message: "Invalid Git history output.")
    guard output.last == "\0" else { throw invalid }
    // An empty subject is still a field; only the final record terminator is framing.
    let fields = output.dropLast().split(separator: "\0", omittingEmptySubsequences: false)
    guard fields.count.isMultiple(of: 3) else { throw invalid }
    return try stride(from: 0, to: fields.count, by: 3).map { index in
      guard let timestamp = Int64(fields[index + 2]) else { throw invalid }
      return GitReviewCommit(
        revision: String(fields[index]), subject: String(fields[index + 1]),
        date: Date(timeIntervalSince1970: TimeInterval(timestamp)))
    }
  }

  func trackedPaths(at endpoint: GitReviewEndpoint, alongside files: [GitReviewFile] = []) throws
    -> [String]
  {
    let paths = try strings(
      endpoint.revision.map { ["ls-tree", "-r", "--name-only", "-z", $0] }
        ?? ["ls-files", "-z", "--cached"])
    try Self.checkPathSpellings(files, alongside: paths)
    return endpoint.revision == nil ? Set(paths).sorted() : paths
  }

  /// The tree and comparison-local caches key by String. Reject ambiguous inventories before
  /// merging rows, including a rename origin colliding with an unchanged or untracked path.
  private static func checkPathSpellings(_ files: [GitReviewFile], alongside paths: [String] = [])
    throws
  {
    var seen = Set<String>()
    func check(_ path: String) throws {
      let (inserted, existing) = seen.insert(path)
      guard inserted || equalUTF8(existing, path) else {
        func spelling(_ name: String) -> String {
          name.unicodeScalars.map { $0.escaped(asASCII: true) }.joined()
        }
        throw GitReviewError(
          message:
            "Unsupported Git paths: \(spelling(existing)) and \(spelling(path)) are canonically equivalent but have different UTF-8 bytes."
        )
      }
    }
    for file in files {
      try check(file.path)
      if let old = file.oldPath { try check(old) }
    }
    for path in paths { try check(path) }
  }

  /// Metadata-only resolution shared by GUI comparisons and agent checkpoints.
  func resolveEndpoints(_ selection: GitReviewSelection) throws -> GitReviewEndpoints {
    let index = GitReviewEndpoint(kind: .index, revision: nil, label: "Index")
    let working = GitReviewEndpoint(kind: .workingTree, revision: nil, label: "Working tree")
    let old: GitReviewEndpoint
    let new: GitReviewEndpoint
    switch selection.scope {
    case .unstaged: (old, new) = (index, working)
    case .staged, .uncommitted:
      let head: String?
      do {
        head = try resolve("HEAD")
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        // Only show-ref's missing-ref status proves an unborn symbolic HEAD. In particular,
        // for-each-ref may omit a broken ref with a warning and must not turn it into an empty base.
        let branch = try text(["symbolic-ref", "-q", "HEAD"]).trimmingCharacters(in: .newlines)
        var missing = false
        do {
          _ = try run(["show-ref", "--verify", "--quiet", "--", branch])
        } catch let refError as GitReviewError where refError.exitStatus == 1 {
          missing = true
        }
        guard missing else { throw error }
        head = nil
      }
      old = GitReviewEndpoint(
        kind: head == nil ? .empty : .commit, revision: head,
        label: head.map { "HEAD (\($0))" } ?? "Empty tree")
      new = selection.scope == .staged ? index : working
    case .committed, .branchAndLocal, .custom:
      let target = try resolve(selection.scope == .custom ? selection.target : "HEAD")
      let targetLabel = selection.scope == .custom ? selection.target : "HEAD"
      // "<commit>^" of a root commit is the empty tree, so the first commit is reviewable.
      if selection.scope != .branchAndLocal, selection.base.hasSuffix("^"),
        try isRootCommit(resolve(String(selection.base.dropLast())))
      {
        old = GitReviewEndpoint(kind: .empty, revision: nil, label: "Empty tree")
      } else {
        let base = try resolve(selection.base)
        let resolvedBase =
          selection.sinceDivergence
          ? try commonAncestor(base, target) : base
        let baseLabel =
          selection.sinceDivergence
          ? "merge-base(\(selection.base), \(targetLabel))" : selection.base
        old = GitReviewEndpoint(
          kind: .commit, revision: resolvedBase, label: "\(baseLabel) (\(resolvedBase))")
      }
      new =
        selection.scope == .branchAndLocal
        ? working
        : GitReviewEndpoint(kind: .commit, revision: target, label: "\(targetLabel) (\(target))")
    }
    return GitReviewEndpoints(old: old, new: new)
  }

  private func isRootCommit(_ revision: String) throws -> Bool {
    try text(["rev-list", "--parents", "-n", "1", revision, "--"])
      .split(separator: " ").count == 1
  }

  private func validate(
    _ endpoints: GitReviewEndpoints, for selection: GitReviewSelection
  ) throws -> GitReviewEndpoints {
    let supported: Bool
    switch selection.scope {
    case .staged:
      supported = [.commit, .empty].contains(endpoints.old.kind) && endpoints.new.kind == .index
    case .unstaged:
      supported = endpoints.old.kind == .index && endpoints.new.kind == .workingTree
    case .uncommitted:
      supported =
        [.commit, .empty].contains(endpoints.old.kind)
        && endpoints.new.kind == .workingTree
    case .branchAndLocal:
      supported = endpoints.old.kind == .commit && endpoints.new.kind == .workingTree
    case .committed, .custom:
      supported = [.commit, .empty].contains(endpoints.old.kind) && endpoints.new.kind == .commit
    }
    guard supported else {
      throw GitReviewError(message: "Unsupported endpoints for this comparison scope.")
    }
    func validated(_ endpoint: GitReviewEndpoint) throws -> GitReviewEndpoint {
      guard endpoint.kind == .commit else {
        guard endpoint.revision == nil else {
          throw GitReviewError(message: "Only commit endpoints may contain an object ID.")
        }
        return endpoint
      }
      guard let revision = endpoint.revision,
        revision.range(of: "\\A([0-9a-f]{40}|[0-9a-f]{64})\\z", options: .regularExpression) != nil
      else { throw GitReviewError(message: "A commit endpoint requires a full Git object ID.") }
      guard try text(["cat-file", "-t", revision]).trimmingCharacters(in: .newlines) == "commit"
      else { throw GitReviewError(message: "A commit endpoint must identify a local commit.") }
      return GitReviewEndpoint(
        kind: .commit, revision: revision,
        label: endpoint.label.contains(revision)
          ? endpoint.label : "\(endpoint.label) (\(revision))")
    }
    return try GitReviewEndpoints(old: validated(endpoints.old), new: validated(endpoints.new))
  }

  func compare(
    _ selection: GitReviewSelection, endpoints: GitReviewEndpoints? = nil,
    patchByteLimit: Int = maximumPatchBytes, untracked: [String]? = nil
  ) throws -> GitReviewComparison {
    // Explicit endpoints are already resolved, including an unborn empty base. Never consult
    // HEAD, base/target names, or merge-base again for these comparisons.
    let resolved =
      try endpoints.map { try validate($0, for: selection) }
      ?? resolveEndpoints(selection)
    let old = resolved.old
    let new = resolved.new
    var untracked =
      selection.includeUntracked && new.kind == .workingTree
      ? try untracked ?? scanUntrackedPaths() : []
    var files: [GitReviewFile]
    var patch = ""
    var patchOmitted = false
    var counts = ReviewLineCounts()
    var awaitingCounts = 0
    if old.kind == .empty, new.kind != .commit {
      files = try strings(["ls-files", "-z", "--stage"]).compactMap { entry in
        guard let separator = entry.firstIndex(of: "\t") else {
          throw GitReviewError(message: "Invalid index entry.")
        }
        let fields = entry[..<separator].split(separator: " ")
        guard fields.count == 3 else { throw GitReviewError(message: "Invalid index metadata.") }
        let path = String(entry[entry.index(after: separator)...])
        if new.kind == .workingTree, !workingPathExists(path) { return nil }
        return GitReviewFile(
          path: path, oldPath: nil, status: fields[2] == "0" ? "A" : "U",
          oldMode: "000000", newMode: String(fields[0]),
          newObjectID: new.kind == .index ? String(fields[1]) : nil)
      }
      try Self.checkPathSpellings(files)
      files = Array(
        Dictionary(files.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first }).values)
      awaitingCounts = files.count
    } else {
      var arguments = [
        "diff", "--no-ext-diff", "--no-textconv", "--find-renames", "--ignore-submodules=dirty",
        "--raw", "--numstat", "--full-index", "--no-abbrev", "--no-color", "-z",
        "--src-prefix=a/", "--dst-prefix=b/", "--submodule=short",
      ]
      if new.kind == .index { arguments.append("--cached") }
      // A root commit compares with the empty tree of this repository's object format.
      if old.kind == .empty {
        arguments.append(
          try text(["hash-object", "-t", "tree", "--stdin"], input: Data())
            .trimmingCharacters(in: .newlines))
      }
      if let revision = old.revision { arguments.append(revision) }
      if let revision = new.revision { arguments.append(revision) }
      arguments.append("--")
      (files, counts, patch, patchOmitted) = try diff(arguments, patchByteLimit: patchByteLimit)
      if old.kind == .commit, !untracked.isEmpty, files.contains(where: { $0.status == "D" }) {
        let paths = Set(untracked)
        let replacements = files.filter { $0.status == "D" && paths.contains($0.path) }
        if !replacements.isEmpty {
          try Self.checkPathSpellings(files, alongside: untracked)
          // Git reports a staged deletion even when a new file occupies the same path.
          // Compare both sides together so Git also computes the net patch and line counts.
          (files, counts, patch, patchOmitted) = try withReplacementIndex(replacements) {
            try diff(arguments, patchByteLimit: patchByteLimit, indexFile: $0)
          }
          // Identical replacements disappeared from the diff; don't add them back as new files.
          let compared = Set(replacements.map(\.path))
          untracked.removeAll { compared.contains($0) }
        }
      }
    }
    if !untracked.isEmpty {
      try Self.checkPathSpellings(files, alongside: untracked)
      let existing = Set(files.map(\.path))
      let added = untracked.filter { !existing.contains($0) }
      files += added.map { GitReviewFile(path: $0, oldPath: nil, status: "?", isUntracked: true) }
      awaitingCounts += added.count
    }
    let conflicts = files.contains { $0.status == "U" }
    return GitReviewComparison(
      root: root.path, selection: selection, oldEndpoint: old, newEndpoint: new,
      files: files.sorted { $0.path < $1.path },
      warnings: conflicts
        ? ["Unmerged paths are listed but cannot be rendered as a two-way diff."] : [],
      patch: patch, patchOmitted: patchOmitted,
      totalLineCounts: counts, filesAwaitingLineCounts: awaitingCounts)
  }

  private func diff(_ arguments: [String], patchByteLimit: Int, indexFile: URL? = nil) throws
    -> (files: [GitReviewFile], counts: ReviewLineCounts, patch: String, patchOmitted: Bool)
  {
    let output: Data
    var patchOmitted = false
    do {
      var withPatch = arguments
      withPatch.insert(contentsOf: ["--patch", "--unified=3"], at: 1)
      output = try run(withPatch, limit: patchByteLimit, indexFile: indexFile)
    } catch let error as GitOutputLimitExceeded where error.limit == patchByteLimit {
      // Retry only the inventory at the same resolved endpoints, never an unbounded patch.
      output = try run(arguments, limit: Self.maximumPatchBytes, indexFile: indexFile)
      patchOmitted = true
    }
    // A combined unmerged diff may contain raw records only.
    let separator = output.range(of: Data([0, 0]))
    guard
      let raw = String(data: separator.map { output[..<$0.lowerBound] } ?? output, encoding: .utf8)
    else { throw GitReviewError(message: "Invalid Git comparison output.") }
    var counts = ReviewLineCounts()
    let files = try Self.parseRawDiff(raw.split(separator: "\0").map(String.init), counts: &counts)
    // Non-UTF-8 file bodies are rejected by the loader; retain other files' patches.
    let patch = separator.map { String(decoding: output[$0.upperBound...], as: UTF8.self) } ?? ""
    return (files, counts, patch, patchOmitted)
  }

  /// Restore only base object IDs and modes in a private copy. Never stage worktree bytes,
  /// invoke checkout hooks, or write the checkout's index or shared index files.
  private func withReplacementIndex<T>(_ files: [GitReviewFile], read: (URL) throws -> T) throws
    -> T
  {
    let manager = FileManager.default
    let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try manager.createDirectory(
      at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? manager.removeItem(at: directory) }
    let index = directory.appendingPathComponent("index")
    let source = try indexFile()
    if manager.fileExists(atPath: source.path) {
      try manager.copyItem(at: source.resolvingSymlinksInPath(), to: index)
      // Git follows symlinks when locking an index. Only update a regular private copy.
      var info = stat()
      guard lstat(index.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
        throw GitReviewError(message: "Cannot prepare a private comparison index.")
      }
    }
    var entries = Data()
    for file in files {
      guard let mode = file.oldMode, let blob = file.oldObjectID else {
        throw GitReviewError(message: "Missing base entry for a replaced file.")
      }
      entries.append(contentsOf: "\(mode) \(blob)\t\(file.path)\0".utf8)
    }
    _ = try GitReviewProcess.run(
      root: root,
      arguments: [
        "-c", "core.hooksPath=/dev/null", "-c", "core.splitIndex=false", "update-index", "-z",
        "--index-info",
      ], input: entries, limit: 1024, indexFile: index)
    return try read(index)
  }

  func contents(
    for file: GitReviewFile, in comparison: GitReviewComparison, allowLargeFile: Bool = false
  ) throws
    -> GitReviewFileContent
  {
    guard equalUTF8(comparison.root, root.path) else {
      throw GitReviewError(message: "Checkout mismatch.")
    }
    guard file.status != "U" else {
      return GitReviewFileContent(oldContent: nil, newContent: nil, notice: "Unmerged index entry.")
    }
    do {
      let old =
        file.status == "A" || file.isUntracked || comparison.oldEndpoint.kind == .empty
        ? nil
        : try readFile(
          path: file.oldPath ?? file.path, at: comparison.oldEndpoint,
          allowLargeFile: allowLargeFile)
      let new =
        file.status == "D"
        ? nil
        : try readFile(path: file.path, at: comparison.newEndpoint, allowLargeFile: allowLargeFile)
      return GitReviewFileContent(oldContent: old, newContent: new, notice: nil)
    } catch {
      return .unavailable(error)
    }
  }

  func readFile(path: String, at endpoint: GitReviewEndpoint, allowLargeFile: Bool = false) throws
    -> String
  {
    try validate(path: path)
    let byteLimit = allowLargeFile ? Self.confirmedFileBytes : Self.maximumFileBytes
    let data: Data
    switch endpoint.kind {
    case .empty: return ""
    case .workingTree: data = try readWorkingFile(path, limit: byteLimit)
    case .commit, .index:
      let expression = endpoint.kind == .index ? ":0:\(path)" : "\(endpoint.revision!):\(path)"
      // Foundation decomposes Process arguments on macOS. Send the literal path on stdin,
      // including embedded newlines, and pin the object before reading a mutable index entry.
      let metadata = try text(
        ["cat-file", "--batch-check", "-z"], input: Data((expression + "\0").utf8))
      let fields = metadata.trimmingCharacters(in: .newlines).split(separator: " ")
      guard fields.count == 3, let size = Int(fields[2]), size >= 0 else {
        throw GitReviewError(message: "File not found at this Git endpoint.")
      }
      guard fields[1] == "blob" else {
        throw GitReviewError(message: "Not a text file (\(fields[1])).")
      }
      guard size <= byteLimit else { throw GitReviewError.fileTooLarge(Int64(size)) }
      data = try run(["cat-file", "blob", String(fields[0])], limit: byteLimit)
    }
    return try Self.fileText(data).get()
  }

  /// Unlike Foundation's UTF-8 decoder, validate without consuming a leading BOM.
  private static func validatedUTF8(_ bytes: Data) -> String? {
    if #available(macOS 15, *) { return String(validating: bytes, as: UTF8.self) }
    let text = String(decoding: bytes, as: UTF8.self)
    return text.utf8.elementsEqual(bytes) ? text : nil
  }

  static func fileText(_ bytes: Data) -> Result<String, GitReviewError> {
    guard !bytes.contains(0), let text = validatedUTF8(bytes) else {
      return .failure(
        GitReviewError(message: "Binary or non-UTF-8 file; text preview is unavailable."))
    }
    return .success(text)
  }

  private func resolve(_ revision: String) throws -> String {
    guard !revision.isEmpty, revision.utf8.count <= 4096, !revision.contains("\0") else {
      throw GitReviewError(message: "Choose a Git revision.")
    }
    return try text(["rev-parse", "--verify", "--end-of-options", "\(revision)^{commit}"])
      .trimmingCharacters(in: .newlines)
  }

  private func validate(path: String) throws {
    guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\0"),
      !path.split(separator: "/", omittingEmptySubsequences: false).contains(where: {
        $0 == ".." || $0 == "." || $0.isEmpty
      })
    else { throw GitReviewError(message: "Invalid repository-relative path.") }
  }

  private func workingPathExists(_ path: String) -> Bool {
    var info = stat()
    return lstat(root.appendingPathComponent(path).path, &info) == 0
  }

  /// openat prevents symlink ancestors (including concurrent replacements) escaping the checkout.
  private func readWorkingFile(_ path: String, limit: Int) throws -> Data {
    let parts = path.split(separator: "/").map(String.init)
    var directory = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard directory >= 0 else { throw GitReviewError(message: "Cannot open checkout.") }
    defer { Darwin.close(directory) }
    for component in parts.dropLast() {
      let next = openat(directory, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard next >= 0 else {
        throw GitReviewError(message: "Cannot read a file through a symlink or missing directory.")
      }
      Darwin.close(directory)
      directory = next
    }
    let name = parts.last!
    var info = stat()
    guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
      throw GitReviewError(message: "File changed or disappeared; refresh the comparison.")
    }
    if info.st_mode & S_IFMT == S_IFLNK {
      var bytes = [UInt8](repeating: 0, count: Int(PATH_MAX) + 1)
      let length = readlinkat(directory, name, &bytes, bytes.count)
      guard length >= 0, length < bytes.count else {
        throw GitReviewError(message: "Cannot read symlink target.")
      }
      return Data(bytes.prefix(length))
    }
    let descriptor = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard descriptor >= 0 else {
      throw GitReviewError(message: "Cannot open file; refresh the comparison.")
    }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    defer { try? handle.close() }
    guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
      throw GitReviewError(message: "Not a regular file; preview is unavailable.")
    }
    guard info.st_size <= limit else { throw GitReviewError.fileTooLarge(info.st_size) }
    let data = try handle.read(upToCount: limit + 1) ?? Data()
    guard data.count <= limit else { throw GitReviewError.fileTooLarge(Int64(data.count)) }
    return data
  }

  private func text(_ arguments: [String], input: Data? = nil) throws -> String {
    guard let value = Self.validatedUTF8(try run(arguments, input: input)) else {
      throw GitReviewError(message: "Git returned non-UTF-8 metadata.")
    }
    return value
  }

  private func strings(_ arguments: [String]) throws -> [String] {
    try text(arguments).split(separator: "\0", omittingEmptySubsequences: true).map(String.init)
  }

  private static func parseRawDiff(_ fields: [String], counts: inout ReviewLineCounts) throws
    -> [GitReviewFile]
  {
    var files: [GitReviewFile] = []
    var index = 0
    while index < fields.count {
      let field = fields[index]
      if !field.hasPrefix(":") {
        // --numstat -z: added TAB deleted TAB path. Renames have an empty path followed by
        // two NUL-delimited names. Neither tabs nor newlines in a name start another record.
        let stat = field.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
        guard stat.count == 3 else { throw GitReviewError(message: "Invalid Git numstat record.") }
        if stat[0] != "-" || stat[1] != "-" {
          guard let added = Int(stat[0]), let removed = Int(stat[1]) else {
            throw GitReviewError(message: "Invalid Git line counts.")
          }
          counts.additions += added
          counts.deletions += removed
        }
        index += stat[2].isEmpty ? 3 : 1
        guard index <= fields.count else {
          throw GitReviewError(message: "Incomplete Git numstat record.")
        }
        continue
      }
      let header = field.split(separator: " ").map(String.init)
      if header.first?.hasPrefix("::") == true, index + 1 < fields.count {
        files.append(GitReviewFile(path: fields[index + 1], oldPath: nil, status: "U"))
        index += 2
        continue
      }
      guard header.count == 5, header[0].hasPrefix(":") else {
        throw GitReviewError(message: "Invalid Git raw diff header.")
      }
      let status = header[4]
      let rename = status.hasPrefix("R") || status.hasPrefix("C")
      let count = rename ? 3 : 2
      guard index + count <= fields.count else {
        throw GitReviewError(message: "Incomplete Git diff output.")
      }
      files.append(
        GitReviewFile(
          path: fields[index + count - 1], oldPath: rename ? fields[index + 1] : nil,
          status: String(status.prefix(1)), oldMode: String(header[0].dropFirst()),
          newMode: header[1],
          oldObjectID: header[2].allSatisfy { $0 == "0" } ? nil : header[2],
          newObjectID: header[3].allSatisfy { $0 == "0" } ? nil : header[3]))
      index += count
    }
    // An unresolved path can have both U and M records. Keep the conflict marker.
    try checkPathSpellings(files)
    return Array(
      Dictionary(
        files.map { ($0.path, $0) },
        uniquingKeysWith: {
          $0.status == "U" ? $0 : $1
        }
      ).values)
  }

  func run(
    _ arguments: [String], input: Data? = nil, limit: Int = 16 * 1024 * 1024, indexFile: URL? = nil
  ) throws -> Data {
    var overrides: [String] = []
    if let command = arguments.first, ["diff", "diff-files", "status"].contains(command) {
      // Reading the working tree must not run clean/process filters (including Git LFS).
      let keys = try GitReviewProcess.run(
        root: root,
        arguments: [
          "config", "--null", "--name-only", "--get-regexp", "^filter\\..*\\.(clean|process)$",
        ],
        limit: 1024 * 1024, allowedExitCodes: [0, 1])
      guard let names = String(data: keys, encoding: .utf8) else {
        throw GitReviewError(message: "Git filter configuration is not UTF-8.")
      }
      for key in names.split(separator: "\0") {
        guard !key.contains("="), !key.contains("\n"), !key.contains("\r") else {
          throw GitReviewError(message: "Cannot safely disable this Git filter configuration.")
        }
        overrides += ["-c", "\(key)="]
        if let dot = key.lastIndex(of: ".") {
          overrides += ["-c", "\(key[..<dot]).required=false"]
        }
      }
    }
    return try GitReviewProcess.run(
      root: root, arguments: overrides + arguments, input: input, limit: limit, indexFile: indexFile
    )
  }
}
