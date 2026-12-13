import Darwin
import Foundation

/// The index owns membership; the tree at HEAD independently owns the comparison baseline.
enum DocumentGitStatus: Equatable, Sendable {
  enum Head: Equatable, Sendable {
    case missing
    case blob(Data)
    case unavailable(String)
  }

  case untracked
  case tracked(URL, Head)
  case unavailable(String)

  var checkout: URL? {
    if case .tracked(let checkout, _) = self { return checkout }
    return nil
  }
  var tracked: Bool { checkout != nil }

  var issue: String? {
    switch self {
    case .unavailable(let message): "Could not check Git tracking: \(message)"
    case .tracked(_, .unavailable(let message)): "Could not read the file at HEAD: \(message)"
    default: nil
    }
  }

  static func read(_ file: URL, checkout: URL, gitDirectory: URL) -> Self {
    let path = file.pathComponents.dropFirst(checkout.pathComponents.count).joined(separator: "/")
    func run(_ arguments: [String], limit: Int) throws -> Data {
      // A broken nested checkout must not fall through to its parent repository.
      try GitReviewProcess.run(
        root: checkout,
        arguments: [
          "--git-dir", gitDirectory.path, "--work-tree", checkout.path, "--literal-pathspecs",
        ] + arguments, limit: limit)
    }
    do {
      if try run(["ls-files", "-z", "--", path], limit: 16_384).isEmpty { return .untracked }
    } catch { return .unavailable(error.localizedDescription) }

    do {
      let object: Data
      do {
        object = try run(["ls-tree", "--object-only", "HEAD", "--", path], limit: 128)
      } catch {
        // A missing symbolic referent proves an unborn HEAD. A broken ref or object does not.
        let branch = String(
          decoding: try run(["symbolic-ref", "-q", "HEAD"], limit: 4096), as: UTF8.self
        )
        .trimmingCharacters(in: .newlines)
        do {
          _ = try run(["show-ref", "--verify", "--quiet", "--", branch], limit: 128)
        } catch let refError as GitReviewError where refError.exitStatus == 1 {
          return .tracked(checkout, .missing)
        }
        throw error
      }
      guard !object.isEmpty else { return .tracked(checkout, .missing) }
      let oid = String(decoding: object, as: UTF8.self).trimmingCharacters(in: .newlines)
      return .tracked(
        checkout,
        .blob(try run(["cat-file", "blob", oid], limit: GitReviewRepository.maximumFileBytes)))
    } catch { return .tracked(checkout, .unavailable(error.localizedDescription)) }
  }
}

/// Cheap enough to verify at a capture boundary, before a Git directory notification arrives.
/// Nil is an unreadable index, not an empty index. Git replaces the index by rename.
private enum GitFileStamp: Equatable {
  case missing
  case directory(dev_t, ino_t)
  case file(dev_t, ino_t, off_t, Int, Int)

  init?(_ url: URL) {
    var info = stat()
    if lstat(url.path, &info) == 0 {
      if info.st_mode & S_IFMT == S_IFLNK, stat(url.path, &info) != 0 { return nil }
      self =
        info.st_mode & S_IFMT == S_IFDIR
        ? .directory(info.st_dev, info.st_ino)
        : .file(
          info.st_dev, info.st_ino, info.st_size, info.st_ctimespec.tv_sec,
          info.st_ctimespec.tv_nsec)
    } else if errno == ENOENT {
      self = .missing
    } else {
      return nil
    }
  }
}

/// One path-scoped read at a time, on the bounded document IO pool. A watcher is only a wakeup:
/// the index identity is checked again at capture and completion, including before event delivery.
@MainActor
final class DocumentGitTracking {
  typealias Capture = (data: Data, date: Date)
  private struct Worktree: Equatable {
    let root: URL
    let marker: GitFileStamp?

    static func enclosing(_ url: URL) -> Self? {
      var directory = url.deletingLastPathComponent()
      while true {
        let stamp = GitFileStamp(directory.appendingPathComponent(".git"))
        // An inaccessible marker needs a Git check too; only ENOENT proves absence.
        if stamp != .missing { return Self(root: directory, marker: stamp) }
        if directory.path == "/" { return nil }
        directory.deleteLastPathComponent()
      }
    }
  }

