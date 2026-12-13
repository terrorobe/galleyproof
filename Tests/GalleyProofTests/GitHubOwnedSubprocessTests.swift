import Foundation
import XCTest

@testable import GalleyProof

final class GitHubOwnedSubprocessTests: XCTestCase {
  private let reference = GitHubReference(
    host: "example.invalid", owner: "owner", repository: "repo", number: 42)

  func testPostingTimeoutBoundsUncooperativeChild() async throws {
    let fixture = try OwnedSubprocessFixture(OwnedSubprocessFixture.stubbornChild)
    defer { fixture.remove() }
    let api = GitHubPostingAPI(executableURL: fixture.executable, commandTimeout: 2)
    let started = ProcessInfo.processInfo.systemUptime
    do {
      _ = try await api.authenticatedLogin(host: "example.invalid")
      XCTFail("Expected timeout")
    } catch {
      XCTAssertFalse(error is CancellationError)
    }
    XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 5)
    try fixture.assertChildStopped()
  }

  func testMetadataTimeoutBoundsUncooperativeChildAndOmitsUnresolvedReferences() async throws {
    let fixture = try OwnedSubprocessFixture(OwnedSubprocessFixture.stubbornChild)
    defer { fixture.remove() }
    let resolver = GitHubMetadataResolver(executableURL: fixture.executable, commandTimeout: 2)
    let started = ProcessInfo.processInfo.systemUptime
    let result = await resolver.resolve([reference])
    XCTAssertTrue(result.isEmpty)
    XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 5)
    try fixture.assertChildStopped()
  }

  func testPostingPropagatesCallerCancellation() async throws {
    let fixture = try OwnedSubprocessFixture(OwnedSubprocessFixture.stubbornChild)
    defer { fixture.remove() }
    let api = GitHubPostingAPI(executableURL: fixture.executable, commandTimeout: 30)
    let task = Task { try await api.authenticatedLogin(host: "example.invalid") }
    try await fixture.waitForChild()
    let cancelledAt = ProcessInfo.processInfo.systemUptime
    task.cancel()
    do {
      _ = try await task.value
      XCTFail("Expected cancellation")
    } catch {
      XCTAssertTrue(error is CancellationError, "\(error)")
    }
    XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - cancelledAt, 2)
    try fixture.assertChildStopped()
  }

  func testMetadataCancellationStopsChildAndDoesNotStartAnotherHost() async throws {
    let fixture = try OwnedSubprocessFixture(
      "printf 'called\\n' >> invocations\n" + OwnedSubprocessFixture.stubbornChild)
    defer { fixture.remove() }
    let resolver = GitHubMetadataResolver(executableURL: fixture.executable, commandTimeout: 30)
    let references = [
      reference,
      GitHubReference(host: "another.invalid", owner: "owner", repository: "repo", number: 42),
    ]
    let task = Task { await resolver.resolve(references) }
    try await fixture.waitForChild()
    let cancelledAt = ProcessInfo.processInfo.systemUptime
    task.cancel()
    let result = await task.value
    XCTAssertTrue(result.isEmpty)
    XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - cancelledAt, 2)
    XCTAssertEqual(
      try String(
        contentsOf: fixture.directory.appendingPathComponent("invocations"), encoding: .utf8),
      "called\n")
    try fixture.assertChildStopped()
  }

  func testMetadataStillUsesPartialGraphQLDataOnNonzeroExit() async throws {
    let fixture = try OwnedSubprocessFixture(
      """
      printf '%s' '{"errors":[{"message":"Other lookup failed"}],"data":{"ref0":{"item":{"__typename":"Issue","title":"Available","url":"https://example.invalid/owner/repo/issues/42","state":"OPEN"}}}}'
      printf 'GraphQL error' >&2
      exit 1
      """)
    defer { fixture.remove() }
    let resolver = GitHubMetadataResolver(executableURL: fixture.executable, commandTimeout: 2)
    let result = await resolver.resolve([reference])
    XCTAssertEqual(result.map(\.title), ["Available"])
    XCTAssertEqual(result.map(\.reference), [reference])
  }

  func testPostingStillParsesHTTPErrorAfterNonzeroExit() async throws {
    let fixture = try OwnedSubprocessFixture(
      """
      printf 'HTTP/2.0 403 Forbidden\\r\\nretry-after: 10\\r\\nx-poll-interval: 90\\r\\n\\r\\n'
      printf 'Forbidden' >&2
      exit 1
      """)
    defer { fixture.remove() }
    let api = GitHubPostingAPI(executableURL: fixture.executable, commandTimeout: 2)
    do {
      _ = try await api.authenticatedLogin(host: "example.invalid")
      XCTFail("Expected HTTP error")
    } catch let error as GitHubPostingAPIRequestError {
      XCTAssertEqual(error.status, 403)
      XCTAssertEqual(error.retryAfter, 10)
      XCTAssertEqual(error.minimumPollInterval, 90)
    }
  }

  func testBothConsumersRejectOversizedDiagnosticsAndCleanUpChild() async throws {
    for posting in [true, false] {
      let fixture = try OwnedSubprocessFixture(
        """
        trap '' TERM
        printf '%s' $$ > pid
        while :; do printf '0123456789abcdef' >&2; done
        """)
      defer { fixture.remove() }
      let started = ProcessInfo.processInfo.systemUptime
      if posting {
        let api = GitHubPostingAPI(executableURL: fixture.executable, commandTimeout: 30)
        do {
          _ = try await api.authenticatedLogin(host: "example.invalid")
          XCTFail("Expected output overflow")
        } catch {
          XCTAssertFalse(error is CancellationError)
        }
      } else {
        let resolver = GitHubMetadataResolver(executableURL: fixture.executable, commandTimeout: 30)
        let result = await resolver.resolve([reference])
        XCTAssertTrue(result.isEmpty)
      }
      XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 2)
      try fixture.assertChildStopped()
    }
  }
}
