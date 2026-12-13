import Foundation
import XCTest

@testable import GalleyProof

final class DraftFilenameIdentityTests: XCTestCase {
  func testTargetLookingOwnersAndRepositoriesUsePositionalGrammar() throws {
    for owner in ["issue-new", "pr-42", "discussion-new-topic", "normal.owner"] {
      for repository in ["issue-new", "pr-42", "discussion-new-topic", "normal_repo"] {
        for host in [nil, "GitHub.Example"] as [String?] {
          let prefix = [host, owner, repository].compactMap { $0 }.joined(separator: "--")
          let url = URL(fileURLWithPath: "/tmp/\(prefix)--pr-123--body.md")
          let expected = GitHubRepositoryContext(
            host: host?.lowercased() ?? "github.com", owner: owner, repository: repository)
          let identity = try XCTUnwrap(DraftFilenameIdentity.parse(url), url.path)
          XCTAssertEqual(identity.repository, expected, url.path)
          XCTAssertEqual(identity.targetKind, .pullRequest, url.path)
          XCTAssertEqual(identity.targetNumber, 123, url.path)
          XCTAssertEqual(identity.suffix, ["body"], url.path)
          XCTAssertEqual(DraftRepositoryParser.repository(for: url), expected, url.path)
          XCTAssertEqual(DraftPostingDescriptor.parse(url)?.repository, expected, url.path)
        }
      }
    }
  }

  func testTargetGrammarAndHostNormalizationAreShared() throws {
    for target in ["issue-1", "pr-0042", "issue-new", "pr-new-topic"] {
      let url = URL(fileURLWithPath: "/tmp/GITHUB.Example--OwNer--Re_po.name--\(target)--body.MD")
      let identity = try XCTUnwrap(DraftFilenameIdentity.parse(url), target)
      XCTAssertEqual(identity.repository.host, "github.example")
      XCTAssertEqual(identity.repository.owner, "OwNer")
      XCTAssertEqual(identity.repository.repository, "Re_po.name")
      XCTAssertEqual(DraftPostingDescriptor.parse(url)?.repository, identity.repository, target)
      XCTAssertEqual(DraftRepositoryParser.repository(for: url), identity.repository, target)
    }
  }

  func testRejectsInvalidNamespaceAndTargetGrammar() {
    for stem in [
      "owner--repo--issue-0--body",
      "owner--repo--pr--body",
      "owner--repo--pr-nope--body",
      "owner--repo--discussion-999999999999999999999999--body",
      "owner--repo--issue---body",
      "owner--repo--unknown-42--body",
      "owner--repo---issue-42--body",
      "owner--repo--issue--body",
      "owner--repo--issue-newish--body",
      "--repo--issue-42--body",
      "owner----issue-42--body",
      "ow ner--repo--issue-42--body",
      "owner--re@po--issue-42--body",
      "git_hub.example--owner--repo--issue-42--body",
      "--owner--repo--issue-42--body",
      "host--extra--owner--repo--issue-42--body",
      "issue-new--repo--not-a-target--body",
    ] {
      let url = URL(fileURLWithPath: "/tmp/\(stem).md")
      XCTAssertNil(DraftFilenameIdentity.parse(url), stem)
      XCTAssertNil(DraftRepositoryParser.repository(for: url), stem)
      XCTAssertNil(DraftPostingDescriptor.parse(url), stem)
    }
  }

  func testEnrichmentSupportsDiscussionsAndNonPostingSuffixes() throws {
    let expected = GitHubRepositoryContext(
      host: "github.com", owner: "issue-new", repository: "pr-42")
    for filename in [
      "issue-new--pr-42--discussion-5--body.md",
      "issue-new--pr-42--discussion-new-topic--body.md",
      "issue-new--pr-42--issue-5.md",
      "issue-new--pr-42--pr-5--evidence.png",
      "issue-new--pr-42--pr-5--body.redraft.md",
      "issue-new--pr-42--pr-5--body.txt",
      "issue-new--pr-42--pr-5--body--topic.md",
      "issue-new--pr-42--issue-new--comment-initial.md",
      "issue-new--pr-42--issue-new---body.md",
    ] {
      let url = URL(fileURLWithPath: "/tmp/\(filename)")
      XCTAssertEqual(DraftRepositoryParser.repository(for: url), expected, filename)
      XCTAssertNil(DraftPostingDescriptor.parse(url), filename)
    }
  }

  func testPostingRetainsNumberedCommentAndExactAnchorPolicies() throws {
    for (suffix, kind, anchor) in [
      ("comment-initial", DraftPostingDescriptor.ContentKind.issueComment, nil),
      ("comment-after-issuecomment-12", .issueComment, 12),
      ("reply-issuecomment-34", .issueComment, 34),
      ("reply-reviewcomment-56", .reviewComment, 56),
    ] as [(String, DraftPostingDescriptor.ContentKind, Int?)] {
      for topic in ["", "--follow-up"] {
        let url = URL(
          fileURLWithPath: "/tmp/GitHub.Example--issue-new--pr-42--pr-5--\(suffix)\(topic).md")
        let descriptor = try XCTUnwrap(DraftPostingDescriptor.parse(url), url.path)
        XCTAssertEqual(descriptor.repository.host, "github.example")
        XCTAssertEqual(descriptor.repository.owner, "issue-new")
        XCTAssertEqual(descriptor.repository.repository, "pr-42")
        XCTAssertEqual(descriptor.artifactNumber, 5)
        XCTAssertEqual(descriptor.contentKind, kind)
        XCTAssertEqual(descriptor.anchorCommentID, anchor)
      }
    }
    for suffix in [
      "body--topic", "body.redraft", "comment-initial.redraft", "comment-initial--topic.redraft",
      "comment-after-issuecomment-0", "reply-issuecomment-nope", "reply-reviewcomment-",
      "reply-reviewcomment-1-topic", "reply-reviewcomment-999999999999999999999999",
    ] {
      let url = URL(fileURLWithPath: "/tmp/owner--repo--pr-5--\(suffix).md")
      XCTAssertNotNil(DraftRepositoryParser.repository(for: url), suffix)
      XCTAssertNil(DraftPostingDescriptor.parse(url), suffix)
    }
  }
}
