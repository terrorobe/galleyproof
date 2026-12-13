import AppKit
import WebKit
import XCTest

@testable import GalleyProof

@MainActor
final class NotesAcrossViewsTests: XCTestCase {
  func testNotesMatchByRawContentOnTheAnchoredSide() {
    let head = GitReviewEndpoint(
      kind: .commit, revision: String(repeating: "a", count: 40), label: "HEAD")
    let base = GitReviewEndpoint(
      kind: .commit, revision: String(repeating: "b", count: 40), label: "main")
    let working = GitReviewEndpoint(kind: .workingTree, revision: nil, label: "Working tree")
    let file = GitReviewFile(path: "a.txt", oldPath: nil, status: "M")
    func location(_ old: GitReviewEndpoint, _ oldText: String, _ newText: String) -> ReviewLocation
    {
      ReviewLocation.make(
        file: file,
        content: GitReviewFileContent(oldContent: oldText, newContent: newText, notice: nil),
        comparison: GitReviewComparison(
          root: "/checkout", selection: GitReviewSelection(), oldEndpoint: old,
          newEndpoint: working, files: [file], warnings: []))
    }
    let uncommitted = location(head, "two\n", "three\n")
    let note = ReviewNote(location: uncommitted, side: "additions", start: 1, end: 1)
    // vs base shows the same working-tree side against another base.
    XCTAssertTrue(note.shows(in: location(base, "one\n", "three\n")))
    XCTAssertFalse(note.shows(in: location(head, "two\n", "four\n")))
    let deletion = ReviewNote(location: uncommitted, side: "deletions", start: 1, end: 1)
    XCTAssertFalse(deletion.shows(in: location(base, "one\n", "three\n")))
    XCTAssertTrue(deletion.shows(in: location(head, "two\n", "four\n")))
  }

  func testLegacyTextDigestsNeedImmutableIdentityNotAnInferredBOM() throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    let repository = try GitReviewRepository.discover(at: git.root)
    let path = "anchor.txt"
    let plain = Data("tip\n".utf8)
    let marked = Data([0xef, 0xbb, 0xbf]) + plain
    try marked.write(to: git.root.appendingPathComponent(path))
    try git.commit("original")
    let original = try repository.prepare(GitReviewSelection(scope: .custom, base: "HEAD^"))
    let first = try XCTUnwrap(original.preloaded[path]).location
    func legacy(_ at: ReviewLocation, perSide: Bool) -> ReviewNote {
      // Both old readers produced "tip\n" with or without the BOM. The root commit had no old side.
      let hasOld = at.oldEndpoint.kind != .empty
      let textDigest = "d59f767a54e9c72e2328574fe3e6d506d56e35778604fa21ef4792110fb2e9c9"
      let location = ReviewLocation(
        file: at.file, oldEndpoint: at.oldEndpoint, newEndpoint: at.newEndpoint,
        contentDigest: hasOld
          ? "951d9cc84f0f5922299bd85107701da12f8da206f3aed455458fa639ee812f47"
          : "ec40821a763fec5331b11682310bff13f79cb0e12b972c89e35f903635b8ea5c",
        oldDigest: perSide && hasOld ? textDigest : nil, newDigest: perSide ? textDigest : nil)
      return ReviewNote(location: location, side: "additions", start: 1, end: 1)
    }
    let side = legacy(first, perSide: true)
    let whole = legacy(first, perSide: false)
    XCTAssertTrue(side.shows(in: first))
    XCTAssertTrue(whole.shows(in: first))
    try git.write("elsewhere", "unrelated")
    try git.commit("same blob at another commit")
    let rootBase = try XCTUnwrap(first.newEndpoint.revision) + "^"
    let fromEmpty = GitReviewSelection(scope: .custom, base: rootBase)
    let unchanged = try XCTUnwrap(repository.prepare(fromEmpty).preloaded[path]).location
    XCTAssertTrue(side.shows(in: unchanged))
    XCTAssertFalse(whole.shows(in: unchanged))

