import Foundation
import XCTest

@testable import GalleyProof

final class DraftPostingTests: XCTestCase {
  func testParsesBodyAndCommentDraftConventions() throws {
    let issue = try XCTUnwrap(
      DraftPostingDescriptor.parse(
        URL(fileURLWithPath: "/tmp/owner--repo--issue-new-topic--body.md")))
    XCTAssertEqual(issue.repository.host, "github.com")
    XCTAssertEqual(issue.repository.owner, "owner")
    XCTAssertEqual(issue.repository.repository, "repo")
    XCTAssertEqual(issue.artifactKind, .issue)
    XCTAssertNil(issue.artifactNumber)
    XCTAssertEqual(issue.contentKind, .body)

    let reply = try XCTUnwrap(
      DraftPostingDescriptor.parse(
        URL(
          fileURLWithPath:
            "/tmp/github.example--owner--repo--pr-42--reply-reviewcomment-123--follow-up.md"
        )))
    XCTAssertEqual(reply.repository.host, "github.example")
    XCTAssertEqual(reply.artifactKind, .pullRequest)
    XCTAssertEqual(reply.artifactNumber, 42)
    XCTAssertEqual(reply.contentKind, .reviewComment)
    XCTAssertEqual(reply.anchorCommentID, 123)
  }

  func testTargetParsingDoesNotConfuseOwnerOrRepositoryPrefixes() throws {
    let issue = try XCTUnwrap(
      DraftPostingDescriptor.parse(
        URL(fileURLWithPath: "/tmp/owner--issue-tracker--issue-new-topic--body.md")))
    XCTAssertEqual(issue.repository.repository, "issue-tracker")
    XCTAssertEqual(issue.artifactKind, .issue)

    let pullRequest = try XCTUnwrap(
      DraftPostingDescriptor.parse(
        URL(fileURLWithPath: "/tmp/pr-team--repo--pr-42--body.md")))
    XCTAssertEqual(pullRequest.repository.owner, "pr-team")
    XCTAssertEqual(pullRequest.artifactNumber, 42)
  }

  func testRejectsGenericTemporaryAndDiscussionDocuments() {
    for path in [
      "/tmp/readme.md",
      "/tmp/owner--repo--issue-new-topic--body.redraft.md",
      "/tmp/owner--repo--issue-42--comment-initial--follow-up.redraft.md",
      "/tmp/owner--repo--discussion-new-topic--body.md",
      "/tmp/owner--repo--issue-new-topic--comment-initial.md",
    ] {
      XCTAssertNil(DraftPostingDescriptor.parse(URL(fileURLWithPath: path)), path)
    }
  }

  func testBodySnapshotMatchesTitleAndBodyWithOrWithoutSeparator() throws {
    let descriptor = try XCTUnwrap(
      DraftPostingDescriptor.parse(
        URL(fileURLWithPath: "/tmp/owner--repo--issue-new-topic--body.md")))

    let remote = DraftPostingSnapshot(title: "Title", body: "Body")
    for source in ["Title\nBody", "Title\r\n\r\nBody\r\n"] {
      let local = DraftPostingSnapshot(data: Data(source.utf8), descriptor: descriptor)
      XCTAssertEqual(local, remote)
      XCTAssertNotEqual(local, DraftPostingSnapshot(title: "Different title", body: "Body"))
      XCTAssertNotEqual(local, DraftPostingSnapshot(title: "Title", body: "\nBody"))
    }
  }

  func testOnlyOneEmptyLineIsASeparatorInBodyDrafts() throws {
    let descriptor = try XCTUnwrap(
      DraftPostingDescriptor.parse(URL(fileURLWithPath: "/tmp/owner--repo--pr-42--body.md")))

    for (source, expectedBody) in [
      ("Title\n\n\nBody", "\nBody"),
      ("Title\n \t\nBody", " \t\nBody"),
      ("Title\n\n    code\n\n<!-- note -->\n\n", "    code\n\n<!-- note -->\n"),
    ] {
      let local = DraftPostingSnapshot(data: Data(source.utf8), descriptor: descriptor)
      XCTAssertEqual(local.body, expectedBody)
    }
  }

  func testCommentSnapshotKeepsCompleteText() throws {
    let descriptor = try XCTUnwrap(
      DraftPostingDescriptor.parse(
        URL(fileURLWithPath: "/tmp/owner--repo--issue-42--comment-initial.md")))

    let snapshot = DraftPostingSnapshot(
      data: Data("\nFirst line\nSecond line\n".utf8),
      descriptor: descriptor
    )

    XCTAssertNil(snapshot.title)
    XCTAssertEqual(snapshot.body, "\nFirst line\nSecond line")
  }
}
