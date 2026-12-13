import Darwin
import Foundation

struct ControlClient {
  let socketURL: URL

  init(socketURL: URL = ControlEndpoint.socketURL) {
    self.socketURL = socketURL
  }

  func send(_ request: ControlRequest) throws -> ControlResponse? {
    guard let descriptor = try connect() else { return nil }
    defer { Darwin.close(descriptor) }

    UnixSocketIO.setTimeout(2, on: descriptor, option: SO_RCVTIMEO)
    UnixSocketIO.setTimeout(2, on: descriptor, option: SO_SNDTIMEO)

    var data = try JSONEncoder().encode(request)
    data.append(0x0A)
    try UnixSocketIO.writeMessage(data, to: descriptor)
    _ = Darwin.shutdown(descriptor, SHUT_WR)
    let responseData = try UnixSocketIO.readMessage(from: descriptor)
    return try JSONDecoder().decode(ControlResponse.self, from: responseData)
  }

  private func connect() throws -> Int32? {
    for attempt in 0..<6 {
      let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
      guard descriptor >= 0 else {
        throw ControlSocketError.systemCall("socket", errno)
      }

      var address = try UnixSocketIO.address(for: socketURL)
      let addressLength = socklen_t(address.sun_len)
      let connected = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
          Darwin.connect(descriptor, socketAddress, addressLength)
        }
      }
      if connected == 0 {
        return descriptor
      }

      let code = errno
      Darwin.close(descriptor)
      if code != ENOENT && code != ECONNREFUSED {
        throw ControlSocketError.systemCall("connect", code)
      }
      if attempt < 5 {
        usleep(100_000)
      }
    }
    return nil
  }
}

@MainActor
enum ControlCLI {
  static func runIfRequested(arguments: [String]) -> Int32? {
    guard let option = arguments.dropFirst().first, option.hasPrefix("--control-") else {
      return nil
    }

    let json = arguments.contains("--json")
    let request: ControlRequest
    switch option {
    case "--control-list":
      request = ControlRequest(command: .list, path: nil)
    case "--control-close":
      guard arguments.count >= 3 else {
        writeError("The close command requires a file path.")
        return 2
      }
      request = ControlRequest(command: .close, path: arguments[2])
    case "--control-close-all":
      request = ControlRequest(command: .closeAll, path: nil)
    default:
      writeError("Unknown control command: \(option)")
      return 2
    }

    do {
      let response = try ControlClient().send(request) ?? handleWithoutRunningApp(request)
      if json {
        let data = try JSONEncoder().encode(response)
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data([0x0A]))
      } else {
        printHuman(response, command: request.command)
      }
      return response.ok ? 0 : 1
    } catch {
      writeError(error.localizedDescription)
      return 1
    }
  }

  static func handleWithoutRunningApp(
    _ request: ControlRequest, store: ViewerSessionStore = ViewerSessionStore(),
    agentStore: AgentReviewStore = AgentReviewStore()
  ) throws -> ControlResponse {
    if request.command == .list {
      return ControlResponse(
        ok: true,
        running: false,
        tabs: [],
        closedPaths: [],
        error: nil
      )
    }

    let target: URL?
    switch request.command {
    case .close:
      guard let path = request.path else {
        return offlineError("The close command requires a file path.")
      }
      target = URL(fileURLWithPath: path).canonicalFileURL
    case .closeAll: target = nil
    case .list, .open, .reviewOpen, .review, .checkDirty, .sessionRegister, .sessionActivityStart,
      .sessionActivitySettled,
      .sessionShutdown:
      return offlineError("Galley Proof is not running.")
    }

    guard
      let lock = try ViewerInstanceLock.acquire(
        at: ViewerProfile.supportDirectory.appendingPathComponent("instance.lock"))
    else { return offlineError("Galley Proof is busy. Retry closing tabs in the running viewer.") }
    defer { withExtendedLifetime(lock) {} }
    let session = store.load()
    func matches(_ path: String) -> Bool {
      target == nil || URL(fileURLWithPath: path).canonicalFileURL == target
    }
    // The session snapshot can still list a committed attachment as a standalone tab. Never
    // claim to close it or edit either modern or legacy review composition from an offline CLI.
    let ledger = try agentStore.load(profile: ViewerProfile.name ?? "default", now: Date())
    let attached = ledger.workspaces.values.filter(\.isOpen).flatMap { $0.drafts.map(\.path) }
    let saved = session.reviews.filter(\.isOpen).flatMap { $0.drafts.map(\.path) }
    guard !(attached + saved).contains(where: matches) else {
      return offlineError(
        "Closing review attachments requires the running Galley Proof. No tabs were closed.")
    }
    let pathsToClose = session.windows.flatMap(\.openFilePaths).filter(matches)
    if let target, pathsToClose.isEmpty {
      return offlineError("No saved tab matches \(target.path).")
    }
    if !pathsToClose.isEmpty { store.save(session.removingStandaloneTabs(at: Set(pathsToClose))) }
    return ControlResponse(
      ok: true,
      running: false,
      tabs: [],
      closedPaths: pathsToClose,
      error: nil
    )
  }

  private static func offlineError(_ message: String) -> ControlResponse {
    ControlResponse(
      ok: false,
      running: false,
      tabs: [],
      closedPaths: [],
      error: message
    )
  }

  private static func printHuman(_ response: ControlResponse, command: ControlCommand) {
    if let error = response.error {
      writeError(error)
      return
    }

    switch command {
    case .list:
      if !response.running {
        print("Galley Proof is not running.")
      } else if response.tabs.isEmpty && (response.reviews ?? []).isEmpty {
        print("No tabs are open.")
      } else {
        let showWindows = Set(response.tabs.map(\.window)).count > 1
        for tab in response.tabs {
          let window = showWindows ? "w\(tab.window)  " : ""
          print("\(tab.selected ? "*" : " ") \(tab.index)  \(window)\(tab.path)")
        }
        for review in response.reviews ?? [] {
          print(
            "Review: \(review.root ?? review.title) — \(review.selectedDraftPath ?? (review.root == nil ? "Overview" : "Code changes"))"
          )
        }
      }
    case .close, .closeAll:
      if response.closedPaths.isEmpty {
        print("No tabs were closed.")
      } else {
        for path in response.closedPaths {
          print("Closed: \(path)")
        }
      }
    case .open, .reviewOpen, .checkDirty, .sessionRegister, .sessionActivityStart,
      .sessionActivitySettled,
      .sessionShutdown, .review:
      break
    }
  }

  private static func writeError(_ message: String) {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
  }
}
