import Darwin
import Foundation

enum ViewerProfile {
  enum ConfigurationError: Error { case invalidProfile }

  static let name: String? = {
    do {
      return try resolveName(
        environment: ProcessInfo.processInfo.environment,
        bundleInfo: Bundle.main.infoDictionary ?? [:])
    } catch {
      fatalError("Viewer profiles must contain 1–40 letters, digits, underscores, or hyphens")
    }
  }()

  static func resolveName(environment: [String: String], bundleInfo: [String: Any]) throws
    -> String?
  {
    let name: String
    if let bundled = bundleInfo["GalleyProofProfile"] {
      // A profile-pinned bundle stays isolated when opened through Finder or a different shell.
      guard let value = bundled as? String else { throw ConfigurationError.invalidProfile }
      name = value
    } else if let value = environment["GALLEY_PROFILE"], !value.isEmpty {
      name = value
    } else {
      return nil
    }
    guard name.range(of: "\\A[a-zA-Z0-9_-]{1,40}\\z", options: .regularExpression) != nil else {
      throw ConfigurationError.invalidProfile
    }
    return name
  }

  static let supportDirectory = FileManager.default.urls(
    for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent(name.map { "Galley Proof-\($0)" } ?? "Galley Proof", isDirectory: true)

  static var defaults: UserDefaults {
    guard let name else { return .standard }
    return UserDefaults(suiteName: "io.github.terrorobe.GalleyProof.\(name)")!
  }

  static var tabbingIdentifier: String {
    "io.github.terrorobe.GalleyProof.documents" + (name.map { ".\($0)" } ?? "")
  }
}

final class ViewerInstanceLock: @unchecked Sendable {
  private let descriptor: Int32

  private init(descriptor: Int32) { self.descriptor = descriptor }

  static func acquire(at url: URL) throws -> ViewerInstanceLock? {
    let directory = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    let descriptor = Darwin.open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard descriptor >= 0 else { throw ControlSocketError.systemCall("open", errno) }
    guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
      let code = errno
      Darwin.close(descriptor)
      if code == EWOULDBLOCK { return nil }
      throw ControlSocketError.systemCall("flock", code)
    }
    return ViewerInstanceLock(descriptor: descriptor)
  }

  deinit { Darwin.close(descriptor) }
}
