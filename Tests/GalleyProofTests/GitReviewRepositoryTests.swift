import Foundation
import XCTest

@testable import GalleyProof

final class GitReviewRepositoryTests: XCTestCase {
  func testStagedUnstagedAndCombinedAreDifferentComparisons() throws {
    let fixture = try GitReviewFixture()
    defer { fixture.remove() }
    try fixture.write("sample.txt", "base\n")
    try fixture.commit("base")
    try fixture.write("sample.txt", "staged\n")
    try fixture.git(["add", "sample.txt"])
    try fixture.write("sample.txt", "base\n")
    let repository = try GitReviewRepository.discover(at: fixture.root)
    var selection = GitReviewSelection()
    selection.scope = .staged
    let staged = try repository.compare(selection)
    let stagedContent = try repository.contents(for: XCTUnwrap(staged.files.first), in: staged)
    XCTAssertEqual(stagedContent.oldContent, "base\n")
    XCTAssertEqual(stagedContent.newContent, "staged\n")
    selection.scope = .unstaged
    let unstaged = try repository.compare(selection)
    let unstagedContent = try repository.contents(
      for: XCTUnwrap(unstaged.files.first), in: unstaged)
    XCTAssertEqual(unstagedContent.oldContent, "staged\n")
    XCTAssertEqual(unstagedContent.newContent, "base\n")
    selection.scope = .uncommitted
    XCTAssertTrue(try repository.compare(selection).files.isEmpty)
    XCTAssertEqual(try fixture.git(["show", ":sample.txt"]), "staged\n")
  }

  func testBranchBaseDivergenceAndCustomRanges() throws {
    let fixture = try GitReviewFixture()
    defer { fixture.remove() }
    try fixture.write("base.txt", "base\n")
    try fixture.commit("base")
    try fixture.git(["branch", "parent"])
    try fixture.write("task.txt", "task\n")
    try fixture.commit("task")
    try fixture.git(["checkout", "parent"])
    try fixture.write("parent.txt", "parent advanced\n")
    try fixture.commit("parent advanced")
    try fixture.git(["checkout", "main"])
    let repository = try GitReviewRepository.discover(at: fixture.root)
    var selection = GitReviewSelection()
    selection.scope = .committed
    selection.base = "parent"
    selection.sinceDivergence = true
    XCTAssertEqual(try repository.compare(selection).files.map(\.path), ["task.txt"])
    selection.sinceDivergence = false
    XCTAssertEqual(try repository.compare(selection).files.map(\.path), ["parent.txt", "task.txt"])
    selection.scope = .custom
    selection.base = "HEAD~1"
    selection.target = "HEAD"
    let comparison = try repository.compare(selection)
    XCTAssertEqual(comparison.files.map(\.path), ["task.txt"])
    XCTAssertEqual(try repository.branches(), ["main", "parent"])
    XCTAssertEqual(try repository.recentCommits().map(\.subject), ["task", "base"])
    try fixture.write("later.txt", "later\n")
    try fixture.commit("later")
    XCTAssertEqual(
      try repository.contents(for: XCTUnwrap(comparison.files.first), in: comparison).newContent,
      "task\n")
    XCTAssertEqual(
      try repository.trackedPaths(at: comparison.newEndpoint), ["base.txt", "task.txt"])
  }

  func testUnbornHeadUntrackedAndIgnoredFiles() throws {
    let fixture = try GitReviewFixture()
    defer { fixture.remove() }
    try fixture.write(".gitignore", "ignored.txt\n")
    try fixture.write("ignored.txt", "ignore\n")
    try fixture.write("new.txt", "new\n")
    try fixture.git(["add", ".gitignore"])
    let repository = try GitReviewRepository.discover(at: fixture.root)
    var selection = GitReviewSelection()
    XCTAssertEqual(try repository.compare(selection).files.map(\.path), [".gitignore", "new.txt"])
    selection.includeUntracked = false
    XCTAssertEqual(try repository.compare(selection).files.map(\.path), [".gitignore"])
    selection.scope = .staged
    let staged = try repository.compare(selection)
    XCTAssertEqual(staged.oldEndpoint.kind, .empty)
    XCTAssertEqual(
      try repository.contents(for: XCTUnwrap(staged.files.first), in: staged).newContent,
      "ignored.txt\n")
    XCTAssertTrue(try repository.recentCommits().isEmpty)
  }

