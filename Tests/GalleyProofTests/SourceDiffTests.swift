import Foundation
import XCTest

@testable import GalleyProof

final class SourceDiffTests: XCTestCase {
  func testBuildsNumberedUnifiedLineDiff() {
    let old = Data("Title\n\nOld body\nShared".utf8)
    let new = Data("Title\n\nNew body\nShared\nAdded".utf8)

    let diff = SourceDiff.between(old, and: new)

    XCTAssertEqual(diff.additions, 2)
    XCTAssertEqual(diff.deletions, 1)
    XCTAssertEqual(
      diff.lines,
      [
        SourceDiffLine(kind: .context, oldLine: 1, newLine: 1, text: "Title"),
        SourceDiffLine(kind: .context, oldLine: 2, newLine: 2, text: ""),
        SourceDiffLine(
          kind: .deletion,
          oldLine: 3,
          newLine: nil,
          text: "Old body",
          segments: [
            SourceDiffSegment(text: "Old", changed: true),
            SourceDiffSegment(text: " body", changed: false),
          ]
        ),
        SourceDiffLine(
          kind: .addition,
          oldLine: nil,
          newLine: 3,
          text: "New body",
          segments: [
            SourceDiffSegment(text: "New", changed: true),
            SourceDiffSegment(text: " body", changed: false),
          ]
        ),
        SourceDiffLine(kind: .context, oldLine: 4, newLine: 4, text: "Shared"),
        SourceDiffLine(
          kind: .addition,
          oldLine: nil,
          newLine: 5,
          text: "Added",
          segments: [SourceDiffSegment(text: "Added", changed: true)]
        ),
      ]
    )
  }

  func testHighlightsOnlyChangedCharactersWithinReplacementLines() {
    let old = Data("Before cat after".utf8)
    let new = Data("Before dog after".utf8)

    let diff = SourceDiff.between(old, and: new)

    XCTAssertEqual(
      diff.lines[0].segments,
      [
        SourceDiffSegment(text: "Before ", changed: false),
        SourceDiffSegment(text: "cat", changed: true),
        SourceDiffSegment(text: " after", changed: false),
      ]
    )
    XCTAssertEqual(
      diff.lines[1].segments,
      [
        SourceDiffSegment(text: "Before ", changed: false),
        SourceDiffSegment(text: "dog", changed: true),
        SourceDiffSegment(text: " after", changed: false),
      ]
    )
  }

  func testPairsTheMostSimilarLinesInAnUnevenReplacementBlock() {
    let old = Data("Remove this line\nBefore cat after".utf8)
    let new = Data("Before dog after".utf8)

    let diff = SourceDiff.between(old, and: new)

    XCTAssertEqual(
      diff.lines[0].segments,
      [SourceDiffSegment(text: "Remove this line", changed: true)]
    )
    XCTAssertEqual(
      diff.lines[1].segments,
      [
        SourceDiffSegment(text: "Before ", changed: false),
        SourceDiffSegment(text: "cat", changed: true),
        SourceDiffSegment(text: " after", changed: false),
      ]
    )
    XCTAssertEqual(
      diff.lines[2].segments,
      [
        SourceDiffSegment(text: "Before ", changed: false),
        SourceDiffSegment(text: "dog", changed: true),
        SourceDiffSegment(text: " after", changed: false),
      ]
    )
  }

  func testFallsBackToWholeLinesWhenInlineComparisonWorkIsTooLarge() {
    let old = Data(
      Array(repeating: String(repeating: "a", count: 1_000), count: 20)
        .joined(separator: "\n").utf8)
    let new = Data(
      Array(repeating: String(repeating: "b", count: 1_000), count: 20)
        .joined(separator: "\n").utf8)

    let diff = SourceDiff.between(old, and: new)

    XCTAssertTrue(
      diff.lines.allSatisfy {
        $0.segments == [SourceDiffSegment(text: $0.text, changed: true)]
      })
  }

  func testTreatsUnpairedChangedLinesAsEntirelyChanged() {
    let old = Data("Removed\nShared".utf8)
    let new = Data("Shared\nAdded".utf8)

    let diff = SourceDiff.between(old, and: new)

    XCTAssertEqual(
      diff.lines[0].segments,
      [SourceDiffSegment(text: "Removed", changed: true)]
    )
    XCTAssertEqual(
      diff.lines[2].segments,
      [SourceDiffSegment(text: "Added", changed: true)]
    )
  }
}
