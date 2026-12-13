import Darwin
import Foundation

struct GitOutputLimitExceeded: LocalizedError {
  let limit: Int
  var errorDescription: String? { "Git output exceeds the \(limit)-byte display limit." }
}

/// Bounded pipes avoid per-command output files and drain both streams concurrently.
enum GitReviewProcess {
  static func run(
    root: URL, arguments: [String], input: Data? = nil, limit: Int,
    allowedExitCodes: Set<Int32> = [0], indexFile: URL? = nil
  ) throws -> Data {
    try Task.checkCancellation()
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.arguments =
      [
        "--no-pager", "-C", root.path, "-c", "core.fsmonitor=false", "-c",
        "core.untrackedCache=false",
      ] + arguments
    var environment = ProcessInfo.processInfo.environment
    for key in ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_EXTERNAL_DIFF", "GIT_DIFF_OPTS"]
    {
      environment.removeValue(forKey: key)
    }
    if let indexFile { environment["GIT_INDEX_FILE"] = indexFile.path }
    environment["GIT_OPTIONAL_LOCKS"] = "0"
    environment["GIT_TERMINAL_PROMPT"] = "0"
    environment["GIT_NO_LAZY_FETCH"] = "1"
    environment["GIT_ALLOW_PROTOCOL"] = ""
    environment["LC_ALL"] = "C"
    process.environment = environment

    // A small regular input file avoids a blocked stdin writer when a batch is canceled.
    var inputURL: URL?
    var inputHandle: FileHandle?
    defer {
      try? inputHandle?.close()
      if let inputURL { try? FileManager.default.removeItem(at: inputURL) }
    }
    if let input {
      let url = FileManager.default.temporaryDirectory.appendingPathComponent(
        "review-git-\(UUID())")
      guard
        FileManager.default.createFile(
          atPath: url.path, contents: input, attributes: [.posixPermissions: 0o600])
      else {
        throw GitReviewError(message: "Cannot prepare Git batch input.")
      }
      inputURL = url
      inputHandle = try FileHandle(forReadingFrom: url)
    }
    process.standardInput = inputHandle ?? FileHandle.nullDevice
    let output = Pipe()
    let diagnostics = Pipe()
    process.standardOutput = output
    process.standardError = diagnostics
    let finished = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in finished.signal() }
    try process.run()

    let stdout = GitProcessCapture(limit: limit, failOnOverflow: true)
    let stderr = GitProcessCapture(limit: 8192, failOnOverflow: false)
    let readers = DispatchGroup()
    for (handle, capture) in [
      (output.fileHandleForReading, stdout), (diagnostics.fileHandleForReading, stderr),
    ] {
      readers.enter()
      DispatchQueue.global(qos: .userInitiated).async {
        defer {
          readers.leave()
          try? handle.close()
        }
        capture.drain(handle)
      }
    }
    let deadline = ProcessInfo.processInfo.systemUptime + 30
    var stopped = false
    while finished.wait(timeout: .now() + .milliseconds(10)) == .timedOut {
      if Task.isCancelled || stdout.failed || ProcessInfo.processInfo.systemUptime >= deadline {
        if process.isRunning { _ = Darwin.kill(process.processIdentifier, SIGKILL) }
        stopped = true
        finished.wait()
        break
      }
    }
    readers.wait()
    try Task.checkCancellation()
    if stdout.overflowed { throw GitOutputLimitExceeded(limit: limit) }
    if stdout.failed {
      throw GitReviewError(message: "Git output could not be read.")
    }
    if stopped { throw GitReviewError(message: "Git command timed out.") }
    guard allowedExitCodes.contains(process.terminationStatus) else {
      let message = String(decoding: stderr.data, as: UTF8.self).trimmingCharacters(
        in: .whitespacesAndNewlines)
      throw GitReviewError(
        message: message.isEmpty ? "Git command failed." : message,
        exitStatus: process.terminationStatus)
    }
    return stdout.data
  }
}

private final class GitProcessCapture: @unchecked Sendable {
  private let lock = NSLock()
  private let limit: Int
  private let failOnOverflow: Bool
  private var buffer = Data()
  private var readFailed = false
  private var exceededLimit = false

  init(limit: Int, failOnOverflow: Bool) {
    self.limit = limit
    self.failOnOverflow = failOnOverflow
  }

  var failed: Bool { lock.withLock { readFailed || exceededLimit } }
  var overflowed: Bool { lock.withLock { exceededLimit } }
  var data: Data { lock.withLock { buffer } }

  func drain(_ handle: FileHandle) {
    do {
      while let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty {
        lock.withLock {
          let remaining = max(0, limit - buffer.count)
          buffer.append(chunk.prefix(remaining))
          if failOnOverflow && chunk.count > remaining { exceededLimit = true }
        }
      }
    } catch { lock.withLock { readFailed = true } }
  }
}
