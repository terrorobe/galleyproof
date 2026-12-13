import Darwin
import Foundation

enum ControlSocketError: LocalizedError, Sendable {
  case pathTooLong
  case alreadyRunning
  case systemCall(String, Int32)

  var errorDescription: String? {
    switch self {
    case .pathTooLong:
      "The Galley Proof control socket path is too long."
    case .alreadyRunning:
      "Another Galley Proof instance already owns this profile."
    case .systemCall(let call, let code):
      "\(call) failed: \(String(cString: strerror(code)))"
    }
  }
}

enum UnixSocketIO {
  static let maximumMessageSize = 1_048_576

  static func address(for socketURL: URL) throws -> sockaddr_un {
    let bytes = Array(socketURL.path.utf8CString)
    var address = sockaddr_un()
    let addressLength = MemoryLayout<UInt8>.size + MemoryLayout<sa_family_t>.size + bytes.count
    guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path),
      addressLength <= Int(UInt8.max)
    else {
      throw ControlSocketError.pathTooLong
    }

    address.sun_len = UInt8(addressLength)
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutablePointer(to: &address.sun_path) { pointer in
      pointer.withMemoryRebound(to: CChar.self, capacity: bytes.count) { destination in
        bytes.withUnsafeBufferPointer { source in
          if let sourceAddress = source.baseAddress {
            memcpy(destination, sourceAddress, bytes.count)
          }
        }
      }
    }
    return address
  }

  static func setTimeout(_ seconds: Int, on descriptor: Int32, option: Int32) {
    var timeout = timeval(tv_sec: seconds, tv_usec: 0)
    let timeoutSize = socklen_t(MemoryLayout.size(ofValue: timeout))
    _ = withUnsafePointer(to: &timeout) { pointer in
      setsockopt(descriptor, SOL_SOCKET, option, pointer, timeoutSize)
    }
  }

  static func readMessage(from descriptor: Int32) throws -> Data {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while data.count <= maximumMessageSize {
      let count = Darwin.read(descriptor, &buffer, buffer.count)
      if count > 0 {
        data.append(buffer, count: count)
        if data.last == 0x0A { break }
      } else if count == 0 {
        break
      } else if errno == EINTR {
        continue
      } else {
        throw ControlSocketError.systemCall("read", errno)
      }
    }
    guard !data.isEmpty, data.count <= maximumMessageSize else {
      throw CocoaError(.fileReadCorruptFile)
    }
    if data.last == 0x0A { data.removeLast() }
    return data
  }

  static func writeMessage(_ data: Data, to descriptor: Int32) throws {
    try data.withUnsafeBytes { rawBuffer in
      guard var pointer = rawBuffer.baseAddress else { return }
      var remaining = rawBuffer.count
      while remaining > 0 {
        let count = Darwin.send(descriptor, pointer, remaining, MSG_NOSIGNAL)
        if count > 0 {
          remaining -= count
          pointer = pointer.advanced(by: count)
        } else if count < 0 && errno == EINTR {
          continue
        } else {
          throw ControlSocketError.systemCall("write", errno)
        }
      }
    }
  }
}
