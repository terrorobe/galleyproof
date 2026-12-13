import Foundation
import XCTest

@testable import GalleyProof

final class DocumentContentTests: XCTestCase {
  func testBodyDraftExtractsTitleAndLeadingSeparator() {
    let data = Data("Fix retry behavior\n\n## Summary\n\nBody.\n".utf8)
    let url = URL(fileURLWithPath: "/tmp/github--owner--repo--pr-new-retry--body.md")

    let document = DocumentContent.parse(data, fileURL: url)

    XCTAssertEqual(document.title, "Fix retry behavior")
    XCTAssertEqual(document.markdown, "## Summary\n\nBody.\n")
  }

  func testBodyDraftNormalizesWindowsLineEndings() {
    let data = Data("A title\r\n\r\nBody\r\n".utf8)
    let url = URL(fileURLWithPath: "/tmp/github--owner--repo--issue-new--body.md")

    let document = DocumentContent.parse(data, fileURL: url)

    XCTAssertEqual(document.title, "A title")
    XCTAssertEqual(document.markdown, "Body\n")
  }

  func testCommentDraftKeepsEveryLineInMarkdown() {
    let source = "This first line is body text.\n\nMore text.\n"
    let data = Data(source.utf8)
    let url = URL(fileURLWithPath: "/tmp/github--owner--repo--issue-12--comment-initial.md")

    let document = DocumentContent.parse(data, fileURL: url)

    XCTAssertNil(document.title)
    XCTAssertEqual(document.markdown, source)
  }

  func testBodyDraftWithOnlyTitleHasEmptyBody() {
    let data = Data("Only a title".utf8)
    let url = URL(fileURLWithPath: "/tmp/github--owner--repo--issue-new--body.md")

    let document = DocumentContent.parse(data, fileURL: url)

    XCTAssertEqual(document.title, "Only a title")
    XCTAssertEqual(document.markdown, "")
  }

  func testFilterPipelineAppliesFiltersInOrder() {
    struct AppendFilter: DocumentFilter {
      let value: String
      func apply(to document: DocumentContent, context: DocumentFilterContext) -> DocumentContent {
        DocumentContent(title: document.title, markdown: document.markdown + value)
      }
    }

    let pipeline = DocumentFilterPipeline(filters: [
      AppendFilter(value: "a"), AppendFilter(value: "b"),
    ])
    let result = pipeline.apply(
      to: DocumentContent(title: nil, markdown: ""),
      context: DocumentFilterContext(fileURL: URL(fileURLWithPath: "/tmp/draft.md"))
    )

    XCTAssertEqual(result.markdown, "ab")
  }
}

final class WebAssetsTests: XCTestCase {
  func testBundledShellHasAllPlaceholdersExpanded() throws {
    let shell = try WebAssets.shell()

    XCTAssertTrue(shell.contains("window.renderDocument"))
    XCTAssertTrue(shell.contains(".markdown-body"))
    XCTAssertFalse(shell.contains("__GALLEY_CSS__"))
    XCTAssertFalse(shell.contains("__GALLEY_JS__"))
  }
}
