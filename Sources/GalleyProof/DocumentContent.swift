import Foundation

struct DocumentContent: Equatable, Sendable {
  var title: String?
  var markdown: String

  static func parse(_ data: Data, fileURL: URL) -> DocumentContent {
    let source = String(decoding: data, as: UTF8.self)
    return DocumentFilterPipeline.standard.apply(
      to: DocumentContent(title: nil, markdown: source),
      context: DocumentFilterContext(fileURL: fileURL)
    )
  }
}

struct DocumentFilterContext: Sendable {
  let fileURL: URL
}

protocol DocumentFilter: Sendable {
  func apply(to document: DocumentContent, context: DocumentFilterContext) -> DocumentContent
}

struct DocumentFilterPipeline: Sendable {
  let filters: [any DocumentFilter]

  static let standard = DocumentFilterPipeline(filters: [DraftBodyTitleFilter()])

  func apply(to document: DocumentContent, context: DocumentFilterContext) -> DocumentContent {
    filters.reduce(document) { current, filter in
      filter.apply(to: current, context: context)
    }
  }
}

/// Body drafts store their proposed issue, pull request, or discussion title on
/// the first line. GitHub receives only the remaining lines as the body.
struct DraftBodyTitleFilter: DocumentFilter {
  func apply(to document: DocumentContent, context: DocumentFilterContext) -> DocumentContent {
    guard context.fileURL.lastPathComponent.hasSuffix("--body.md") else {
      return document
    }

    let normalized = document.markdown.replacingOccurrences(of: "\r\n", with: "\n")
    guard let newline = normalized.firstIndex(of: "\n") else {
      let title = normalized.trimmingCharacters(in: .whitespaces)
      return DocumentContent(title: title.isEmpty ? nil : title, markdown: "")
    }

    let title = normalized[..<newline].trimmingCharacters(in: .whitespaces)
    var body = String(normalized[normalized.index(after: newline)...])
    if body.hasPrefix("\n") {
      body.removeFirst()
    }

    return DocumentContent(title: title.isEmpty ? nil : title, markdown: body)
  }
}

extension URL {
  var canonicalFileURL: URL {
    standardizedFileURL.resolvingSymlinksInPath()
  }
}
