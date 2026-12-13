import AppKit
import Foundation

enum DocumentEditError: LocalizedError, Equatable {
  case changed
  case unavailable

  var errorDescription: String? {
    switch self {
    case .changed:
      "The file changed on disk. Your edits were not saved; copy them or discard and reload."
    case .unavailable:
      "Could not read the editor. Your edits were not saved."
    }
  }
}

enum DocumentEditor {
  private static let utf8BOM = Data([0xEF, 0xBB, 0xBF])

  // A textarea normalizes line endings to LF. Only accept uniform input so an
  // edit cannot silently rewrite mixed line endings elsewhere in the file.
  static func source(for data: Data) -> String? {
    guard let text = String(data: data, encoding: .utf8) else { return nil }
    let withoutCRLF = text.replacingOccurrences(of: "\r\n", with: "")
    let styles = [
      text.contains("\r\n"),
      withoutCRLF.contains("\r"),
      withoutCRLF.contains("\n"),
    ]
    guard styles.filter({ $0 }).count <= 1 else { return nil }
    return text.replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
  }

  static func data(for source: String, matching baseline: Data) -> Data {
    let original = String(decoding: baseline, as: UTF8.self)
    let formatted: String
    if original.contains("\r\n") {
      formatted = source.replacingOccurrences(of: "\n", with: "\r\n")
    } else if original.contains("\r") {
      formatted = source.replacingOccurrences(of: "\n", with: "\r")
    } else {
      formatted = source
    }
    var data = baseline.starts(with: utf8BOM) ? utf8BOM : Data()
    data.append(contentsOf: formatted.utf8)
    return data
  }

  static func save(
    _ data: Data,
    to url: URL,
    ifUnchangedFrom baseline: Data,
    presenter: NSFilePresenter? = nil
  ) throws {
    let coordinator = NSFileCoordinator(filePresenter: presenter)
    var coordinationError: NSError?
    var writeError: Error?
    coordinator.coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) {
      coordinatedURL in
      do {
        guard try DocumentDiskSnapshot.readBytes(at: coordinatedURL) == baseline else {
          throw DocumentEditError.changed
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: coordinatedURL.path)
        try data.write(to: coordinatedURL, options: .atomic)
        if let permissions = attributes[.posixPermissions] {
          try FileManager.default.setAttributes(
            [.posixPermissions: permissions], ofItemAtPath: coordinatedURL.path)
        }
      } catch {
        writeError = error
      }
    }
    if let error = writeError ?? coordinationError { throw error }
  }
}
