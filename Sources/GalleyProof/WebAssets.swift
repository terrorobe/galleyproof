import Foundation

enum WebAssets {
  enum Error: LocalizedError {
    case missing(String)
    case unreadable(String)

    var errorDescription: String? {
      switch self {
      case .missing(let name):
        "Missing bundled web asset: \(name)"
      case .unreadable(let name):
        "Could not read bundled web asset: \(name)"
      }
    }
  }

  static func shell() throws -> String {
    try shell(template: "shell", asset: "app")
  }

  static func reviewShell() throws -> String {
    try shell(template: "review", asset: "review")
  }

  private static func shell(template name: String, asset: String) throws -> String {
    let template = try read(name, extension: "html")
    let css = try read(asset, extension: "css")
    let javascript = try read(asset, extension: "js")
      .replacingOccurrences(of: "</script", with: "<\\/script", options: .caseInsensitive)

    return
      template
      .replacingOccurrences(of: "/*__GALLEY_CSS__*/", with: css)
      .replacingOccurrences(of: "/*__GALLEY_JS__*/", with: javascript)
  }

  private static func read(_ name: String, extension fileExtension: String) throws -> String {
    let filename = "\(name).\(fileExtension)"
    let url: URL?
    if Bundle.main.bundleURL.pathExtension == "app" {
      // SwiftPM's generated Bundle.module accessor includes an absolute build
      // path fallback. Resolve the resource bundle inside the packaged app so
      // a copied app remains independent of its source checkout.
      let resourceBundle = Bundle.main.resourceURL
        .map { $0.appendingPathComponent("GalleyProof_GalleyProof.bundle") }
        .flatMap(Bundle.init(url:))
      url = resourceBundle?.url(
        forResource: name,
        withExtension: fileExtension,
        subdirectory: "Resources/Web"
      )
    } else {
      let candidates: [String?] = ["Resources/Web", "Web"]
      url =
        candidates.lazy.compactMap { subdirectory in
          Bundle.module.url(
            forResource: name,
            withExtension: fileExtension,
            subdirectory: subdirectory
          )
        }.first
    }

    guard let url, FileManager.default.fileExists(atPath: url.path) else {
      throw Error.missing(filename)
    }
    guard let contents = try? String(contentsOf: url, encoding: .utf8) else {
      throw Error.unreadable("\(name).\(fileExtension)")
    }
    return contents
  }
}
