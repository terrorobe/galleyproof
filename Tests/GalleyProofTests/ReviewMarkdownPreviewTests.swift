import WebKit
import XCTest

@testable import GalleyProof

@MainActor
final class ReviewMarkdownPreviewTests: XCTestCase {
  func testPreviewUsesPreparedEndpointsAndReturnsToAnchoredSource() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = RepositoryReviewModel(
      repository: GitReviewRepository(root: root),
      store: ReviewMetadataStore(directory: root.appendingPathComponent("metadata")))
    defer { model.close() }
    model.webView.frame = NSRect(x: 0, y: 0, width: 1100, height: 700)
    let file = GitReviewFile(path: "Guide.MD", oldPath: "Old.markdown", status: "R")
    let deleted = GitReviewFile(path: "gone.md", oldPath: nil, status: "D")
    let added = GitReviewFile(path: "empty.md", oldPath: nil, status: "A")
    let source = GitReviewFile(path: "source.txt", oldPath: nil, status: "M")
    let deferred = GitReviewFile(path: "large.md", oldPath: nil, status: "M")
    let staged = """
      # Staged heading

      - [x] Done

      <img src="image.png" alt="Snapshot image"> [Link](https://example.org)
      <script>window.untrustedSnapshotRan = true</script>
      """
    let selection = GitReviewSelection(scope: .staged)
    let comparison = GitReviewComparison(
      root: root.path, selection: selection,
      oldEndpoint: GitReviewEndpoint(kind: .commit, revision: "base", label: "base"),
      newEndpoint: GitReviewEndpoint(kind: .index, revision: nil, label: "index"),
      files: [file, deleted, added, source, deferred], warnings: [])
    func prepared(_ file: GitReviewFile, _ old: String?, _ new: String?, notice: String? = nil)
      -> PreparedReviewFile
    {
      PreparedReviewFile(
        file: file, content: GitReviewFileContent(oldContent: old, newContent: new, notice: notice),
        comparison: comparison)
    }
    let snapshots = [
      prepared(file, "# Before rename", staged), prepared(deleted, "# Deleted heading", nil),
      prepared(added, nil, ""), prepared(source, "before", "after"),
      prepared(deferred, nil, nil, notice: "Load this file separately."),
    ]
    let result = RepositoryReviewPreparedState(
      preparation: GitReviewPreparation(
        comparison: comparison,
        preloaded: Dictionary(uniqueKeysWithValues: snapshots.map { ($0.location.file.path, $0) }),
        patchID: "test"), paths: [])
    model.applyPreparedComparison(result, selection: selection)
    try "# Checkout heading".write(
      to: root.appendingPathComponent(file.path), atomically: true, encoding: .utf8)
    XCTAssertEqual(model.markdownPreviewSides, [.old, .new])
    XCTAssertNil(model.markdownPreviewSide)
    model.chooseDisplayMode("unified")
    let saved = ReviewNote(
      location: try XCTUnwrap(model.location), side: "deletions", start: 1, end: 1,
      body: "Original wording")
    model.notes = [saved]
    model.setMarkdownPreview(model.markdownPreviewSides.last)
    let preview = "document.getElementById('review-markdown')"
    let article = "\(preview)?.shadowRoot?.querySelector('article')"
    func waitForHeading(_ heading: String) async throws {
      try await waitForJavaScript(
        model.webView,
        "!\(preview)?.hidden && \(article)?.querySelector('h1')?.textContent === '\(heading)'")
    }
    try await waitForHeading("Staged heading")
    try await waitForJavaScript(
      model.webView,
      """
      !window.untrustedSnapshotRan && !\(article).querySelector('script, [href], [src]') &&
      \(article).querySelector('input[type=checkbox]').disabled &&
      \(article).textContent.includes('Snapshot image') && document.getElementById('review-code').hidden
      """)
    XCTAssertFalse(model.canAnnotate)
    XCTAssertFalse(model.canNavigateChanges)
    model.addNote()
    XCTAssertEqual(model.notes, [saved])
    model.setMarkdownPreview(.old)
    try await waitForHeading("Before rename")
    model.showNote(saved.id)
    XCTAssertEqual(model.effectiveDisplayMode, "unified")
    XCTAssertTrue(model.canAnnotate)
    try await waitForJavaScript(
      model.webView,
      "\(preview).hidden && !!document.querySelector('[data-note-id=\"\(saved.id)\"]')")

    model.editNote(saved.id)
    let editor = "document.querySelector('.review-composer textarea')"
    try await waitForJavaScript(model.webView, "!!\(editor)")
    _ = try await model.webView.evaluateJavaScript("\(editor).value = 'Latest draft'; true")
    model.setMarkdownPreview(.new)
    try await waitForHeading("Staged heading")
    XCTAssertNil(model.composingNoteID)
    XCTAssertEqual(model.notes.first?.body, "Latest draft")

    model.selectFile(deleted.path)
    XCTAssertEqual(model.markdownPreviewSides, [.old])
    model.setMarkdownPreview(model.markdownPreviewSides.last)
    try await waitForHeading("Deleted heading")
    model.selectFile(added.path)
    XCTAssertNil(model.markdownPreviewSide)
    XCTAssertEqual(model.markdownPreviewSides, [.new], "An empty blob is present")
    model.setMarkdownPreview(.new)
    try await waitForJavaScript(
      model.webView, "!\(preview).hidden && \(article).textContent === ''")
    for path in [source.path, deferred.path] {
      model.selectFile(path)
      model.setMarkdownPreview(.new)
      XCTAssertTrue(model.markdownPreviewSides.isEmpty)
      XCTAssertNil(model.markdownPreviewSide)
      XCTAssertEqual(model.effectiveDisplayMode, "unified")
    }
    XCTAssertNil(model.error)
  }
}