  func testRenameDeleteAndUnusualPaths() throws {
    let fixture = try GitReviewFixture()
    defer { fixture.remove() }
    try fixture.write("old\tname.txt", "unchanged renamed contents\n")
    try fixture.write("deleted.txt", "deleted\n")
    try fixture.commit("base")
    try fixture.git(["mv", "old\tname.txt", "new\nname.txt"])
    try fixture.git(["rm", "deleted.txt"])
    let repository = try GitReviewRepository.discover(at: fixture.root)
    let comparison = try repository.compare(GitReviewSelection())
    let renamed = try XCTUnwrap(comparison.files.first { $0.status == "R" })
    XCTAssertEqual(renamed.path, "new\nname.txt")
    XCTAssertEqual(renamed.oldPath, "old\tname.txt")
    XCTAssertEqual(comparison.totalLineCounts, ReviewLineCounts(additions: 0, deletions: 1))
    let contents = try repository.contents(for: renamed, in: comparison)
    XCTAssertEqual(contents.oldContent, contents.newContent)
    let deleted = try XCTUnwrap(comparison.files.first { $0.status == "D" })
    XCTAssertNil(try repository.contents(for: deleted, in: comparison).newContent)
  }

  // Use Git objects and the index: the macOS working tree need not represent both spellings.
  private let nfc = "caf\u{e9}.txt", nfd = "cafe\u{301}.txt"

  private func stage(_ name: String, text: String, in git: GitReviewFixture) throws {
    let blob = try git.git(["hash-object", "-w", "--stdin"], input: Data(text.utf8))
      .trimmingCharacters(in: .newlines)
    try git.git(
      ["update-index", "-z", "--index-info"], input: Data("100644 \(blob)\t\(name)\0".utf8))
  }

  private func unstage(_ name: String, in git: GitReviewFixture) throws {
    try git.git(
      ["update-index", "--force-remove", "-z", "--stdin"], input: Data((name + "\0").utf8))
  }

  private func assertPathCollision<T>(
    _ operation: @autoclosure () throws -> T, file: StaticString = #filePath, line: UInt = #line
  ) {
    XCTAssertThrowsError(try operation(), file: file, line: line) { error in
      XCTAssertTrue(
        error.localizedDescription.contains("different UTF-8 bytes"), error.localizedDescription,
        file: file, line: line)
    }
  }

  func testCanonicalPathCollisionsInUnbornIndexCommitAndUnchangedContext() throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    let repository = try GitReviewRepository.discover(at: git.root)
    try stage(nfc, text: "one", in: git)
    try stage(nfd, text: "two", in: git)
    let staged = GitReviewSelection(scope: .staged)
    let index = try repository.resolveEndpoints(staged).new
    assertPathCollision(try repository.compare(staged))
    assertPathCollision(try repository.trackedPaths(at: index))
    XCTAssertEqual(try repository.readFile(path: nfc, at: index), "one")
    XCTAssertEqual(try repository.readFile(path: nfd, at: index), "two")
    try git.git(["commit", "-m", "both names"])
    let root = GitReviewSelection(scope: .custom, base: "HEAD^", target: "HEAD")
    let commit = try repository.resolveEndpoints(root).new
    assertPathCollision(try repository.compare(root))
    assertPathCollision(try repository.trackedPaths(at: commit))
    XCTAssertEqual(try repository.readFile(path: nfc, at: commit), "one")
    XCTAssertEqual(try repository.readFile(path: nfd, at: commit), "two")

    try unstage(nfd, in: git)
    try git.git(["commit", "-m", "one unchanged name"])
    let comparison = try repository.compare(GitReviewSelection(scope: .committed))
    XCTAssertEqual(comparison.files.map { Data($0.path.utf8) }, [Data(nfd.utf8)])
    XCTAssertEqual(
      try repository.trackedPaths(at: comparison.newEndpoint).map { Data($0.utf8) },
      [Data(nfc.utf8)])
    assertPathCollision(
      try RepositoryReviewModel.prepareComparison(
        repository: repository, selection: comparison.selection))