  private static let events = DispatchQueue(label: "GalleyProof.document-git", qos: .utility)
  private let file: URL
  private let limit: Int
  private let receive: (DocumentGitStatus, [Capture]) -> Void
  private var worktree: Worktree?
  private var gitDirectory: URL?
  private var watcher: RepositoryChangeWatcher?
  private var index: GitFileStamp?
  private var status: DocumentGitStatus = .untracked
  private var pending: [Capture] = []
  private var read: Task<Void, Never>?
  private var reread = false
  private var closed = false

  init(file: URL, limit: Int, receive: @escaping (DocumentGitStatus, [Capture]) -> Void) {
    self.file = file
    self.limit = limit
    self.receive = receive
  }

  func close() {
    closed = true
    read?.cancel()
    read = nil
    watcher = nil
    pending.removeAll()
  }

  private var currentWorktree: Worktree? {
    // Do not turn temporary disappearance of a known checkout into permission to persist.
    Worktree.enclosing(file) ?? worktree.map { Worktree(root: $0.root, marker: .missing) }
  }

  func refresh(force: Bool = false) {
    guard !closed, let tree = currentWorktree else { return }
    let moved = tree != worktree
    if moved {
      worktree = tree
      gitDirectory = nil
      watcher = nil
      pending.removeAll()
    }
    let changed = updateIndex()
    let needsRetry = watcher == nil || (!status.tracked && status.issue != nil)
    if moved || changed || force || (read == nil && needsRetry) {
      requestRead(tree)
    }
  }

  var isUntracked: Bool {
    worktree == nil || (read == nil && status == .untracked && index != nil)
  }

  /// Confirmed captures can be retried later, independently of subsequent Git ownership.
  func accepts(_ capture: Capture) -> Bool {
    guard !closed else { return false }
    if let worktree, updateIndex() { requestRead(worktree) }
    if isUntracked { return true }
    if index != nil, read != nil || (status.issue != nil && !status.tracked) {
      pending.append(capture)
      if pending.count > limit { pending.removeFirst() }
    }
    return false
  }

  @discardableResult
  private func updateIndex() -> Bool {
    guard let directory = gitDirectory ?? worktree?.root.appendingPathComponent(".git") else {
      return false
    }
    let stamp = GitFileStamp(directory.appendingPathComponent("index"))
    guard stamp != index else { return false }
    index = stamp
    // A later untracked result must not authorize bytes observed under a different index.
    pending.removeAll()
    return true
  }

  private func requestRead(_ tree: Worktree) {
    guard read == nil else {
      reread = true
      return
    }
    reread = false
    read = Task { [weak self, file] in
      guard let self, !Task.isCancelled else { return }
      if watcher == nil {
        let dirs = await DocumentObservationIO.perform {
          guard let repo = try? GitReviewRepository.discover(at: tree.root),
            repo.root.path == tree.root.path
          else { return [URL]() }
          return repo.gitDirectories()
        }
        guard !Task.isCancelled else { return }
        if let first = dirs.first, tree == worktree {
          gitDirectory = first
          updateIndex()
          watcher = RepositoryChangeWatcher(
            gitDirectories: dirs, queue: Self.events
          ) { [weak self] _ in
            Task { @MainActor [weak self] in
              guard let self else { return }
              // Ref-only events cannot affect a confirmed untracked path.
              refresh(force: status.tracked || read != nil)
            }
          }
        } else {
          finish(.unavailable("Checkout unavailable."), tree: tree)
          return
        }
      }
      guard let gitDirectory else {
        finish(.unavailable("Checkout unavailable."), tree: tree)
        return
      }
      let result = await DocumentObservationIO.perform {
        DocumentGitStatus.read(file, checkout: tree.root, gitDirectory: gitDirectory)
      }
      guard !Task.isCancelled else { return }
      finish(result, tree: tree)
    }
  }

  private func finish(_ result: DocumentGitStatus, tree: Worktree) {
    read = nil
    let changed = updateIndex()
    if changed || reread || tree != currentWorktree {
      refresh(force: true)
      return
    }
    status = result == .untracked && index == nil ? .unavailable("Index unavailable.") : result
    let confirmed = status == .untracked ? pending : []
    if status.issue == nil || status.tracked { pending.removeAll() }
    receive(status, confirmed)
  }
}
