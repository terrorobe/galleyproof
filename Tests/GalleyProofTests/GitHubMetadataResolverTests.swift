import Foundation
import XCTest

@testable import GalleyProof

@MainActor
final class GitHubMetadataResolverTests: XCTestCase {
  func testDraftRepositoryParserRecognizesNamespacedTargets() {
    XCTAssertEqual(
      DraftRepositoryParser.repository(
        for: URL(fileURLWithPath: "/tmp/example--transit--pr-125--body.md")),
      GitHubRepositoryContext(host: "github.com", owner: "example", repository: "transit")
    )
    XCTAssertEqual(
      DraftRepositoryParser.repository(
        for: URL(
          fileURLWithPath:
            "/tmp/github.example.com--platform--tools--issue-42--comment-initial.md")),
      GitHubRepositoryContext(
        host: "github.example.com", owner: "platform", repository: "tools")
    )
    XCTAssertNil(
      DraftRepositoryParser.repository(for: URL(fileURLWithPath: "/tmp/investigation.md"))
    )
    XCTAssertNil(
      DraftRepositoryParser.repository(for: URL(fileURLWithPath: "/tmp/body.md"))
    )
  }

  func testResolverReceivesOnlyDotcomAndTheCurrentDraftHost() async {
    let resolver = RecordingMetadataResolver()
    let dotcom = GitHubReference(host: "github.com", owner: "team", repository: "docs", number: 1)
    let enterprise = GitHubReference(
      host: "code.example.test", owner: "team", repository: "docs", number: 2,
      resource: .discussion)
    let other = GitHubReference(
      host: "other.example.test", owner: "team", repository: "docs", number: 3)
    let draft = URL(fileURLWithPath: "/tmp/code.example.test--team--docs--issue-1--body.md")
    let ordinary = URL(fileURLWithPath: "/tmp/notes.md")

    _ = await resolver.resolve([dotcom, enterprise, other], for: draft)
    _ = await resolver.resolve([dotcom, enterprise, other], for: ordinary)
    _ = await resolver.resolve([other], for: draft)

    let batches = await resolver.batches
    XCTAssertEqual(batches, [[dotcom, enterprise], [dotcom]])
  }

  func testResolverBatchesReferencesThroughGHAndCachesResults() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "galley-resolver-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let invocationLog = directory.appendingPathComponent("invocations")
    let argumentsLog = directory.appendingPathComponent("arguments")
    let executable = directory.appendingPathComponent("gh")
    let script = """
      #!/bin/sh
      printf 'invoked\n' >> \(shellQuote(invocationLog.path))
      printf '%s\n' "$*" > \(shellQuote(argumentsLog.path))
      cat <<'JSON'
      {"data":{"ref0":{"item":{"__typename":"Issue","title":"Report missing departures","url":"https://github.com/example/transit/issues/104","state":"OPEN","stateReason":null}},"ref1":{"item":{"__typename":"PullRequest","title":"Fix departure times","url":"https://github.com/example/transit/pull/112","state":"CLOSED","isDraft":false}}}}
      JSON
      """
    try script.write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o755], ofItemAtPath: executable.path)

    let resolver = GitHubMetadataResolver(
      executableURL: executable,
      cacheLifetime: 60,
      commandTimeout: 2
    )
    let references = [
      GitHubReference(
        host: "github.com", owner: "example", repository: "transit", number: 112),
      GitHubReference(
        host: "github.com", owner: "example", repository: "transit", number: 104),
    ]

    let first = await resolver.resolve(references)
    let second = await resolver.resolve(Array(references.reversed()))

    XCTAssertEqual(first, second)
    XCTAssertEqual(first.map(\.title), ["Report missing departures", "Fix departure times"])
    XCTAssertEqual(first.map(\.state), ["OPEN", "CLOSED"])
    XCTAssertEqual(first.map(\.isDraft), [nil, false])
    let invocations = try String(contentsOf: invocationLog, encoding: .utf8)
      .split(separator: "\n")
    let arguments = try String(contentsOf: argumentsLog, encoding: .utf8)
    XCTAssertEqual(invocations.count, 1)
    XCTAssertTrue(arguments.contains("api graphql --hostname github.com"))
    XCTAssertTrue(arguments.contains("issueOrPullRequest(number: 104)"))
    XCTAssertTrue(arguments.contains("issueOrPullRequest(number: 112)"))
  }

  func testResolverDistinguishesDiscussionsFromIssuesWithTheSameNumber() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "galley-discussions-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let argumentsLog = directory.appendingPathComponent("arguments")
    let executable = directory.appendingPathComponent("gh")
    let script = """
      #!/bin/sh
      printf '%s\n' "$*" > \(shellQuote(argumentsLog.path))
      cat <<'JSON'
      {"data":{"ref0":{"item":{"__typename":"Issue","title":"An issue","url":"https://github.com/example/atlas/issues/1194","state":"OPEN"}},"ref1":{"item":{"__typename":"Discussion","title":"Search proposal","url":"https://github.com/example/atlas/discussions/1194","closedAt":null}},"ref2":{"item":{"__typename":"Discussion","title":"Closed proposal","url":"https://github.com/example/atlas/discussions/1195","closedAt":"2026-09-01T00:00:00Z"}}}}
      JSON
      """
    try script.write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o755], ofItemAtPath: executable.path)
    let resolver = GitHubMetadataResolver(executableURL: executable)
    let references = [
      GitHubReference(
        host: "github.com", owner: "example", repository: "atlas", number: 1194),
      GitHubReference(
        host: "github.com", owner: "example", repository: "atlas", number: 1194,
        resource: .discussion),
      GitHubReference(
        host: "github.com", owner: "example", repository: "atlas", number: 1195,
        resource: .discussion),
    ]

    let resolved = await resolver.resolve(references)

    XCTAssertEqual(resolved.map(\.kind), ["Issue", "Discussion", "Discussion"])
    XCTAssertEqual(resolved.map(\.state), ["OPEN", "OPEN", "CLOSED"])
    XCTAssertEqual(resolved.map(\.reference), references)
    let arguments = try String(contentsOf: argumentsLog, encoding: .utf8)
    XCTAssertTrue(arguments.contains("issueOrPullRequest(number: 1194)"))
    XCTAssertTrue(arguments.contains("discussion(number: 1194)"))
    XCTAssertTrue(arguments.contains("discussion(number: 1195)"))
  }

  func testExecutableDiscoveryPrefersExplicitOverride() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "galley-gh-path-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let executable = directory.appendingPathComponent("custom-gh")
    try "#!/bin/sh\n".write(to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o755], ofItemAtPath: executable.path)

    XCTAssertEqual(
      GitHubMetadataResolver.findGHExecutable(
        environment: ["GALLEY_GH_PATH": executable.path, "PATH": ""]),
      executable
    )
  }

  private func shellQuote(_ value: String) -> String {
    "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
  }
}

private actor RecordingMetadataResolver: GitHubMetadataResolving {
  private(set) var batches: [[GitHubReference]] = []

  func resolve(_ references: [GitHubReference]) async -> [GitHubReferenceMetadata] {
    batches.append(references)
    return []
  }
}
