import Foundation
import XCTest

@testable import GalleyProof

final class GitHubPostingAPITests: XCTestCase {
  func testHydratesReducedPullRequestEventPayload() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "galley-posting-api-pr-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let executable = directory.appendingPathComponent("gh")
    let script = """
      #!/bin/sh
      case "$*" in
        *'/users/sample-user/events'*)
          printf 'HTTP/2.0 200 OK\r\netag: "pr"\r\nx-poll-interval: 60\r\n\r\n'
          printf '%s' '[{"type":"PullRequestEvent","repo":{"name":"sample-user/test"},"payload":{"action":"opened","number":7,"pull_request":{"url":"https://api.github.com/repos/sample-user/test/pulls/7","id":70,"number":7,"head":{},"base":{}}}}]'
          ;;
        *'/repos/sample-user/test/issues/7'*)
          printf 'HTTP/2.0 200 OK\r\n\r\n'
          printf '%s' '{"number":7,"title":"PR title","body":"PR body","html_url":"https://github.com/sample-user/test/pull/7","url":"https://api.github.com/repos/sample-user/test/issues/7","created_at":"2026-09-14T12:00:00Z","user":{"login":"sample-user"},"pull_request":{}}'
          ;;
      esac
      """
    try script.write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o755], ofItemAtPath: executable.path)
    let api = GitHubPostingAPI(executableURL: executable, commandTimeout: 2)

    let feed = try await api.activityFeed(host: "github.com", login: "sample-user", etag: nil)

    XCTAssertEqual(feed.candidates.count, 1)
    XCTAssertEqual(feed.candidates[0].artifactKind, .pullRequest)
    XCTAssertEqual(feed.candidates[0].artifactNumber, 7)
    XCTAssertEqual(feed.candidates[0].title, "PR title")
  }

  func testDirectRequestsAlsoPreserveServerBackoffHeaders() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "galley-posting-api-direct-backoff-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let executable = directory.appendingPathComponent("gh")
    let api = GitHubPostingAPI(executableURL: executable, commandTimeout: 2)
    let descriptor = try XCTUnwrap(
      DraftPostingDescriptor.parse(
        URL(fileURLWithPath: "/tmp/sample-user--test--issue-42--body.md")))

    let reset = Int(Date().timeIntervalSince1970) + 3600
    for (status, remaining, retry) in [
      (404, 4999, ""), (429, 4999, "retry-after: 300\r\n"), (403, 0, ""),
    ] {
      let script = """
        #!/bin/sh
        printf 'HTTP/2.0 \(status)\r\nx-ratelimit-remaining: \(remaining)\r\nx-ratelimit-reset: \(reset)\r\n\(retry)\r\n'
        exit 1
        """
      try script.write(to: executable, atomically: true, encoding: .utf8)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o755], ofItemAtPath: executable.path)
      do {
        _ = try await api.fetchNumbered(descriptor)
        XCTFail("Expected HTTP \(status)")
      } catch let error as GitHubPostingAPIRequestError {
        XCTAssertEqual(error.status, status)
        if remaining == 0 {
          let delay = try XCTUnwrap(error.retryAfter)
          XCTAssertEqual(Date().timeIntervalSince1970 + delay, Double(reset), accuracy: 3)
        } else {
          XCTAssertEqual(error.retryAfter, retry.isEmpty ? nil : 300)
        }
      }
    }
  }

  func testPreservesServerBackoffHeadersInErrors() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "galley-posting-api-backoff-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let executable = directory.appendingPathComponent("gh")
    let script = """
      #!/bin/sh
      printf 'HTTP/2.0 429 Too Many Requests\r\nretry-after: 120\r\nx-poll-interval: 90\r\n\r\n'
      exit 1
      """
    try script.write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o755], ofItemAtPath: executable.path)
    let api = GitHubPostingAPI(executableURL: executable, commandTimeout: 2)

    do {
      _ = try await api.activityFeed(host: "github.com", login: "sample-user", etag: nil)
      XCTFail("Expected rate-limit response")
    } catch let error as GitHubPostingAPIRequestError {
      XCTAssertEqual(error.status, 429)
      XCTAssertEqual(error.retryAfter, 120)
      XCTAssertEqual(error.minimumPollInterval, 90)
    }
  }

  func testActivityFeedParsesPrivateIssueAndConditionalNotModified() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "galley-posting-api-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let executable = directory.appendingPathComponent("gh")
    let script = """
      #!/bin/sh
      case "$*" in
        *If-None-Match*)
          printf 'HTTP/2.0 304 Not Modified\r\netag: "next"\r\nx-poll-interval: 75\r\n\r\n'
          exit 1
          ;;
        *)
          printf 'HTTP/2.0 200 OK\r\netag: "first"\r\nx-poll-interval: 60\r\n\r\n'
          cat <<'JSON'
      [{"id":"1","type":"IssuesEvent","actor":{"login":"sample-user"},"repo":{"name":"sample-user/test"},"payload":{"action":"opened","issue":{"number":42,"title":"Title","body":"\\nBody\\n","html_url":"https://github.com/sample-user/test/issues/42","url":"https://api.github.com/repos/sample-user/test/issues/42","created_at":"2026-09-14T12:00:00Z","user":{"login":"sample-user"}}}}]
      JSON
          ;;
      esac
      """
    try script.write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o755], ofItemAtPath: executable.path)
    let api = GitHubPostingAPI(executableURL: executable, commandTimeout: 2)

    let first = try await api.activityFeed(host: "github.com", login: "sample-user", etag: nil)
    let unchanged = try await api.activityFeed(
      host: "github.com", login: "sample-user", etag: first.etag)

    XCTAssertEqual(first.etag, "\"first\"")
    XCTAssertEqual(first.minimumPollInterval, 60)
    XCTAssertEqual(first.candidates.count, 1)
    XCTAssertEqual(first.candidates[0].artifactKind, .issue)
    XCTAssertEqual(first.candidates[0].artifactNumber, 42)
    XCTAssertEqual(first.candidates[0].snapshot().body, "\nBody")
    XCTAssertEqual(unchanged.etag, "\"next\"")
    XCTAssertEqual(unchanged.minimumPollInterval, 75)
    XCTAssertTrue(unchanged.candidates.isEmpty)
  }
}
