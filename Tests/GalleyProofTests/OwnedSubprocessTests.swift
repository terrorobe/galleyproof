import Darwin
import Foundation
import XCTest

@testable import GalleyProof

final class OwnedSubprocessTests: XCTestCase {
  func testCapturesBothStreamsArgumentsAndExitStatusWithClosedStdin() async throws {
    let fixture = try OwnedSubprocessFixture(
      """
      printf '%s\n' "$@"
      if read value; then exit 99; fi
      printf 'diagnostic' >&2
      exit 7
      """)
    defer { fixture.remove() }

    let result = try await OwnedSubprocess.run(
      executableURL: fixture.executable, arguments: ["a b", "--literal", "$(not-a-command)"],
      limits: .init(timeout: 2))

    XCTAssertEqual(
      String(decoding: result.stdout, as: UTF8.self), "a b\n--literal\n$(not-a-command)\n")
    XCTAssertEqual(String(decoding: result.stderr, as: UTF8.self), "diagnostic")
    XCTAssertEqual(result.exitStatus, 7)
  }

  func testSuccessAtExactCaptureLimits() async throws {
    let fixture = try OwnedSubprocessFixture("printf '1234'; printf '5678' >&2")
    defer { fixture.remove() }
    let result = try await OwnedSubprocess.run(
      executableURL: fixture.executable, arguments: [],
      limits: .init(timeout: 2, stdoutBytes: 4, stderrBytes: 4))
    XCTAssertEqual(result.stdout, Data("1234".utf8))
    XCTAssertEqual(result.stderr, Data("5678".utf8))
    XCTAssertEqual(result.exitStatus, 0)
  }

  func testDrainsBothStreamsBeyondPipeCapacity() async throws {
    let fixture = try OwnedSubprocessFixture(
      """
      /usr/bin/head -c 262144 /dev/zero
      /usr/bin/head -c 262144 /dev/zero >&2
      """)
    defer { fixture.remove() }
    let result = try await OwnedSubprocess.run(
      executableURL: fixture.executable, arguments: [],
      limits: .init(timeout: 2, stdoutBytes: 262144, stderrBytes: 262144))
    XCTAssertEqual(result.stdout, Data(repeating: 0, count: 262144))
    XCTAssertEqual(result.stderr, Data(repeating: 0, count: 262144))
    XCTAssertEqual(result.exitStatus, 0)
  }

