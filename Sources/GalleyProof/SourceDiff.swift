import Foundation

enum SourceDiffLineKind: String, Codable, Equatable {
  case context
  case addition
  case deletion
}

struct SourceDiffSegment: Codable, Equatable {
  let text: String
  let changed: Bool
}

struct SourceDiffLine: Codable, Equatable {
  let kind: SourceDiffLineKind
  let oldLine: Int?
  let newLine: Int?
  let text: String
  let segments: [SourceDiffSegment]?

  init(
    kind: SourceDiffLineKind,
    oldLine: Int?,
    newLine: Int?,
    text: String,
    segments: [SourceDiffSegment]? = nil
  ) {
    self.kind = kind
    self.oldLine = oldLine
    self.newLine = newLine
    self.text = text
    self.segments = segments
  }
}

struct SourceDiff: Codable, Equatable {
  let lines: [SourceDiffLine]
  let additions: Int
  let deletions: Int

  private static let minimumLinePairSimilarity = 0.2
  private static let maximumLinePairComparisons = 400
  private static let maximumInlineCharacterWork = 2_000_000

  static func between(_ oldData: Data, and newData: Data) -> SourceDiff {
    let oldLines = sourceLines(oldData)
    let newLines = sourceLines(newData)
    let difference = newLines.difference(from: oldLines)
    var removedOffsets = Set<Int>()
    var insertedOffsets = Set<Int>()

    for change in difference {
      switch change {
      case .remove(let offset, _, _):
        removedOffsets.insert(offset)
      case .insert(let offset, _, _):
        insertedOffsets.insert(offset)
      }
    }

    var lines: [SourceDiffLine] = []
    var oldIndex = 0
    var newIndex = 0
    var additions = 0
    var deletions = 0

    while oldIndex < oldLines.count || newIndex < newLines.count {
      if oldIndex < oldLines.count, removedOffsets.contains(oldIndex) {
        lines.append(
          SourceDiffLine(
            kind: .deletion,
            oldLine: oldIndex + 1,
            newLine: nil,
            text: oldLines[oldIndex]
          ))
        oldIndex += 1
        deletions += 1
        continue
      }
      if newIndex < newLines.count, insertedOffsets.contains(newIndex) {
        lines.append(
          SourceDiffLine(
            kind: .addition,
            oldLine: nil,
            newLine: newIndex + 1,
            text: newLines[newIndex]
          ))
        newIndex += 1
        additions += 1
        continue
      }
      if oldIndex < oldLines.count, newIndex < newLines.count {
        lines.append(
          SourceDiffLine(
            kind: .context,
            oldLine: oldIndex + 1,
            newLine: newIndex + 1,
            text: newLines[newIndex]
          ))
        oldIndex += 1
        newIndex += 1
        continue
      }
      if oldIndex < oldLines.count {
        lines.append(
          SourceDiffLine(
            kind: .deletion,
            oldLine: oldIndex + 1,
            newLine: nil,
            text: oldLines[oldIndex]
          ))
        oldIndex += 1
        deletions += 1
      } else if newIndex < newLines.count {
        lines.append(
          SourceDiffLine(
            kind: .addition,
            oldLine: nil,
            newLine: newIndex + 1,
            text: newLines[newIndex]
          ))
        newIndex += 1
        additions += 1
      }
    }

    return SourceDiff(
      lines: annotateChangedSegments(in: lines),
      additions: additions,
      deletions: deletions
    )
  }

  private static func annotateChangedSegments(in lines: [SourceDiffLine]) -> [SourceDiffLine] {
    var annotated = lines
    var blockStart = 0

    while blockStart < annotated.count {
      if annotated[blockStart].kind == .context {
        blockStart += 1
        continue
      }

      var blockEnd = blockStart
      while blockEnd < annotated.count, annotated[blockEnd].kind != .context {
        blockEnd += 1
      }

      let deletionIndices = (blockStart..<blockEnd).filter {
        annotated[$0].kind == .deletion
      }
      let additionIndices = (blockStart..<blockEnd).filter {
        annotated[$0].kind == .addition
      }
      let pairedIndices = pairReplacementLines(
        deletionIndices: deletionIndices,
        additionIndices: additionIndices,
        lines: annotated
      )
      let pairedDeletionIndices = Set(pairedIndices.map(\.deletion))
      let pairedAdditionIndices = Set(pairedIndices.map(\.addition))

      for pair in pairedIndices {
        let segments = changedSegments(
          from: annotated[pair.deletion].text,
          to: annotated[pair.addition].text
        )
        annotated[pair.deletion] = annotated[pair.deletion].withSegments(segments.old)
        annotated[pair.addition] = annotated[pair.addition].withSegments(segments.new)
      }

      for index in deletionIndices where !pairedDeletionIndices.contains(index) {
        annotated[index] = annotated[index].withSegments([
          SourceDiffSegment(text: annotated[index].text, changed: true)
        ])
      }
      for index in additionIndices where !pairedAdditionIndices.contains(index) {
        annotated[index] = annotated[index].withSegments([
          SourceDiffSegment(text: annotated[index].text, changed: true)
        ])
      }

      blockStart = blockEnd
    }

    return annotated
  }

