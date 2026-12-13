import Foundation
import UniformTypeIdentifiers
import WebKit

enum LocalAssetState: Equatable, Sendable {
  case unavailable
  case available(modificationDate: Date, size: UInt64, fileNumber: UInt64)
}

final class LocalAssetSchemeHandler: NSObject, WKURLSchemeHandler {

  private let rootDirectory: URL
  private let shell: Data

  init(rootDirectory: URL, shell: String) {
    self.rootDirectory = rootDirectory.canonicalFileURL
    self.shell = Data(shell.utf8)
  }

  func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
    do {
      guard let requestURL = urlSchemeTask.request.url,
        requestURL.scheme == "galley",
        requestURL.host == "document"
      else {
        throw CocoaError(.fileReadInvalidFileName)
      }

      if requestURL.path == "/index.html" {
        respond(to: urlSchemeTask, url: requestURL, data: shell, mimeType: "text/html")
        return
      }

      let fileURL = try resolve(requestURL)
      let data = try Data(contentsOf: fileURL, options: [.mappedIfSafe])
      let mimeType =
        UTType(filenameExtension: fileURL.pathExtension)?.preferredMIMEType
        ?? "application/octet-stream"
      respond(to: urlSchemeTask, url: requestURL, data: data, mimeType: mimeType)
    } catch {
      urlSchemeTask.didFailWithError(error)
    }
  }

  func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {}

  func resolve(_ requestURL: URL) throws -> URL {
    guard let reference = reference(for: requestURL) else {
      throw CocoaError(.fileReadInvalidFileName)
    }
    let resolved = try reference.resolve()
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDirectory),
      !isDirectory.boolValue
    else {
      throw CocoaError(.fileReadNoSuchFile)
    }
    return resolved
  }

  func reference(for url: URL) -> LocalAssetReference? {
    LocalAssetReference(rootDirectory: rootDirectory, requestURL: url)
  }

  private func respond(
    to task: any WKURLSchemeTask,
    url: URL,
    data: Data,
    mimeType: String
  ) {
    let response = URLResponse(
      url: url,
      mimeType: mimeType,
      expectedContentLength: data.count,
      textEncodingName: mimeType.hasPrefix("text/") ? "utf-8" : nil
    )
    task.didReceive(response)
    task.didReceive(data)
    task.didFinish()
  }
}

/// The unresolved name and its authority are retained so symlink changes are revalidated on every check.
struct LocalAssetReference: Hashable, Sendable {
  private static let imageExtensions = Set([
    "avif", "bmp", "gif", "heic", "heif", "ico", "jpeg", "jpg", "png", "svg", "tif", "tiff", "webp",
  ])
  private let rootDirectory: URL
  private let relativePath: String

  init?(rootDirectory: URL, requestURL: URL) {
    guard requestURL.scheme == "galley", requestURL.host == "document" else { return nil }
    let path = (requestURL.path.removingPercentEncoding ?? requestURL.path).drop(while: {
      $0 == "/"
    })
    guard !path.isEmpty, !path.contains("\0") else { return nil }
    self.rootDirectory = rootDirectory
    self.relativePath = String(path)
  }

  static func state(at fileURL: URL) -> LocalAssetState {
    guard
      let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
      let modificationDate = attributes[.modificationDate] as? Date,
      let size = attributes[.size] as? NSNumber,
      let fileNumber = attributes[.systemFileNumber] as? NSNumber,
      attributes[.type] as? FileAttributeType == .typeRegular
    else { return .unavailable }
    return .available(
      modificationDate: modificationDate,
      size: size.uint64Value,
      fileNumber: fileNumber.uint64Value
    )
  }

  func resolve() throws -> URL {
    // Foundation cannot fully resolve a missing leaf. Resolve its parent independently so a
    // missing image below an escaping directory symlink doesn't establish an outside watch.
    let requested = rootDirectory.appendingPathComponent(relativePath, isDirectory: false)
    let resolved = requested.deletingLastPathComponent().canonicalFileURL
      .appendingPathComponent(requested.lastPathComponent, isDirectory: false).canonicalFileURL
    guard Self.imageExtensions.contains(resolved.pathExtension.lowercased()) else {
      throw CocoaError(.fileReadUnsupportedScheme)
    }

    let rootPath = rootDirectory.path.hasSuffix("/") ? rootDirectory.path : rootDirectory.path + "/"
    guard resolved.path.hasPrefix(rootPath) else {
      throw CocoaError(.fileReadNoPermission)
    }

    return resolved
  }
}