  func testTimeoutEscalatesWhenOwnedChildIgnoresSIGTERM() async throws {
    let fixture = try OwnedSubprocessFixture(OwnedSubprocessFixture.stubbornChild)
    defer { fixture.remove() }
    let started = ProcessInfo.processInfo.systemUptime
    do {
      _ = try await OwnedSubprocess.run(
        executableURL: fixture.executable, arguments: [],
        limits: .init(timeout: 2, terminationGrace: 0.1, killGrace: 0.5))
      XCTFail("Expected timeout")
    } catch {
      XCTAssertEqual(error as? OwnedSubprocess.Failure, .timedOut)
    }
    XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 5)
    try fixture.assertChildStopped()
  }

  func testTerminationGraceLetsCooperativeChildCleanUp() async throws {
    let fixture = try OwnedSubprocessFixture(
      """
      trap 'printf cleaned > cleaned; exit 0' TERM
      printf '%s' $$ > pid
      while :; do :; done
      """)
    defer { fixture.remove() }
    do {
      _ = try await OwnedSubprocess.run(
        executableURL: fixture.executable, arguments: [],
        limits: .init(timeout: 2, terminationGrace: 0.5))
      XCTFail("Expected timeout")
    } catch {
      XCTAssertEqual(error as? OwnedSubprocess.Failure, .timedOut)
    }
    XCTAssertTrue(
      FileManager.default.fileExists(
        atPath: fixture.directory.appendingPathComponent("cleaned").path))
    try fixture.assertChildStopped()
  }

  func testCallerCancellationStopsOwnedChildAndRemainsCancellation() async throws {
    let fixture = try OwnedSubprocessFixture(OwnedSubprocessFixture.stubbornChild)
    defer { fixture.remove() }
    let task = Task {
      try await OwnedSubprocess.run(
        executableURL: fixture.executable, arguments: [], limits: .init(timeout: 30))
    }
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

  func testCancellationDuringTimeoutCleanupIsNotRelabeledAsTimeout() async throws {
    let fixture = try OwnedSubprocessFixture(
      """
      trap 'printf term > terminated' TERM
      printf '%s' $$ > pid
      while :; do :; done
      """)
    defer { fixture.remove() }
    let task = Task {
      try await OwnedSubprocess.run(
        executableURL: fixture.executable, arguments: [],
        limits: .init(timeout: 2, terminationGrace: 1))
    }
    defer { task.cancel() }
    try await fixture.waitForChild()
    for _ in 0..<500 {
      if FileManager.default.fileExists(
        atPath: fixture.directory.appendingPathComponent("terminated").path)
      {
        break
      }
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertTrue(
      FileManager.default.fileExists(
        atPath: fixture.directory.appendingPathComponent("terminated").path))
    task.cancel()
    do {
      _ = try await task.value
      XCTFail("Expected cancellation")
    } catch {
      XCTAssertTrue(error is CancellationError, "\(error)")
    }
    try fixture.assertChildStopped()
  }

  func testChildIsReapedEvenWhenKillGraceDoesNotWaitForExit() async throws {
    let fixture = try OwnedSubprocessFixture(OwnedSubprocessFixture.stubbornChild)
    defer { fixture.remove() }
    let task = Task {
      try await OwnedSubprocess.run(
        executableURL: fixture.executable, arguments: [],
        limits: .init(timeout: 30, terminationGrace: 0, killGrace: 0))
    }
    defer { task.cancel() }
    try await fixture.waitForChild()
    let pid = try XCTUnwrap(Int32(String(contentsOf: fixture.pidFile, encoding: .utf8)))
    task.cancel()
    do {
      _ = try await task.value
      XCTFail("Expected cancellation")
    } catch {
      XCTAssertTrue(error is CancellationError, "\(error)")
    }
    // The worker has returned; Foundation still owns eventual exit/reaping, not a blocked reader.
    for _ in 0..<500 {
      if kill(pid, 0) == -1 { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    try fixture.assertChildStopped()
  }

  func testAlreadyCancelledCallerDoesNotLaunchChild() async throws {
    let fixture = try OwnedSubprocessFixture("printf '%s' $$ > pid")
    defer { fixture.remove() }
    let task = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await OwnedSubprocess.run(
        executableURL: fixture.executable, arguments: [], limits: .init(timeout: 2))
    }
    do {
      _ = try await task.value
      XCTFail("Expected cancellation")
    } catch {
      XCTAssertTrue(error is CancellationError)
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.pidFile.path))
  }

  func testOverflowOnEitherStreamStopsChild() async throws {
    for redirect in ["", ">&2"] {
      let fixture = try OwnedSubprocessFixture(
        """
        trap '' TERM
        printf '%s' $$ > pid
        while :; do printf '0123456789abcdef' \(redirect); done
        """)
      defer { fixture.remove() }
      let started = ProcessInfo.processInfo.systemUptime
      do {
        _ = try await OwnedSubprocess.run(
          executableURL: fixture.executable, arguments: [],
          limits: .init(timeout: 30, stdoutBytes: 1024, stderrBytes: 1024))
        XCTFail("Expected output overflow")
      } catch {
        XCTAssertEqual(error as? OwnedSubprocess.Failure, .outputLimitExceeded)
      }
      XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 2)
      try fixture.assertChildStopped()
    }
  }

  func testDoesNotWaitForEOFOnInheritedPipesAfterChildExit() async throws {
    let fixture = try OwnedSubprocessFixture(
      """
      printf '%s' $$ > pid
      /bin/sleep 10 &
      printf '%s' $! > descendant-pid
      printf 'complete'
      printf 'diagnostic' >&2
      exit 0
      """)
    defer { fixture.remove() }
    let started = ProcessInfo.processInfo.systemUptime
    let result = try await OwnedSubprocess.run(
      executableURL: fixture.executable, arguments: [], limits: .init(timeout: 2))
    XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 2)
    XCTAssertEqual(result.stdout, Data("complete".utf8))
    XCTAssertEqual(result.stderr, Data("diagnostic".utf8))
    XCTAssertEqual(result.exitStatus, 0)
    try fixture.assertChildStopped()
  }

  func testLaunchFailureAndRepeatedJobsCloseCaptureDescriptors() async throws {
    let fixture = try OwnedSubprocessFixture("exit 0")
    defer { fixture.remove() }
    // Warm up Foundation's process monitor before measuring per-job descriptors.
    _ = try await OwnedSubprocess.run(
      executableURL: fixture.executable, arguments: [], limits: .init(timeout: 2))
    let before = try FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count
    for _ in 0..<12 {
      _ = try await OwnedSubprocess.run(
        executableURL: fixture.executable, arguments: [], limits: .init(timeout: 2))
      do {
        _ = try await OwnedSubprocess.run(
          executableURL: fixture.directory.appendingPathComponent("missing"), arguments: [],
          limits: .init(timeout: 2))
        XCTFail("Expected launch failure")
      } catch {
        XCTAssertFalse(error is CancellationError)
      }
    }
    let after = try FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count
    XCTAssertLessThanOrEqual(after, before + 2)
  }
}

/// These fixtures never invoke gh, read a profile, or make network requests.
final class OwnedSubprocessFixture: Sendable {
  static let stubbornChild = """
    trap '' TERM
    printf '%s' $$ > pid
    while :; do :; done
    """

  let directory: URL
  let executable: URL
  var pidFile: URL { directory.appendingPathComponent("pid") }

  init(_ body: String) throws {
    directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "galley-owned-child-\(UUID().uuidString)", isDirectory: true)
    executable = directory.appendingPathComponent("fake-gh")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let quoted = "'\(directory.path.replacingOccurrences(of: "'", with: "'\\''"))'"
    try "#!/bin/sh\ncd \(quoted) || exit 99\n\(body)\n".write(
      to: executable, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
  }

  func waitForChild() async throws {
    for _ in 0..<500 {
      if let data = FileManager.default.contents(atPath: pidFile.path),
        let text = String(data: data, encoding: .utf8), Int32(text) != nil
      {
        return
      }
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTFail("Fake child did not start")
    throw CocoaError(.fileReadNoSuchFile)
  }

  func assertChildStopped(file: StaticString = #filePath, line: UInt = #line) throws {
    let pid = try XCTUnwrap(
      Int32(String(contentsOf: pidFile, encoding: .utf8)), file: file, line: line)
    let status = kill(pid, 0)
    let error = errno
    XCTAssertEqual(status, -1, "Owned child is still alive", file: file, line: line)
    XCTAssertEqual(error, ESRCH, file: file, line: line)
  }

  func remove() {
    for name in ["pid", "descendant-pid"] {
      if let data = FileManager.default.contents(
        atPath: directory.appendingPathComponent(name).path),
        let text = String(data: data, encoding: .utf8), let pid = Int32(text), kill(pid, 0) == 0
      {
        _ = kill(pid, SIGKILL)
      }
    }
    try? FileManager.default.removeItem(at: directory)
  }
}