    // Without the original tree, a legacy diff's blob ID cannot disambiguate an old argv read.
    let fresh = try repository.prepare(
      GitReviewSelection(scope: .custom, base: try XCTUnwrap(commit.revision) + "^"))
    let only = try XCTUnwrap(fresh.preloaded[nfc]).location
    let historic = ReviewLocation(
      file: only.file, oldEndpoint: only.oldEndpoint, newEndpoint: commit,
      contentDigest: "e00288fa87084ac101967c814e1dd19954d821994860e302dcfcded8606b75b3",
      newDigest: "3fc4ccfe745870e2c0d99f71f30ff0656c8dedd41cc1d7d3d376b0dbe685e2f3")
    XCTAssertFalse(
      ReviewNote(location: historic, side: "additions", start: 1, end: 1).shows(in: only))
  }

  func testNormalizationOnlyRenameIsAnExplicitCollision() throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    let repository = try GitReviewRepository.discover(at: git.root)
    try stage(nfc, text: "same blob", in: git)
    try git.git(["commit", "-m", "first spelling"])
    try unstage(nfc, in: git)
    try stage(nfd, text: "same blob", in: git)
    try git.git(["commit", "-m", "second spelling"])
    XCTAssertTrue(
      try git.git(["diff", "--name-status", "--find-renames", "HEAD^", "HEAD"]).hasPrefix("R100"))
    assertPathCollision(try repository.compare(GitReviewSelection(scope: .committed)))
  }

  func testCombinedDiffIncludesAnUntrackedReplacementAtTheDeletedPath() throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    let path = "notes\tand changes.txt"
    try git.write(path, "keep\nold\n")
    try git.write("same.txt", "unchanged\n")
    try git.commit("base")
    try git.git(["rm", "--cached", "--", path, "same.txt"])
    try git.write(path, "keep\nnew\nmore\n")
    let repository = try GitReviewRepository.discover(at: git.root)
    for scope in [GitReviewScope.uncommitted, .branchAndLocal] {
      let selection = GitReviewSelection(scope: scope, base: "HEAD")
      let prepared = try repository.prepare(selection)
      let comparison = prepared.comparison
      XCTAssertEqual(comparison.files.map(\.path), [path])
      let file = try XCTUnwrap(comparison.files.first)
      XCTAssertEqual(file.status, "M")
      let loaded = try XCTUnwrap(prepared.preloaded[path])
      XCTAssertEqual(loaded.content.oldContent, "keep\nold\n")
      XCTAssertEqual(loaded.content.newContent, "keep\nnew\nmore\n")
      XCTAssertTrue(comparison.patch.contains("+more\n"))
      XCTAssertFalse(comparison.patch.contains("same.txt"))
      XCTAssertEqual(try repository.prepareFile(file, in: comparison), loaded)
      XCTAssertEqual(comparison.totalLineCounts, ReviewLineCounts(additions: 2, deletions: 1))
      XCTAssertEqual(comparison.filesAwaitingLineCounts, 0)
    }
    for selection in [GitReviewSelection(includeUntracked: false), .init(scope: .staged)] {
      let deleted = try repository.compare(selection)
      XCTAssertEqual(deleted.files.map(\.status), ["D", "D"])
      XCTAssertEqual(deleted.totalLineCounts, ReviewLineCounts(additions: 0, deletions: 3))
    }
    let unstaged = try repository.compare(.init(scope: .unstaged))
    XCTAssertEqual(unstaged.files.map(\.status), ["?", "?"])
    XCTAssertTrue(try git.git(["ls-files", "--cached"]).isEmpty)
  }

  func testReplacementPreservesOtherChangesAndDoesNotWriteTheCheckoutIndex() throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("replaced", "base\n")
    try git.commit("base")
    try git.git(["rm", "replaced"])
    try git.write("replaced", "replacement\n")
    try git.write("added", "staged\n")
    try git.git(["add", "added"])
    try git.write("extra", "untracked\n")
    let index = git.root.appendingPathComponent(".git/index")
    let before = try Data(contentsOf: index)
    let hook = git.root.appendingPathComponent(".git/hooks/post-index-change")
    try git.write(".git/hooks/post-index-change", "#!/bin/sh\ntouch .git/hook-ran\n")
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hook.path)
    try git.git(["config", "core.hooksPath", ".git/hooks"])

    let repository = try GitReviewRepository.discover(at: git.root)
    let comparison = try repository.compare(.init(), patchByteLimit: 32)
    XCTAssertTrue(comparison.patchOmitted)
    XCTAssertEqual(comparison.files.map(\.path), ["added", "extra", "replaced"])
    XCTAssertEqual(comparison.files.map(\.status), ["A", "?", "M"])
    let file = try XCTUnwrap(comparison.files.last)
    XCTAssertEqual(try repository.contents(for: file, in: comparison).newContent, "replacement\n")
    XCTAssertEqual(try Data(contentsOf: index), before)
    let sentinel = git.root.appendingPathComponent(".git/hook-ran")
    XCTAssertFalse(FileManager.default.fileExists(atPath: sentinel.path))
  }

  func testUntrackedNameCannotHideBehindAnEquivalentDeletedPath() throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    let repository = try GitReviewRepository.discover(at: git.root)
    try git.write(nfc, "untracked")
    let name = String(try git.git(["ls-files", "--others", "--exclude-standard", "-z"]).dropLast())
    let tracked = name.utf8.elementsEqual(nfc.utf8) ? nfd : nfc
    try stage(tracked, text: "old", in: git)
    try git.git(["commit", "-m", "tracked spelling"])
    try unstage(tracked, in: git)
    let changed = try repository.compare(GitReviewSelection(includeUntracked: false))
    XCTAssertEqual(changed.files.map { Data($0.path.utf8) }, [Data(tracked.utf8)])
    assertPathCollision(try repository.compare(GitReviewSelection(includeUntracked: true)))
  }

  func testLeadingBOMInFirstListedPathIsPartOfItsName() throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    let name = "\u{feff}file.txt"
    let repository = try GitReviewRepository.discover(at: git.root)
    try git.write(name, "source")
    let untracked = try repository.compare(GitReviewSelection())
    XCTAssertEqual(untracked.files.map { Data($0.path.utf8) }, [Data(name.utf8)])
    try git.commit("tracked")
    let commit = try repository.resolveEndpoints(GitReviewSelection(scope: .custom, base: "HEAD^"))
      .new
    XCTAssertEqual(try repository.trackedPaths(at: commit).map { Data($0.utf8) }, [Data(name.utf8)])
  }

  func testUnsafePathsBinaryLargeFilesAndSymlinks() throws {
    let fixture = try GitReviewFixture()
    defer { fixture.remove() }
    let repository = try GitReviewRepository.discover(at: fixture.root)
    let working = GitReviewEndpoint(kind: .workingTree, revision: nil, label: "Working")
    XCTAssertThrowsError(try repository.readFile(path: "../outside", at: working))
    XCTAssertThrowsError(try repository.readFile(path: "/etc/passwd", at: working))
    try Data([0, 1, 2]).write(to: fixture.root.appendingPathComponent("binary"))
    XCTAssertThrowsError(try repository.readFile(path: "binary", at: working))
    try Data(repeating: 65, count: GitReviewRepository.maximumFileBytes + 1)
      .write(to: fixture.root.appendingPathComponent("large"))
    XCTAssertThrowsError(try repository.readFile(path: "large", at: working))
    try FileManager.default.createSymbolicLink(
      atPath: fixture.root.appendingPathComponent("link").path, withDestinationPath: "/etc/passwd")
    XCTAssertEqual(try repository.readFile(path: "link", at: working), "/etc/passwd")
    try FileManager.default.createSymbolicLink(
      atPath: fixture.root.appendingPathComponent("escape").path, withDestinationPath: "/etc")
    XCTAssertThrowsError(try repository.readFile(path: "escape/passwd", at: working))
    var selection = GitReviewSelection()
    selection.scope = .custom
    selection.base = "--help"
    XCTAssertThrowsError(try repository.compare(selection))
  }

  func testModesAndUnmergedPathsRemainVisible() throws {
    let fixture = try GitReviewFixture()
    defer { fixture.remove() }
    try fixture.write("script.sh", "base\n")
    try fixture.commit("base")
    try fixture.git(["config", "core.filemode", "true"])
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o755],
      ofItemAtPath: fixture.root.appendingPathComponent("script.sh").path)
    let repository = try GitReviewRepository.discover(at: fixture.root)
    let changedMode = try XCTUnwrap(repository.compare(GitReviewSelection()).files.first)
    XCTAssertEqual(changedMode.oldMode, "100644")
    XCTAssertEqual(changedMode.newMode, "100755")
    try fixture.git(["checkout", "--", "script.sh"])
    try fixture.git(["checkout", "-b", "other"])
    try fixture.write("script.sh", "other\n")
    try fixture.commit("other")
    try fixture.git(["checkout", "main"])
    try fixture.write("script.sh", "main\n")
    try fixture.commit("main")
    XCTAssertThrowsError(try fixture.git(["merge", "other"]))
    var selection = GitReviewSelection()
    selection.scope = .unstaged
    let conflict = try repository.compare(selection)
    XCTAssertEqual(conflict.files.map(\.status), ["U"])
    XCTAssertFalse(conflict.warnings.isEmpty)
    XCTAssertNotNil(
      try repository.contents(for: XCTUnwrap(conflict.files.first), in: conflict).notice)
  }

  func testConfiguredExternalHelpersAreNotRun() throws {
    let fixture = try GitReviewFixture()
    defer { fixture.remove() }
    try fixture.write("text.txt", "base\n")
    try fixture.commit("base")
    try fixture.write("text.txt", "changed\n")
    let sentinel = fixture.root.appendingPathComponent("executed")
    let script = fixture.root.appendingPathComponent("helper.sh")
    try "#!/bin/sh\ntouch '\(sentinel.path)'\n".write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    try fixture.git(["config", "diff.external", script.path])
    try fixture.git(["config", "core.fsmonitor", script.path])
    try fixture.git(["config", "diff.custom.textconv", script.path])
    try fixture.write(".gitattributes", "*.txt diff=custom\n")
    let repository = try GitReviewRepository.discover(at: fixture.root)
    let comparison = try repository.compare(GitReviewSelection())
    let file = try XCTUnwrap(comparison.files.first { $0.path == "text.txt" })
    XCTAssertEqual(try repository.contents(for: file, in: comparison).newContent, "changed\n")
    XCTAssertFalse(FileManager.default.fileExists(atPath: sentinel.path))
  }

  func testWorkingTreeFingerprintUsesTheReadOnlyFilterConfigurationGuard() throws {
    let fixture = try GitReviewFixture()
    defer { fixture.remove() }
    // No filter program. This name cannot safely be expressed as a Git -c override.
    try fixture.git(["config", "filter.ambiguous=name.process", ""])
    let repository = try GitReviewRepository.discover(at: fixture.root)
    XCTAssertThrowsError(try repository.changeFingerprint()) { error in
      XCTAssertEqual(
        error.localizedDescription, "Cannot safely disable this Git filter configuration.")
    }
  }

  func testCommitPicksCompareWithTheParentOrTheEmptyTreeOfARootCommit() throws {
    let fixture = try GitReviewFixture()
    defer { fixture.remove() }
    try fixture.write("first.txt", "one\n")
    try fixture.commit("first")
    let repository = try GitReviewRepository.discover(at: fixture.root)
    let last = GitReviewSelection(scope: .custom, base: "HEAD^", target: "HEAD")
    let root = try repository.compare(last)
    XCTAssertEqual(root.oldEndpoint.kind, .empty)
    XCTAssertEqual(root.files.map(\.path), ["first.txt"])
    XCTAssertEqual(root.files.first?.status, "A")
    let content = try repository.contents(for: XCTUnwrap(root.files.first), in: root)
    XCTAssertNil(content.oldContent)
    XCTAssertEqual(content.newContent, "one\n")
    // Pinned endpoints of a root commit validate without consulting HEAD again.
    let pinned = try repository.compare(
      last, endpoints: GitReviewEndpoints(old: root.oldEndpoint, new: root.newEndpoint))
    XCTAssertEqual(pinned.files.map(\.path), ["first.txt"])

    let first = try fixture.git(["rev-parse", "HEAD"]).trimmingCharacters(in: .newlines)
    try fixture.write("second.txt", "two\n")
    try fixture.commit("second")
    try fixture.write("third.txt", "three\n")
    try fixture.commit("third")
    let third = try fixture.git(["rev-parse", "HEAD"]).trimmingCharacters(in: .newlines)
    XCTAssertEqual(try repository.compare(last).files.map(\.path), ["third.txt"])
    let range = GitReviewSelection(scope: .custom, base: first + "^", target: third)
    XCTAssertEqual(
      try repository.compare(range).files.map(\.path), ["first.txt", "second.txt", "third.txt"])
    let middle = GitReviewSelection(scope: .custom, base: "HEAD~1^", target: "HEAD~1")
    XCTAssertEqual(try repository.compare(middle).files.map(\.path), ["second.txt"])
  }

  func testCommitMenusKeepEmptySubjectsAndExcludeSignatureDiagnostics() throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("a.txt", "base\n")
    try git.commit("oldest")
    let oldest = try git.git(["rev-parse", "HEAD"]).trimmingCharacters(in: .newlines)
    try git.git(["commit", "--allow-empty", "--allow-empty-message", "-m", ""])
    let empty = try git.git(["rev-parse", "HEAD"]).trimmingCharacters(in: .newlines)
    // A signature header exercises log.showSignature without using a real key or keyring.
    let tree = try git.git(["rev-parse", "HEAD^{tree}"]).trimmingCharacters(in: .newlines)
    let payload = """
      tree \(tree)
      parent \(empty)
      author Test <test@example.invalid> 1700000000 +0000
      committer Test <test@example.invalid> 1700000000 +0000
      gpgsig -----BEGIN SSH SIGNATURE-----
       fixture
       -----END SSH SIGNATURE-----

      newest

      """
    let newest = try git.git(
      ["hash-object", "-w", "-t", "commit", "--stdin"], input: Data(payload.utf8)
    )
    .trimmingCharacters(in: .newlines)
    try git.git(["update-ref", "HEAD", newest])
    try git.git(["config", "log.showSignature", "true"])
    try git.git(["config", "gpg.ssh.program", "/usr/bin/false"])
    let repository = try GitReviewRepository.discover(at: git.root)
    for commits in [try repository.history(limit: 3), try repository.recentCommits()] {
      XCTAssertEqual(commits.map(\.revision), [newest, empty, oldest])
      XCTAssertEqual(commits.map(\.subject), ["newest", "", "oldest"])
      XCTAssertEqual(commits.first?.date, Date(timeIntervalSince1970: 1_700_000_000))
    }
  }

  func testIndexLookupDoesNotInterpretPathPrefixAsAStage() throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("x", "plain\n")
    try git.write("0:x", "prefixed\n")
    try git.git(["add", "--all"])
    let repository = try GitReviewRepository.discover(at: git.root)
    let index = try repository.resolveEndpoints(.init(scope: .staged)).new
    XCTAssertEqual(try repository.readFile(path: "0:x", at: index), "prefixed\n")
  }

  func testHistoryAndBaseDetectionStayLocalAndIgnoreTheTopicUpstream() throws {
    let fixture = try GitReviewFixture()
    defer { fixture.remove() }
    let repository = try GitReviewRepository.discover(at: fixture.root)
    XCTAssertEqual(try repository.history(limit: 10), [])
    try fixture.write("base.txt", "base\n")
    try fixture.commit("base")
    let base = try fixture.git(["rev-parse", "HEAD"]).trimmingCharacters(in: .newlines)
    try fixture.git(["checkout", "-b", "topic"])
    try fixture.write("one.txt", "one\n")
    try fixture.commit("one")
    try fixture.write("two.txt", "two\n")
    try fixture.commit("two")
    XCTAssertEqual(try repository.history(limit: 10).map(\.subject), ["two", "one", "base"])
    XCTAssertEqual(try repository.history(limit: 2).map(\.subject), ["two", "one"])
    // A sole local main is the base; the topic's own upstream never is.
    try fixture.git(["remote", "add", "origin", "https://example.invalid/repo.git"])
    try fixture.git(["update-ref", "refs/remotes/origin/topic", "HEAD"])
    try fixture.git(["branch", "--set-upstream-to", "origin/topic"])
    XCTAssertEqual(repository.detectBase(), "main")
    XCTAssertEqual(repository.mergeBase("main"), base)
    XCTAssertNil(repository.mergeBase("missing"))
    try fixture.git(["branch", "master", base])
    XCTAssertNil(repository.detectBase())
    try fixture.git(["update-ref", "refs/remotes/origin/main", base])
    try fixture.git(["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main"])
    XCTAssertEqual(repository.detectBase(), "origin/main")
    XCTAssertEqual(try repository.remoteBranches(), ["origin/main", "origin/topic"])
  }

  func testFingerprintsReadOnlyRelevantMutableInputs() throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    let repository = try GitReviewRepository.discover(at: git.root)
    let staged = GitReviewSelection(scope: .staged)
    let excluded = GitReviewSelection(scope: .uncommitted, includeUntracked: false)
    let included = GitReviewSelection(scope: .unstaged, includeUntracked: true)
    try git.write("tracked", "base\n")
    try git.git(["add", "tracked"])
    let emptyPins = try repository.resolveEndpoints(excluded)
    XCTAssertEqual(emptyPins.old.kind, .empty)
    // The pinned empty base stays empty after the first commit. Its mutable right side still
    // uses this selection's inclusion flag, not HEAD's status or the workspace default.
    try git.commit("first")
    let stagedBefore = try repository.changeFingerprint(for: staged)
    let workingBefore = try repository.changeFingerprint(for: excluded, endpoints: emptyPins)
    let includedBefore = try repository.changeFingerprint(for: included)
    try git.write("new", "a\n")
    let added = try repository.changeFingerprint(for: included)
    XCTAssertNotEqual(added, includedBefore)
    try git.write("new", "b\n")
    XCTAssertNotEqual(try repository.changeFingerprint(for: included), added)
    XCTAssertEqual(
      try repository.changeFingerprint(for: excluded, endpoints: emptyPins), workingBefore)
    try git.write("tracked", "one\n")
    let edited = try repository.changeFingerprint(for: excluded, endpoints: emptyPins)
    XCTAssertNotEqual(edited, workingBefore)
    try git.write("tracked", "two\n")
    XCTAssertNotEqual(try repository.changeFingerprint(for: excluded, endpoints: emptyPins), edited)
    XCTAssertEqual(try repository.changeFingerprint(for: staged), stagedBefore)
    try git.git(["add", "tracked"])
    let stagedEdit = try repository.changeFingerprint(for: staged)
    XCTAssertNotEqual(stagedEdit, stagedBefore)
    try git.write("tracked", "six\n")
    try git.git(["add", "tracked"])
    XCTAssertNotEqual(try repository.changeFingerprint(for: staged), stagedEdit)
  }

  func testWorkingTreeFingerprintTracksDisplayedBytesEvenWhenGitNormalizesThem() throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write(".gitattributes", "tracked text eol=lf\n")
    try git.write("tracked", "base\n")
    try git.commit("base")
    try git.write("tracked", "staged\n")
    try git.git(["add", "tracked"])
    let repository = try GitReviewRepository.discover(at: git.root)
    let before = try repository.changeFingerprint()
    try git.write("tracked", "staged\r\n")
    XCTAssertNotEqual(try repository.changeFingerprint(), before)
    XCTAssertEqual(
      try repository.prepare(.init()).preloaded["tracked"]?.content.newContent, "staged\r\n")
  }

  func testFingerprintsFollowOnlyTheActualBaseAndTargetRefs() throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("tracked", "first\n")
    try git.commit("first")
    try git.git(["branch", "left"])
    try git.write("tracked", "second\n")
    try git.commit("second")
    try git.git(["branch", "right"])
    let repository = try GitReviewRepository.discover(at: git.root)
    let custom = GitReviewSelection(scope: .custom, base: "left", target: "right")
    let pinned = try repository.resolveEndpoints(custom)
    let original = try repository.changeFingerprint(for: custom)
    let fixed = try repository.changeFingerprint(for: custom, endpoints: pinned)
    let unstaged = GitReviewSelection(scope: .unstaged)
    let staged = GitReviewSelection(scope: .staged)
    let unstagedBefore = try repository.changeFingerprint(for: unstaged)
    let stagedBefore = try repository.changeFingerprint(for: staged)
    let stagedPins = try repository.resolveEndpoints(staged)
    let pinnedIndex = try repository.changeFingerprint(for: staged, endpoints: stagedPins)
    let committed = GitReviewSelection(scope: .committed, base: "left", target: "right")
    let committedBefore = try repository.changeFingerprint(for: committed)
    try git.git(["update-ref", "HEAD", "left"])
    XCTAssertNotEqual(try repository.changeFingerprint(for: committed), committedBefore)
    XCTAssertEqual(
      try repository.changeFingerprint(for: staged, endpoints: stagedPins), pinnedIndex)
    XCTAssertEqual(try repository.changeFingerprint(for: unstaged), unstagedBefore)
    XCTAssertNotEqual(try repository.changeFingerprint(for: staged), stagedBefore)
    try git.write("tracked", "index\n")
    try git.git(["add", "tracked"])
    try git.write("untracked", "new\n")
    XCTAssertEqual(try repository.changeFingerprint(for: custom), original)
    try git.git(["branch", "-f", "right", "left"])
    let targetMoved = try repository.changeFingerprint(for: custom)
    XCTAssertNotEqual(targetMoved, original)
    try git.git(["branch", "-f", "left", try XCTUnwrap(pinned.new.revision)])
    XCTAssertNotEqual(try repository.changeFingerprint(for: custom), targetMoved)
    XCTAssertEqual(try repository.changeFingerprint(for: custom, endpoints: pinned), fixed)
  }

  func testFingerprintSeparatesMovedBaseTipAndChangedAncestry() throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("base", "shared\n")
    try git.commit("base")
    try git.git(["checkout", "-b", "parent"])
    try git.write("left", "left\n")
    try git.commit("left")
    try git.git(["checkout", "main"])
    try git.write("right", "right\n")
    try git.commit("right")
    let repository = try GitReviewRepository.discover(at: git.root)
    let selection = GitReviewSelection(
      scope: .branchAndLocal, base: "parent", sinceDivergence: true)
    let original = try repository.changeFingerprint(for: selection)
    let ancestor = try XCTUnwrap(repository.mergeBase("parent"))
    try git.git(["branch", "-f", "parent", ancestor])
    let moved = try repository.changeFingerprint(for: selection)
    XCTAssertEqual(repository.mergeBase("parent"), ancestor)
    XCTAssertNotEqual(moved, original)
    // The tips stay fixed; the shallow boundary makes their common ancestor unavailable.
    try git.write(".git/shallow", try XCTUnwrap(repository.headRevision()) + "\n")
    XCTAssertNil(repository.mergeBase("parent"))
    XCTAssertNotEqual(try repository.changeFingerprint(for: selection), moved)
  }

  func testNamedPiBasesExcludeCommitIDsAndRevisionExpressions() {
    func base(_ value: String, _ scope: GitReviewScope = .branchAndLocal) -> String? {
      ReviewComparisonPreference.namedBase(
        of: GitReviewSelection(scope: scope, base: value, sinceDivergence: true))
    }
    XCTAssertEqual(base("main"), "main")
    XCTAssertEqual(base("origin/main"), "origin/main")
    XCTAssertEqual(base("sample-user/parent", .committed), "sample-user/parent")
    XCTAssertNil(base("main", .custom))
    XCTAssertNil(base("HEAD"))
    XCTAssertNil(base("HEAD~1"))
    XCTAssertNil(base("main@{upstream}"))
    XCTAssertNil(base("db4ec028"))
    XCTAssertNil(base(String(repeating: "a", count: 40)))
  }
}

