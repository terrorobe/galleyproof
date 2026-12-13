import Darwin
import Dispatch
import Foundation
import OSLog

actor ControlServer {
  typealias Handler = @MainActor @Sendable (ControlRequest) async -> ControlResponse

  private static let logger = Logger(
    subsystem: "io.github.terrorobe.GalleyProof", category: "ControlLatency")
  private let socketURL: URL
  private let handler: Handler
  private var instanceLock: ViewerInstanceLock?
  private var socketIdentity: (device: dev_t, inode: ino_t)?
  private let queue = DispatchQueue(label: "io.github.terrorobe.GalleyProof.control")
  private var listeningDescriptor: Int32 = -1
  private var source: DispatchSourceRead?

  init(
    socketURL: URL = ControlEndpoint.socketURL,
    instanceLock: ViewerInstanceLock? = nil, handler: @escaping Handler
  ) {
    self.socketURL = socketURL
    self.instanceLock = instanceLock
    self.handler = handler
  }

  func start() throws {
    guard listeningDescriptor == -1 else { return }
    if instanceLock == nil {
      guard
        let lock = try ViewerInstanceLock.acquire(
          at: socketURL.deletingLastPathComponent().appendingPathComponent("instance.lock"))
      else { throw ControlSocketError.alreadyRunning }
      instanceLock = lock
    }

    let directory = socketURL.deletingLastPathComponent()
    try FileManager.default.createDirectory(
      at: directory,
      withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700]
    )
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o700],
      ofItemAtPath: directory.path
    )
    // The lock prevents cooperating instances from racing. Also refuse an
    // older live viewer that predates the lock instead of taking over its socket.
    if FileManager.default.fileExists(atPath: socketURL.path) {
      guard try ControlClient(socketURL: socketURL).send(ControlRequest(command: .list)) == nil
      else { throw ControlSocketError.alreadyRunning }
      unlink(socketURL.path)
    }

    let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard descriptor >= 0 else { throw ControlSocketError.systemCall("socket", errno) }

    do {
      try bind(descriptor)
      guard chmod(socketURL.path, 0o600) == 0 else {
        throw ControlSocketError.systemCall("chmod", errno)
      }
      guard Darwin.listen(descriptor, 8) == 0 else {
        throw ControlSocketError.systemCall("listen", errno)
      }
      guard fcntl(descriptor, F_SETFL, O_NONBLOCK) != -1 else {
        throw ControlSocketError.systemCall("fcntl", errno)
      }
    } catch {
      Darwin.close(descriptor)
      unlink(socketURL.path)
      throw error
    }

    listeningDescriptor = descriptor
    socketIdentity = Self.identity(of: socketURL)
    let identity = socketIdentity
    let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
    source.setEventHandler { [weak self] in
      Task {
        await self?.acceptAvailableConnections()
      }
    }
    source.setCancelHandler { [socketURL] in
      Darwin.close(descriptor)
      Self.unlinkIfOwned(socketURL, identity: identity)
    }
    self.source = source
    source.resume()
  }

  func stop() {
    if let source {
      listeningDescriptor = -1
      source.cancel()
      self.source = nil
    } else if listeningDescriptor >= 0 {
      Darwin.close(listeningDescriptor)
      listeningDescriptor = -1
      Self.unlinkIfOwned(socketURL, identity: socketIdentity)
    }
    socketIdentity = nil
    instanceLock = nil
  }

  private static func identity(of url: URL) -> (device: dev_t, inode: ino_t)? {
    var info = stat()
    guard lstat(url.path, &info) == 0 else { return nil }
    return (info.st_dev, info.st_ino)
  }

  private static func unlinkIfOwned(_ url: URL, identity: (device: dev_t, inode: ino_t)?) {
    guard let identity, let current = Self.identity(of: url),
      current.device == identity.device && current.inode == identity.inode
    else { return }
    unlink(url.path)
  }

  private func bind(_ descriptor: Int32) throws {
    var address = try UnixSocketIO.address(for: socketURL)
    let addressLength = socklen_t(address.sun_len)
    let result = withUnsafePointer(to: &address) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
        Darwin.bind(descriptor, socketAddress, addressLength)
      }
    }
    guard result == 0 else { throw ControlSocketError.systemCall("bind", errno) }
  }

  private func acceptAvailableConnections() async {
    while listeningDescriptor >= 0 {
      let client = Darwin.accept(listeningDescriptor, nil, nil)
      if client < 0 {
        if errno == EAGAIN || errno == EWOULDBLOCK { return }
        return
      }
      let flags = fcntl(client, F_GETFL)
      guard flags != -1, fcntl(client, F_SETFL, flags & ~O_NONBLOCK) != -1 else {
        Darwin.close(client)
        continue
      }
      await handleClient(client)
    }
  }

  private func handleClient(_ descriptor: Int32) async {
    defer { Darwin.close(descriptor) }

    var peerUser = uid_t()
    var peerGroup = gid_t()
    guard getpeereid(descriptor, &peerUser, &peerGroup) == 0,
      peerUser == geteuid()
    else {
      return
    }

    UnixSocketIO.setTimeout(2, on: descriptor, option: SO_RCVTIMEO)
    UnixSocketIO.setTimeout(2, on: descriptor, option: SO_SNDTIMEO)

    let response: ControlResponse
    do {
      let requestData = try UnixSocketIO.readMessage(from: descriptor)
      let request = try JSONDecoder().decode(ControlRequest.self, from: requestData)
      let start = SuspendingClock.now
      response = await handler(request)
      if request.command == .list || request.command == .checkDirty {
        let elapsed = start.duration(to: .now)
        if elapsed >= .milliseconds(500) {
          Self.logger.notice(
            "Slow \(request.command.rawValue, privacy: .public) handler: \(elapsed.description, privacy: .public)"
          )
        }
      }
    } catch {
      response = ControlResponse(
        ok: false,
        running: true,
        tabs: [],
        closedPaths: [],
        error: error.localizedDescription
      )
    }

    guard var data = try? JSONEncoder().encode(response) else { return }
    data.append(0x0A)
    try? UnixSocketIO.writeMessage(data, to: descriptor)
  }
}
