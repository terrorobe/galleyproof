import CryptoKit
import Foundation

/// The anchor is computed from these exact bytes, on the same background read that supplies them.
struct PreparedReviewFile: Equatable, Sendable {
  let content: GitReviewFileContent
  let location: ReviewLocation

  init(file: GitReviewFile, content: GitReviewFileContent, comparison: GitReviewComparison) {
    self.content = content
    location = .make(file: file, content: content, comparison: comparison)
  }
}

struct GitReviewPreparation: Sendable {
  var comparison: GitReviewComparison
  let preloaded: [String: PreparedReviewFile]
  let patchID: String
}

extension GitReviewRepository {
  static let preloadByteLimit = 128 * 1024 * 1024

  func prepareFile(
    _ file: GitReviewFile, in comparison: GitReviewComparison, allowLargeFile: Bool = false
  ) throws
    -> PreparedReviewFile
  {
    try PreparedReviewFile(
      file: file, content: contents(for: file, in: comparison, allowLargeFile: allowLargeFile),
      comparison: comparison)
  }

  /// One disposable comparison cache, derived from Git and replaced on Refresh.
  func prepare(
    _ selection: GitReviewSelection, endpoints: GitReviewEndpoints? = nil,
    byteLimit: Int = preloadByteLimit, patchByteLimit: Int = maximumPatchBytes,
    untracked: [String]? = nil
  ) throws -> GitReviewPreparation {
    var comparison = try compare(
      selection, endpoints: endpoints, patchByteLimit: patchByteLimit, untracked: untracked)
    if comparison.patchOmitted {
      return GitReviewPreparation(comparison: comparison, preloaded: [:], patchID: "inventory-only")
    }
    func objects(for file: GitReviewFile) -> [String] {
      [
        comparison.oldEndpoint.kind == .workingTree ? nil : file.oldObjectID,
        comparison.newEndpoint.kind == .workingTree ? nil : file.newObjectID,
      ].compactMap { $0 }
    }
    let ids = comparison.files.flatMap { objects(for: $0) }
    let blobs = try batchBlobs(ids, byteLimit: byteLimit)
    var preloaded: [String: PreparedReviewFile] = [:]
    var usedBytes = 0
    var deferred = false
    for file in comparison.files {
      try Task.checkCancellation()
      if objects(for: file).contains(where: {
        blobs[$0] == nil
      }) {
        deferred = true
        continue
      }
      let value: GitReviewFileContent
      do {
        guard file.status != "U" else { throw GitReviewError(message: "Unmerged index entry.") }
        func side(_ endpoint: GitReviewEndpoint, path: String, object: String?) throws -> String {
          if endpoint.kind != .workingTree, let object, let result = blobs[object] {
            return try result.get()
          }
          return try readFile(path: path, at: endpoint)
        }
        let old =
          file.status == "A" || file.isUntracked || comparison.oldEndpoint.kind == .empty
          ? nil
          : try side(
            comparison.oldEndpoint, path: file.oldPath ?? file.path, object: file.oldObjectID)
        let new =
          file.status == "D"
          ? nil : try side(comparison.newEndpoint, path: file.path, object: file.newObjectID)
        value = GitReviewFileContent(oldContent: old, newContent: new, notice: nil)
      } catch is CancellationError { throw CancellationError() } catch {
        value = .unavailable(error)
      }
      if file.isUntracked
        || (comparison.oldEndpoint.kind == .empty && comparison.newEndpoint.kind != .commit),
        let source = value.newContent
      {
        comparison.totalLineCounts.additions += ReviewLineCounts.lines(in: source)
        comparison.filesAwaitingLineCounts -= 1
      }
      let bytes = value.byteCount
      guard usedBytes + bytes <= byteLimit else {
        deferred = true
        continue
      }
      usedBytes += bytes
      preloaded[file.path] = PreparedReviewFile(file: file, content: value, comparison: comparison)
    }
    if deferred {
      comparison.warnings.append(
        "This comparison exceeds the preload budget; some files load on demand.")
    }
    let patchID = SHA256.hash(data: Data(comparison.patch.utf8)).map { String(format: "%02x", $0) }
      .joined()
    return GitReviewPreparation(comparison: comparison, preloaded: preloaded, patchID: patchID)
  }

  /// The first batch checks type and size; only eligible immutable blobs enter the content batch.
  func batchBlobs(_ inputIDs: [String], byteLimit: Int) throws -> [String: Result<
    String, GitReviewError
  >] {
    let ids = Set(inputIDs).sorted()
    guard !ids.isEmpty else { return [:] }
    guard ids.allSatisfy({ $0.range(of: "^[0-9a-f]{40,64}$", options: .regularExpression) != nil })
    else {
      throw GitReviewError(message: "Invalid Git object ID.")
    }
    let input = Data((ids.joined(separator: "\n") + "\n").utf8)
    let metadata = try run(["cat-file", "--batch-check"], input: input)
    let lines = String(decoding: metadata, as: UTF8.self).split(separator: "\n")
    guard lines.count == ids.count else {
      throw GitReviewError(message: "Incomplete Git object metadata.")
    }
    var results: [String: Result<String, GitReviewError>] = [:]
    var sizes: [String: Int] = [:]
    var eligible: [String] = []
    var total = 0
    for (id, line) in zip(ids, lines) {
      let fields = line.split(separator: " ")
      guard fields.first == Substring(id) else {
        throw GitReviewError(message: "Unexpected Git object metadata.")
      }
      guard fields.count == 3, fields[1] == "blob", let size = Int(fields[2]), size >= 0 else {
        results[id] = .failure(GitReviewError(message: "Not an available text blob."))
        continue
      }
      guard size <= Self.maximumFileBytes else {
        results[id] = .failure(.fileTooLarge(Int64(size)))
        continue
      }
      guard total + size <= byteLimit else { continue }
      eligible.append(id)
      sizes[id] = size
      total += size
    }
    guard !eligible.isEmpty else { return results }
    let data = try run(
      ["cat-file", "--batch"],
      input: Data((eligible.joined(separator: "\n") + "\n").utf8),
      limit: total + eligible.count * 128)
    var position = data.startIndex
    for id in eligible {
      try Task.checkCancellation()
      guard position < data.endIndex, let end = data[position...].firstIndex(of: 10) else {
        throw GitReviewError(message: "Incomplete Git object batch.")
      }
      let fields = String(decoding: data[position..<end], as: UTF8.self).split(separator: " ")
      guard fields.count == 3, fields[0] == Substring(id), fields[1] == "blob",
        let size = Int(fields[2]), size == sizes[id], end + 1 + size < data.endIndex,
        data[end + 1 + size] == 10
      else { throw GitReviewError(message: "Git object changed or batch framing is invalid.") }
      let bytes = data[(end + 1)..<(end + 1 + size)]
      results[id] = Self.fileText(bytes)
      position = end + size + 2
    }
    guard position == data.endIndex else {
      throw GitReviewError(message: "Unexpected trailing Git batch output.")
    }
    return results
  }
}
