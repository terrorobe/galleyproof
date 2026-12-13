import Darwin
import Foundation

/// Runs one owned child, not a process tree, with the inherited environment. Executable,
/// argument, and exit-status policy belong to the caller. This does not replace restricted Git execution.
enum OwnedSubprocess {
  struct Limits: Sendable {
    var timeout: TimeInterval
    var stdoutBytes = 16 * 1024 * 1024
    var stderrBytes = 64 * 1024
    var terminationGrace: TimeInterval = 0.25
    var killGrace: TimeInterval = 0.25
  }

  struct Result: Sendable {
    let stdout: Data
    let stderr: Data
    let exitStatus: Int32
  }

  enum Failure: Error, Equatable {
    case invalidLimits
    case timedOut
    case outputLimitExceeded
  }

  static func run(
    executableURL: URL, arguments: [String], limits: Limits
  ) async throws -> Result {
    let cancellation = Cancellation()
    return try await withTaskCancellationHandler {
      try Task.checkCancellation()
      let result: Swift.Result<Result, Error> = await withCheckedContinuation { continuation in
        // Blocking OS operations stay off the cooperative executor. The cancellation handler
        // explicitly reaches this job, including cancellation before the queue starts it.
        DispatchQueue.global(qos: .utility).async {
          continuation.resume(
            returning: Swift.Result {
              try execute(
                executableURL: executableURL, arguments: arguments, limits: limits,
                cancellation: cancellation)
            })
        }
      }
      // Cancellation during termination/cleanup must not be relabeled as timeout or overflow.
      try Task.checkCancellation()
      return try result.get()
    } onCancel: {
      cancellation.cancel()
    }
  }

  private static func execute(
    executableURL: URL, arguments: [String], limits: Limits, cancellation: Cancellation
  ) throws -> Result {
    guard limits.timeout.isFinite, limits.timeout >= 0,
      limits.terminationGrace.isFinite, limits.terminationGrace >= 0,
      limits.killGrace.isFinite, limits.killGrace >= 0,
      limits.stdoutBytes >= 0, limits.stderrBytes >= 0
    else { throw Failure.invalidLimits }
    try cancellation.check()

    let output = Pipe()
    let diagnostics = Pipe()
    defer {
      for handle in [
        output.fileHandleForReading, output.fileHandleForWriting,
        diagnostics.fileHandleForReading, diagnostics.fileHandleForWriting,
      ] {
        try? handle.close()
      }
    }
    try makeNonblocking(output.fileHandleForReading)
    try makeNonblocking(diagnostics.fileHandleForReading)

    let process = Process()
    process.executableURL = executableURL
    process.arguments = arguments
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output.fileHandleForWriting
    process.standardError = diagnostics.fileHandleForWriting
    // Keep Foundation's child/reaping machinery alive even if the kernel delays exit beyond
    // killGrace. The handler breaks the retention cycle on exit; no caller waits indefinitely.
    process.terminationHandler = { [process] _ in process.terminationHandler = nil }
    do {
      try cancellation.check()
      try process.run()
    } catch {
      process.terminationHandler = nil
      throw error
    }
    defer { stop(process, limits: limits) }
    try output.fileHandleForWriting.close()
    try diagnostics.fileHandleForWriting.close()

    var stdout = Capture(handle: output.fileHandleForReading, limit: limits.stdoutBytes)
    var stderr = Capture(handle: diagnostics.fileHandleForReading, limit: limits.stderrBytes)
    let deadline = ProcessInfo.processInfo.systemUptime + limits.timeout
    while true {
      try cancellation.check()
      let running = process.isRunning
      if ProcessInfo.processInfo.systemUptime >= deadline {
        throw Failure.timedOut
      }
      // Each turn reads at most one fixed-size chunk per stream, so a busy writer cannot starve
      // cancellation, the deadline, or the other stream.
      let readOutput = try stdout.readAvailable()
      let readDiagnostics = try stderr.readAvailable()
      if !readOutput && !readDiagnostics {
        // Drain only available bytes after exit, never wait for EOF: descendants may have
        // inherited the write ends. Closing our readers also releases all capture resources.
        if !running { break }
        Thread.sleep(forTimeInterval: 0.01)
      }
    }
    return Result(stdout: stdout.data, stderr: stderr.data, exitStatus: process.terminationStatus)
  }

  private static func makeNonblocking(_ handle: FileHandle) throws {
    let flags = fcntl(handle.fileDescriptor, F_GETFL)
    guard flags >= 0, fcntl(handle.fileDescriptor, F_SETFL, flags | O_NONBLOCK) >= 0 else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
  }

  private static func stop(_ process: Process, limits: Limits) {
    guard process.isRunning else { return }
    process.terminate()
    waitForExit(process, grace: limits.terminationGrace)
    if process.isRunning {
      // Only signal this job's child, never a process group or an unrelated executable.
      _ = Darwin.kill(process.processIdentifier, SIGKILL)
      waitForExit(process, grace: limits.killGrace)
    }
  }

  private static func waitForExit(_ process: Process, grace: TimeInterval) {
    let deadline = ProcessInfo.processInfo.systemUptime + grace
    while process.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
      Thread.sleep(forTimeInterval: 0.01)
    }
  }

  private struct Capture {
    let handle: FileHandle
    let limit: Int
    private(set) var data = Data()

    mutating func readAvailable() throws -> Bool {
      var bytes = [UInt8](repeating: 0, count: 16 * 1024)
      let count = Darwin.read(handle.fileDescriptor, &bytes, bytes.count)
      if count < 0 {
        if errno == EINTR { return true }
        if errno == EAGAIN { return false }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
      }
      guard count > 0 else { return false }
      guard count <= limit - data.count else { throw Failure.outputLimitExceeded }
      data.append(contentsOf: bytes.prefix(count))
      return true
    }
  }

  private final class Cancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() { lock.withLock { cancelled = true } }

    func check() throws {
      if lock.withLock({ cancelled }) { throw CancellationError() }
    }
  }
}