  private enum PairingChoice {
    case skipDeletion
    case skipAddition
    case pair
  }

  private static func pairReplacementLines(
    deletionIndices: [Int],
    additionIndices: [Int],
    lines: [SourceDiffLine]
  ) -> [(deletion: Int, addition: Int)] {
    guard !deletionIndices.isEmpty, !additionIndices.isEmpty else { return [] }

    let comparisonCount = deletionIndices.count * additionIndices.count
    guard comparisonCount <= maximumLinePairComparisons else { return [] }
    let deletedCharacterCount = deletionIndices.reduce(0) { result, index in
      result + lines[index].text.utf8.count
    }
    let addedCharacterCount = additionIndices.reduce(0) { result, index in
      result + lines[index].text.utf8.count
    }
    let (characterWork, overflow) = deletedCharacterCount.multipliedReportingOverflow(
      by: addedCharacterCount)
    guard !overflow, characterWork <= maximumInlineCharacterWork else { return [] }

    var scores = Array(
      repeating: Array(repeating: 0.0, count: additionIndices.count + 1),
      count: deletionIndices.count + 1
    )
    var choices = Array(
      repeating: Array(
        repeating: PairingChoice.skipDeletion,
        count: additionIndices.count + 1
      ),
      count: deletionIndices.count + 1
    )

    for deletionOffset in 1...deletionIndices.count {
      for additionOffset in 1...additionIndices.count {
        var bestScore = scores[deletionOffset - 1][additionOffset]
        var choice = PairingChoice.skipDeletion
        if scores[deletionOffset][additionOffset - 1] > bestScore {
          bestScore = scores[deletionOffset][additionOffset - 1]
          choice = .skipAddition
        }

        let similarity = lineSimilarity(
          lines[deletionIndices[deletionOffset - 1]].text,
          lines[additionIndices[additionOffset - 1]].text
        )
        let pairedScore = scores[deletionOffset - 1][additionOffset - 1] + similarity
        if similarity >= minimumLinePairSimilarity, pairedScore > bestScore {
          bestScore = pairedScore
          choice = .pair
        }

        scores[deletionOffset][additionOffset] = bestScore
        choices[deletionOffset][additionOffset] = choice
      }
    }

    var result: [(deletion: Int, addition: Int)] = []
    var deletionOffset = deletionIndices.count
    var additionOffset = additionIndices.count
    while deletionOffset > 0, additionOffset > 0 {
      switch choices[deletionOffset][additionOffset] {
      case .skipDeletion:
        deletionOffset -= 1
      case .skipAddition:
        additionOffset -= 1
      case .pair:
        result.append(
          (
            deletion: deletionIndices[deletionOffset - 1],
            addition: additionIndices[additionOffset - 1]
          ))
        deletionOffset -= 1
        additionOffset -= 1
      }
    }
    return result.reversed()
  }

  private static func lineSimilarity(_ oldText: String, _ newText: String) -> Double {
    let oldCharacters = Array(oldText)
    let newCharacters = Array(newText)
    let longestCount = max(oldCharacters.count, newCharacters.count)
    guard longestCount > 0 else { return 1 }

    let insertedCount = newCharacters.difference(from: oldCharacters).reduce(into: 0) {
      count, change in
      if case .insert = change { count += 1 }
    }
    return Double(newCharacters.count - insertedCount) / Double(longestCount)
  }

  private static func changedSegments(
    from oldText: String,
    to newText: String
  ) -> (old: [SourceDiffSegment], new: [SourceDiffSegment]) {
    let oldCharacters = Array(oldText)
    let newCharacters = Array(newText)
    let difference = newCharacters.difference(from: oldCharacters)
    var removedOffsets = Set<Int>()
    var insertedOffsets = Set<Int>()

    for change in difference {
      switch change {
      case .remove(let offset, _, _):
        removedOffsets.insert(offset)
      case .insert(let offset, _, _):
        insertedOffsets.insert(offset)
      }
    }

    return (
      segments(from: oldCharacters, changedOffsets: removedOffsets),
      segments(from: newCharacters, changedOffsets: insertedOffsets)
    )
  }

  private static func segments(
    from characters: [Character],
    changedOffsets: Set<Int>
  ) -> [SourceDiffSegment] {
    guard !characters.isEmpty else { return [] }

    var result: [SourceDiffSegment] = []
    var text = ""
    var changed = changedOffsets.contains(0)

    for (offset, character) in characters.enumerated() {
      let characterChanged = changedOffsets.contains(offset)
      if characterChanged != changed {
        result.append(SourceDiffSegment(text: text, changed: changed))
        text = ""
        changed = characterChanged
      }
      text.append(character)
    }
    result.append(SourceDiffSegment(text: text, changed: changed))
    return result
  }

  private static func sourceLines(_ data: Data) -> [String] {
    String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
  }
}

extension SourceDiffLine {
  fileprivate func withSegments(_ segments: [SourceDiffSegment]) -> SourceDiffLine {
    SourceDiffLine(
      kind: kind,
      oldLine: oldLine,
      newLine: newLine,
      text: text,
      segments: segments
    )
  }
}
