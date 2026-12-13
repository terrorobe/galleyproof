import Foundation
import XCTest

@testable import GalleyProof

final class GitReviewPreparationTests: XCTestCase {
  func testWholePatchAndBothCommittedSidesArePrepared() throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("a.txt", "old a\n")
    try git.write("b.txt", "old b\n")
    try git.commit("base")
    try git.write("a.txt", "new a\n")
    try git.write("b.txt", "new b\n")
    try git.commit("change")
    let repository = try GitReviewRepository.discover(at: git.root)
    var selection = GitReviewSelection()
    selection.scope = .committed
    let prepared = try repository.prepare(selection)
    XCTAssertTrue(prepared.comparison.patch.contains("diff --git a/a.txt b/a.txt"))
    XCTAssertTrue(prepared.comparison.patch.contains("diff --git a/b.txt b/b.txt"))
    XCTAssertNotNil(prepared.comparison.files.first?.oldObjectID)
    XCTAssertNotNil(prepared.comparison.files.first?.newObjectID)
    let file = try XCTUnwrap(prepared.preloaded["a.txt"])
    XCTAssertEqual(file.content.oldContent, "old a\n")
    XCTAssertEqual(file.content.newContent, "new a\n")
    XCTAssertEqual(file.location.newDigest, ReviewLocation.digest("new a\n"))
    XCTAssertEqual(prepared.preloaded["b.txt"]?.content.newContent, "new b\n")
    XCTAssertEqual(try repository.prepare(selection).patchID, prepared.patchID)
  }

  func testBOMIsPartOfPreloadedOnDemandAndProvisionalAnchorBytes() throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    let plain = Data("cafe\u{301}\r\n".utf8)
    let marked = Data([0xef, 0xbb, 0xbf]) + plain
    let url = git.root.appendingPathComponent("note.txt")
    try marked.write(to: url)
    try git.commit("with BOM")
    try plain.write(to: url)
    try git.commit("without BOM")
    let repository = try GitReviewRepository.discover(at: git.root)
    let selection = GitReviewSelection(scope: .committed)
    let preloaded = try XCTUnwrap(repository.prepare(selection).preloaded["note.txt"])
    let deferred = try repository.prepare(selection, byteLimit: 0)
    XCTAssertNil(deferred.preloaded["note.txt"])
    let file = try XCTUnwrap(deferred.comparison.files.first)
    let onDemand = try repository.prepareFile(file, in: deferred.comparison)
    for prepared in [preloaded, onDemand] {
      XCTAssertEqual(Data(try XCTUnwrap(prepared.content.oldContent).utf8), marked)
      XCTAssertEqual(Data(try XCTUnwrap(prepared.content.newContent).utf8), plain)
      XCTAssertNotEqual(prepared.location.oldDigest, prepared.location.newDigest)
    }
    XCTAssertEqual(onDemand.location.id, preloaded.location.id)

    try marked.write(to: url)
    let local = GitReviewSelection()
    let working = try XCTUnwrap(repository.prepare(local).preloaded[file.path])
    let note = ReviewNote(location: working.location, side: "additions", start: 1, end: 1)
    XCTAssertEqual(Data(try XCTUnwrap(working.content.newContent).utf8), marked)
    XCTAssertEqual(note.mutableAnchorDigest, preloaded.location.oldDigest)
    try git.git(["add", "--", file.path])
    let staged = try repository.compare(GitReviewSelection(scope: .staged))
    let indexed = try repository.prepareFile(try XCTUnwrap(staged.files.first), in: staged)
    XCTAssertTrue(note.shows(in: indexed.location))
    try plain.write(to: url)
    let unstaged = try XCTUnwrap(
      repository.prepare(GitReviewSelection(scope: .unstaged)).preloaded[file.path])
    XCTAssertFalse(note.shows(in: unstaged.location))
    XCTAssertNotEqual(note.mutableAnchorDigest, unstaged.location.newDigest)

    // Invalid bytes must not be repaired to U+FFFD by either loader.
    try Data([0xef, 0xbb, 0xbf, 0xff]).write(to: url)
    try git.commit("invalid UTF-8")
    let invalid = try repository.prepare(selection)
    let invalidFile = try XCTUnwrap(invalid.comparison.files.first)
    XCTAssertNotNil(invalid.preloaded[file.path]?.content.notice)
    XCTAssertThrowsError(
      try repository.readFile(path: invalidFile.path, at: invalid.comparison.newEndpoint))
  }

  func testIndexWorkingTreeAndUnbornInputs() throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("new\tfile.txt", "staged\n")
    try git.git(["add", "."])
    let repository = try GitReviewRepository.discover(at: git.root)
    var selection = GitReviewSelection()
    selection.scope = .staged
    let unborn = try repository.prepare(selection)
    XCTAssertNotNil(unborn.comparison.files.first?.newObjectID)
    XCTAssertEqual(unborn.comparison.totalLineCounts, ReviewLineCounts(additions: 1, deletions: 0))
    XCTAssertEqual(unborn.comparison.filesAwaitingLineCounts, 0)
    XCTAssertEqual(unborn.preloaded["new\tfile.txt"]?.content.newContent, "staged\n")
    try git.commit("base")
    try git.write("new\tfile.txt", "index\n")
    try git.git(["add", "."])
    try git.write("new\tfile.txt", "working\n")
    XCTAssertEqual(
      try repository.prepare(selection).preloaded["new\tfile.txt"]?.content.newContent, "index\n")
    selection.scope = .unstaged
    let unstaged = try repository.prepare(selection)
    XCTAssertEqual(unstaged.preloaded["new\tfile.txt"]?.content.oldContent, "index\n")
    XCTAssertEqual(unstaged.preloaded["new\tfile.txt"]?.content.newContent, "working\n")
    try git.write("untracked.txt", "untracked\n")
    XCTAssertEqual(
      try repository.prepare(selection).preloaded["untracked.txt"]?.content.newContent,
      "untracked\n")
  }

  func testTotalsIncludeRequestedUntrackedTextWithoutDependingOnTheCacheBudget() throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("before.txt", "old\nremoved\n")
    try git.commit("base")
    try git.write("before.txt", "new\n")
    try git.write("new.txt", "first\r\nlast")
    try git.write("empty.txt", "")
    try Data([0, 1]).write(to: git.root.appendingPathComponent("binary"))
    let repository = try GitReviewRepository.discover(at: git.root)
    let all = try repository.prepare(GitReviewSelection(), byteLimit: 0)
    XCTAssertEqual(all.comparison.totalLineCounts, ReviewLineCounts(additions: 3, deletions: 2))
    XCTAssertEqual(all.comparison.filesAwaitingLineCounts, 1)
    let tracked = try repository.prepare(GitReviewSelection(includeUntracked: false), byteLimit: 0)
    XCTAssertEqual(tracked.comparison.totalLineCounts, ReviewLineCounts(additions: 1, deletions: 2))
    XCTAssertEqual(tracked.comparison.filesAwaitingLineCounts, 0)
  }

  func testPreloadBudgetAndInvalidBlobsDoNotHideFiles() throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("base", "base\n")
    try git.commit("base")
    try git.write("a.txt", "a reasonably long addition\n")
    try git.write("b.txt", "another reasonably long addition\n")
    try Data([0, 1, 2]).write(to: git.root.appendingPathComponent("binary"))
    try Data(repeating: 65, count: GitReviewRepository.maximumFileBytes + 1)
      .write(to: git.root.appendingPathComponent("oversized"))
    try git.commit("add files")
    let repository = try GitReviewRepository.discover(at: git.root)
    var selection = GitReviewSelection()
    selection.scope = .committed
    let normal = try repository.prepare(selection)
    XCTAssertNotNil(normal.preloaded["binary"]?.content.notice)
    XCTAssertNotNil(normal.preloaded["oversized"]?.content.notice)
    let bounded = try repository.prepare(selection, byteLimit: 10)
    XCTAssertEqual(bounded.comparison.files, normal.comparison.files)
    // Git counts the oversized tracked text even though the viewer cannot preload it.
    XCTAssertEqual(bounded.comparison.totalLineCounts, ReviewLineCounts(additions: 3, deletions: 0))
    XCTAssertEqual(bounded.comparison.filesAwaitingLineCounts, 0)
    XCTAssertFalse(bounded.comparison.warnings.isEmpty)
    XCTAssertNil(bounded.preloaded["a.txt"])
    let a = try XCTUnwrap(bounded.comparison.files.first { $0.path == "a.txt" })
    XCTAssertEqual(
      try repository.contents(for: a, in: bounded.comparison).newContent,
      "a reasonably long addition\n")
  }

  func testWorkingTreePatchDoesNotRunCleanOrProcessFilters() throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("a.txt", "old\n")
    try git.commit("base")
    let script = git.root.appendingPathComponent("helper.sh")
    let sentinel = git.root.appendingPathComponent("executed")
    try "#!/bin/sh\ntouch '\(sentinel.path)'\n".write(to: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
    try git.git(["config", "filter.evil.clean", script.path])
    try git.git(["config", "filter.evil.process", script.path])
    try git.git(["config", "filter.evil.required", "true"])
    try git.write(".gitattributes", "*.txt filter=evil\n")
    try git.write("a.txt", "new\n")
    let prepared = try GitReviewRepository.discover(at: git.root).prepare(GitReviewSelection())
    XCTAssertEqual(prepared.preloaded["a.txt"]?.content.newContent, "new\n")
    XCTAssertFalse(FileManager.default.fileExists(atPath: sentinel.path))
    try git.git(["config", "filter.evil=name.clean", script.path])
    try git.write(".gitattributes", "*.txt filter=evil=name\n")
    XCTAssertThrowsError(
      try GitReviewRepository.discover(at: git.root).prepare(GitReviewSelection()))
    XCTAssertFalse(FileManager.default.fileExists(atPath: sentinel.path))
  }

  func testPatchOverflowKeepsInventoryAndCountsWithoutPreloadingFiles() throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("before.txt", "rename me\n")
    try git.write("change.txt", "before\n")
    try git.commit("base")
    try git.git(["mv", "before.txt", "after.txt"])
    try git.write("change.txt", "after\n")
    try git.commit("changes")
    let repository = try GitReviewRepository.discover(at: git.root)
    let selection = GitReviewSelection(scope: .committed)
    let exact = try repository.prepare(selection)
    let limited = try repository.prepare(selection, patchByteLimit: 32)
    XCTAssertTrue(limited.comparison.patchOmitted)
    XCTAssertTrue(limited.comparison.patch.isEmpty)
    XCTAssertTrue(limited.preloaded.isEmpty)
    XCTAssertEqual(limited.comparison.files, exact.comparison.files)
    XCTAssertEqual(limited.comparison.totalLineCounts, exact.comparison.totalLineCounts)
    let file = try XCTUnwrap(limited.comparison.files.first { $0.path == "change.txt" })
    XCTAssertEqual(
      try repository.prepareFile(file, in: limited.comparison), exact.preloaded[file.path])
  }

  func testLargeFileConfirmationWorksForCommittedAndWorkingSidesButKeepsAHardLimit() throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    let text = String(repeating: "a", count: GitReviewRepository.maximumFileBytes + 1)
    try git.write("large", text)
    try git.commit("base")
    try git.write("large", text + "b")
    let repo = try GitReviewRepository.discover(at: git.root)
    let prepared = try repo.prepare(GitReviewSelection())
    let file = try XCTUnwrap(prepared.comparison.files.first)
    XCTAssertEqual(prepared.preloaded[file.path]?.content.loadOnRequest, true)
    let read = try repo.prepareFile(file, in: prepared.comparison, allowLargeFile: true)
    XCTAssertEqual(read.content.oldContent?.utf8.count, text.utf8.count)
    XCTAssertEqual(read.content.newContent?.utf8.count, text.utf8.count + 1)
    try Data(repeating: 65, count: GitReviewRepository.confirmedFileBytes + 1).write(
      to: git.root.appendingPathComponent("large"))
    let blocked = try repo.prepareFile(file, in: prepared.comparison, allowLargeFile: true)
    XCTAssertNil(blocked.content.loadOnRequest)
    XCTAssertNil(blocked.content.newContent)
    XCTAssertTrue(blocked.content.notice?.contains("8 MiB") == true)
  }

  func testProcessOutputLimitAndCancellation() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("file.txt", String(repeating: "data\n", count: 10000))
    try git.commit("base")
    XCTAssertThrowsError(
      try GitReviewProcess.run(root: git.root, arguments: ["show", "HEAD:file.txt"], limit: 32))
    let task = Task.detached {
      try Task.checkCancellation()
      return try GitReviewRepository.discover(at: git.root).prepare(GitReviewSelection())
    }
    task.cancel()
    do {
      _ = try await task.value
      XCTFail("Expected cancellation")
    } catch is CancellationError {}
  }
}