    try plain.write(to: git.root.appendingPathComponent(path))
    let working = try XCTUnwrap(repository.prepare(GitReviewSelection()).preloaded[path]).location
    let ambiguous = legacy(working, perSide: true)
    XCTAssertFalse(ambiguous.shows(in: working))
    XCTAssertNil(ambiguous.mutableAnchorDigest)
    XCTAssertFalse(legacy(working, perSide: false).shows(in: working))
    try git.commit("BOM removed")
    let different = try XCTUnwrap(repository.prepare(fromEmpty).preloaded[path]).location
    XCTAssertFalse(side.shows(in: different))
    XCTAssertFalse(ambiguous.shows(in: different))
    XCTAssertFalse(ambiguous.shows(in: first))
  }

  func testPathLookupSelectionAndAnchorNeverAliasAnotherUnicodeSpelling() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    let nfc = "caf\u{e9}.txt"
    let nfd = "cafe\u{301}.txt"
    try git.write("a.txt", "\u{e9}")
    try git.write(nfc, "before")
    try git.commit("base")
    try git.write("a.txt", "e\u{301}")
    try git.write(nfc, "after")
    try git.commit("tip")
    let view = try TreeViewFixture(root: git.root)
    defer { view.close() }
    let model = view.model
    model.applyComparison(GitReviewSelection(scope: .committed))
    try await waitUntil { !model.isLoading && model.location?.file.path == "a.txt" }
    let comparison = try XCTUnwrap(model.comparison)
    XCTAssertTrue(model.canNavigateChanges, "The selected file has a normalization-only diff")
    let exact = try XCTUnwrap(comparison.files.first { $0.path != "a.txt" })
    let alias = nfc.utf8.elementsEqual(exact.path.utf8) ? nfd : nfc
    model.selectFile(alias)
    XCTAssertEqual(model.selectedPath, "a.txt")
    let content = try model.repository.contents(for: exact, in: comparison)
    let other = GitReviewFile(path: alias, oldPath: nil, status: "M")
    let anchor = ReviewLocation.make(file: other, content: content, comparison: comparison)
    let shown = ReviewLocation.make(file: exact, content: content, comparison: comparison)
    let renamed = GitReviewFile(path: "destination", oldPath: exact.path, status: "R")
    let rename = GitReviewComparison(
      root: comparison.root, selection: comparison.selection, oldEndpoint: comparison.oldEndpoint,
      newEndpoint: comparison.newEndpoint, files: [renamed], warnings: [])
    for side in ["additions", "deletions"] {
      let note = ReviewNote(location: anchor, side: side, start: 1, end: 1)
      XCTAssertFalse(note.shows(in: shown))
      XCTAssertNil(note.file(in: comparison, trackedPaths: model.paths))
      XCTAssertNil(note.file(in: rename, trackedPaths: [exact.path]))
    }
  }

  func testNotesShowAcrossViewsTurnOutdatedAndShowOpensTheirComparison() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("a.txt", "one\n")
    try git.commit("base")
    try git.git(["checkout", "-b", "topic"])
    try git.write("a.txt", "two\n")
    try git.commit("topic")
    try git.write("a.txt", "three\n")
    let view = try TreeViewFixture(root: git.root)
    defer { view.close() }
    let model = view.model

    model.showView(.uncommitted)
    try await waitUntil { !model.isLoading && model.location != nil }
    model.showingRangeEditor = true
    model.addRangeNote()
    try model.endComposing(try XCTUnwrap(model.composingNoteID), captured: "Working tree note")
    let note = try XCTUnwrap(model.notes.first)
    XCTAssertEqual(note.start, 1)
    XCTAssertTrue(note.location.isProvisional)
    let card = "[data-note-id=\"\(note.id)\"]"
    try await waitUntil { model.noteStates[note.id] == .shown }

    // vs main has the same working-tree content on the new side.
    model.chooseBase("main")
    try await waitUntil {
      !model.isLoading && model.comparisonView == .base && model.location != nil
        && model.noteStates[note.id] == .shown
    }
    try await waitForJavaScript(
      model.webView,
      "document.querySelector('#review-code \(card)')?.textContent.includes('Working tree note') === true"
    )

    // The last commit shows other content; the working tree still matches the anchor.
    model.showView(.commits)
    try await waitUntil {
      !model.isLoading && model.comparisonView == .commits
        && model.noteStates[note.id] == .elsewhere
    }
    model.addNote()
    try model.endComposing(try XCTUnwrap(model.composingNoteID), captured: "Commit note")
    let commitNote = try XCTUnwrap(model.notes.last)

    model.showView(.uncommitted)
    try await waitUntil { !model.isLoading && model.location == note.location }
    try await waitForJavaScript(model.webView, "!!document.querySelector('#review-code \(card)')")
    try git.write("a.txt", "four\n")
    model.refresh()
    try await waitUntil {
      !model.isLoading && model.noteStates[note.id] == .outdated
        && model.noteStates[commitNote.id] == .elsewhere
    }
    XCTAssertEqual(model.notes.first, note)
    try await waitForJavaScript(
      model.webView,
      """
      (() => {
        const list = document.querySelector('.review-file-notes:not([hidden])');
        const code = document.getElementById('review-code');
        return list?.querySelector('\(card)')?.textContent.includes('Outdated · New line 1') === true &&
          !!(list.compareDocumentPosition(code) & Node.DOCUMENT_POSITION_FOLLOWING) &&
          !code.querySelector('\(card)') && code.querySelector('diffs-container')?.shadowRoot?.textContent.includes('four') === true;
      })()
      """)

    // Show opens the commit note's own comparison, pinned, and reveals it there.
    model.showNote(commitNote.id)
    try await waitUntil {
      !model.isLoading && model.comparisonView == .other && model.location != nil
        && model.noteStates[commitNote.id] == .shown
    }
    XCTAssertEqual(
      model.comparison?.newEndpoint.revision, commitNote.location.newEndpoint.revision)
    // The outdated note stays listed with its file in every comparison that has the file.
    XCTAssertEqual(Set(model.notesInView.map(\.id)), [commitNote.id, note.id])
    XCTAssertTrue(model.canNavigateNotes)
    try await waitForJavaScript(model.webView, annotationText("Commit note"))
    XCTAssertNil(model.error)
  }

  func testShowAndNextNoteRevealUnchangedFilesWithBrowsingOff() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("a.txt", "base\n")
    try git.write("z.txt", "context\n")
    try git.commit("base")
    try git.write("a.txt", "work\n")
    let view = try TreeViewFixture(root: git.root)
    defer { view.close() }
    let model = view.model
    model.refresh()
    try await waitUntil { model.location?.file.path == "a.txt" }
    model.showAllFiles = true
    model.selectFile("z.txt")
    try await waitUntil { model.location?.file.status == "=" }
    model.addNote()
    let id = try XCTUnwrap(model.composingNoteID)
    model.updateComposedText(id, "Unchanged context")
    model.endComposing(id)
    let anchor = try XCTUnwrap(model.location)
    try await waitUntil { model.noteStates[id] == .shown }
    try await waitForJavaScript(model.webView, treeNoteCount(path: "z.txt", count: 1))

    model.selectFile("a.txt")
    model.showAllFiles = false
    // Replace the comparison cache: the unchanged file has not been loaded in this view.
    model.refresh()
    try await waitUntil { !model.isLoading && model.noteStates[id] == .shown }
    XCTAssertEqual(model.notesInView.map(\.id), [id])
    model.nextNote()
    try await waitUntil { model.showAllFiles && model.location == anchor }
    XCTAssertEqual(model.comparisonView, .uncommitted)
    XCTAssertNil(model.endpoints)
    try await waitForJavaScript(model.webView, annotationText("Unchanged context"))
    try await waitForJavaScript(model.webView, treeNoteCount(path: "z.txt", count: 1))

    // A verified, cached Show should also select its target and enable the tree row.
    model.selectFile("a.txt")
    model.showAllFiles = false
    model.showNote(id)
    XCTAssertTrue(model.showAllFiles)
    XCTAssertEqual(model.location, anchor)
    XCTAssertNil(model.error)
  }

  func testPinnedShowCanSelectAnUnchangedOldSideLine() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("a.txt", "base\n")
    try git.write("z.txt", "old context\n")
    try git.commit("base")
    try git.write("a.txt", "tip\n")
    try git.commit("tip")
    let view = try TreeViewFixture(root: git.root)
    defer { view.close() }
    let model = view.model
    model.refresh()
    try await waitUntil { !model.isLoading && model.canShowCommits }
    model.showView(.commits)
    try await waitUntil { model.location?.file.path == "a.txt" }
    model.showAllFiles = true
    model.selectFile("z.txt")
    try await waitUntil { model.location?.file.status == "=" }
    let note = ReviewNote(
      location: try XCTUnwrap(model.location), side: "deletions", start: 1, end: 1,
      body: "Old context line")
    model.notes = [note]
    model.selectFile("a.txt")
    model.showAllFiles = false
    // Both sides of the new comparison differ from the note. Its pinned comparison still
    // has the exact old side as unchanged context, which only loads on demand.
    try git.write("z.txt", "different context\n")
    try git.commit("newer tip")
    try git.write("a.txt", "work\n")
    model.showView(.uncommitted)
    try await waitUntil { !model.isLoading && model.noteStates[note.id] == .elsewhere }
    model.showNote(note.id)
    try await waitUntil { model.comparisonView == .other && model.location == note.location }
    XCTAssertEqual(model.endpoints, note.location.originalComparison.endpoints)
    XCTAssertTrue(model.showAllFiles)
    XCTAssertEqual(model.effectiveDisplayMode, "old")
    try await waitForJavaScript(model.webView, annotationText("Old context line"))
    XCTAssertEqual(model.noteStates[note.id], .shown)
    XCTAssertNil(model.error)
  }

  func testDeferredChangedFileRequiresProofAndShowRechecksUnreadBytes() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    for path in ["a.txt", "z.txt"] { try git.write(path, "base\n") }
    try git.commit("base")
    for path in ["a.txt", "z.txt"] { try git.write(path, "work\n") }
    let view = try TreeViewFixture(root: git.root)
    defer { view.close() }
    let model = view.model
    let repository = model.repository
    let selection = GitReviewSelection()
    let preparation = try repository.prepare(selection, byteLimit: 0)
    let comparison = preparation.comparison
    let file = try XCTUnwrap(comparison.files.first { $0.path == "z.txt" })
    XCTAssertNil(preparation.preloaded[file.path])
    let anchor = ReviewLocation.make(
      file: file, content: try repository.contents(for: file, in: comparison),
      comparison: comparison)
    // A real pre-side-digest anchor of the decoded contents cannot prove mutable raw bytes.
    let legacyAnchor = ReviewLocation(
      file: file, oldEndpoint: comparison.oldEndpoint, newEndpoint: comparison.newEndpoint,
      contentDigest: "6143a3300ca004b6b1abf8693a51158340aa88ebdad585b5e23986b1143fc0ca")
    let valid = ReviewNote(
      location: anchor, side: "additions", start: 1, end: 1, body: "Original line")
    let legacy = ReviewNote(location: legacyAnchor, side: "additions", start: 1, end: 1)
    model.notes = [valid, legacy]
    model.applyPreparedComparison(
      RepositoryReviewPreparedState(
        preparation: preparation,
        paths: try repository.trackedPaths(at: comparison.newEndpoint)),
      selection: selection)
    XCTAssertNotEqual(model.noteStates[valid.id], .shown, "Unread is not evidence of a match")
    try await waitUntil {
      model.location?.file.path == "a.txt" && model.noteStates[valid.id] == .shown
        && model.noteStates[legacy.id] == .elsewhere
    }
    try await waitForJavaScript(model.webView, treeNoteCount(path: "z.txt", count: 1))

    // Neither preloading nor classification installed z.txt. Its working bytes have changed
    // since classification. Even its original pinned comparison cannot reproduce the line.
    let saved = try valid.change()
    try git.write("z.txt", "new work\n")
    model.showNote(valid.id)
    try await waitUntil {
      model.error?.contains("Outdated") == true && model.noteStates[valid.id] == .outdated
    }
    XCTAssertEqual(model.selectedPath, "a.txt")
    XCTAssertFalse(model.canGoBack)
    XCTAssertNil(model.endpoints)
    XCTAssertEqual(model.noteStates[legacy.id], .elsewhere)
    try await waitForJavaScript(model.webView, treeNoteCount(path: "z.txt", count: 1))
    model.selectFile("z.txt")
    try await waitForJavaScript(
      model.webView,
      "document.querySelector('.review-file-notes [data-note-id=\"\(valid.id)\"]')?.textContent.includes('Outdated · New line 1') === true"
    )
    XCTAssertEqual(try model.notes.first(where: { $0.id == valid.id })?.change(), saved)
  }

  func testMissingOriginalCommitDoesNotSelectOrPersistAnotherFile() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("a.txt", "base\n")
    try git.commit("base")
    try git.write("a.txt", "work\n")
    let view = try TreeViewFixture(root: git.root)
    defer { view.close() }
    let model = view.model
    model.refresh()
    try await waitUntil { model.location != nil }
    let location = try XCTUnwrap(model.location)
    let missing = GitReviewEndpoint(
      kind: .commit, revision: String(repeating: "0", count: 40), label: "unavailable")
    let anchor = ReviewLocation(
      file: GitReviewFile(path: "gone.txt", oldPath: nil, status: "M"),
      oldEndpoint: location.oldEndpoint, newEndpoint: missing, contentDigest: "legacy anchor")
    let note = ReviewNote(location: anchor, side: "additions", start: 1, end: 1, body: "Retain")
    model.notes = [note]
    model.onComparisonPrepared = { _, _, _ in XCTFail("Committed an unverified destination") }
    model.showNote(note.id)
    try await waitUntil {
      model.error?.contains("Original comparison for gone.txt unavailable") == true
    }
    XCTAssertEqual(model.location, location)
    XCTAssertEqual(model.selectedPath, location.file.path)
    XCTAssertEqual(model.comparisonView, .uncommitted)
    XCTAssertFalse(model.showAllFiles)
    XCTAssertEqual(model.notes, [note])
  }

  func testCardEditsOnlyItsVerifiedFileSelectionAcrossComparisons() async throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("a.txt", "base\n")
    try git.commit("base")
    try git.git(["checkout", "-b", "topic"])
    try git.write("a.txt", "tip\n")
    try git.commit("tip")
    try git.write("a.txt", "work\n")
    let view = try TreeViewFixture(root: git.root)
    defer { view.close() }
    let model = view.model
    model.refresh()
    try await waitUntil { model.location != nil }
    model.addNote()
    let id = try XCTUnwrap(model.composingNoteID)
    model.updateComposedText(id, "Across views")
    model.endComposing(id)
    let card = "document.querySelector('.review-file-notes [role=button]')"
    try await waitForJavaScript(model.webView, "\(card)?.textContent.includes('Across views')")
    _ = try await model.webView.evaluateJavaScript(
      """
      window.firstCard = \(card);
      const render = window.renderReview;
      window.renderReview = p => { render(p); window.renderedID = p.id; window.fileGen = p.fileGeneration; }; true
      """)
    model.chooseBase("main")
    try await waitUntil { !model.isLoading && model.comparisonView == .base }
    let location = try XCTUnwrap(model.location)
    try await waitForJavaScript(
      model.webView, "window.renderedID === '\(location.id)' && !!\(card)")
    // Use the following selection message as a barrier for the stale click's delivery.
    _ = try await model.webView.evaluateJavaScript(
      """
      window.firstCard.click();
      window.webkit.messageHandlers.reviewEvent.postMessage({type:'selection', id:'\(location.id)',
        range:{side:'additions', start:1, end:1}}); true
      """)
    try await waitUntil { model.selectedRange?.start == 1 }
    XCTAssertNil(model.composingNoteID)
    _ = try await model.webView.evaluateJavaScript("\(card).click(); true")
    try await waitUntil { model.composingNoteID == id }
    model.endComposing(id)
    try await waitForJavaScript(model.webView, "!!\(card)")

    // Refresh can reproduce the exact same location ID. A message from the retired card still
    // belongs to its earlier file selection.
    _ = try await model.webView.evaluateJavaScript(
      "window.beforeRefresh = \(card); window.previousGen = window.fileGen; true")
    model.refresh()
    try await waitForJavaScript(
      model.webView, "window.renderedID === '\(location.id)' && fileGen > previousGen && !!\(card)")
    _ = try await model.webView.evaluateJavaScript(
      "window.beforeRefresh.click(); window.webkit.messageHandlers.reviewEvent.postMessage({type:'gesture', selecting:true}); true"
    )
    try await waitUntil { model.isSelecting }
    XCTAssertNil(model.composingNoteID)
    XCTAssertNil(model.error)
  }

  private func treeNoteCount(path: String, count: Int) -> String {
    "document.querySelector('file-tree-container')?.shadowRoot?.querySelector('[data-item-path=\"\(path)\"]')?.getAttribute('aria-description')?.endsWith(' · \(count) note\(count == 1 ? "" : "s")') === true"
  }

  private func annotationText(_ text: String) -> String {
    let literal = String(data: try! JSONEncoder().encode(text), encoding: .utf8)!
    return
      "[...document.querySelectorAll('.review-annotation')].some(node => node.textContent.includes(\(literal)))"
  }

}