struct GitReviewFixture {
  let root: URL

  init() throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent("review-test-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try git(["-c", "init.defaultRefFormat=files", "init", "-b", "main"])
    try git(["config", "user.name", "Review Test"])
    try git(["config", "user.email", "review@example.invalid"])
    try git(["config", "commit.gpgsign", "false"])
    try git(["config", "core.hooksPath", "/dev/null"])
  }

  func remove() { try? FileManager.default.removeItem(at: root) }

  func write(_ path: String, _ content: String) throws {
    let target = root.appendingPathComponent(path)
    try FileManager.default.createDirectory(
      at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
    try content.write(to: target, atomically: true, encoding: .utf8)
  }

  func commit(_ message: String) throws {
    try git(["add", "--all"])
    try git(["commit", "-m", message])
  }

  @discardableResult
  func git(_ arguments: [String], input: Data? = nil) throws -> String {
    let process = Process()
    let output = Pipe()
    let stdin = input.map { _ in Pipe() }
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.arguments = ["-C", root.path] + arguments
    process.standardInput = stdin?.fileHandleForReading ?? FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try process.run()
    if let stdin, let input {
      try stdin.fileHandleForWriting.write(contentsOf: input)
      try stdin.fileHandleForWriting.close()
    }
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
      throw GitReviewError(message: "Test git command failed: \(arguments)")
    }
    return String(decoding: data, as: UTF8.self)
  }
}
