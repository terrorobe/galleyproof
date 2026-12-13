import Foundation

struct ViewerWindowSession: Codable, Equatable, Sendable {
  var openFilePaths: [String]
  var selectedFilePath: String?
  var frame: String?
}

struct ReviewWindowSession: Codable, Equatable, Sendable {
  var reviewIDs: [String]
  var selectedReviewID: String?
}

enum ReviewDraftRole: String, Codable, Sendable { case body, draft }

struct ReviewDraftSession: Codable, Equatable, Sendable {
  var path: String
  var role: ReviewDraftRole
  var unavailableReason: String?
  var resourceID: String?
}

struct ReviewWorkspaceSession: Codable, Equatable, Sendable {
  let id: String
  var title: String
  let root: String?
  var drafts: [ReviewDraftSession]
  var selectedDraftPath: String?
  var frame: String?
  var isOpen: Bool
  /// Layout may augment the ledger only when it describes the same committed composition.
  var presentationRevision: String?

  init(
    root: String? = nil, drafts: [ReviewDraftSession], selectedDraftPath: String?, frame: String?,
    isOpen: Bool = true, id: String? = nil, title: String? = nil,
    presentationRevision: String? = nil
  ) {
    self.id = id ?? root ?? UUID().uuidString
    self.title =
      title ?? root.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "Document review"
    self.root = root
    self.drafts = drafts
    self.selectedDraftPath = selectedDraftPath
    self.frame = frame
    self.isOpen = isOpen
    self.presentationRevision = presentationRevision
  }

  private enum CodingKeys: String, CodingKey {
    case id, title, root, drafts, selectedDraftPath, frame, isOpen, presentationRevision
  }
  init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let root = try c.decodeIfPresent(String.self, forKey: .root)
    // Current checkout-only sessions use the canonical root as identity.
    guard let id = try c.decodeIfPresent(String.self, forKey: .id) ?? root else {
      throw DecodingError.dataCorruptedError(
        forKey: .id, in: c, debugDescription: "Missing workspace identity")
    }
    self.init(
      root: root, drafts: try c.decode([ReviewDraftSession].self, forKey: .drafts),
      selectedDraftPath: try c.decodeIfPresent(String.self, forKey: .selectedDraftPath),
      frame: try c.decodeIfPresent(String.self, forKey: .frame),
      isOpen: try c.decode(Bool.self, forKey: .isOpen), id: id,
      title: try c.decodeIfPresent(String.self, forKey: .title),
      presentationRevision: try c.decodeIfPresent(String.self, forKey: .presentationRevision))
  }
}

struct ViewerSession: Codable, Equatable, Sendable {
  var windows: [ViewerWindowSession]
  var frontmostFilePath: String?
  var reviews: [ReviewWorkspaceSession] = []
  var reviewWindows: [ReviewWindowSession] = []
  var frontmostReviewID: String?

  static let empty = ViewerSession(windows: [], frontmostFilePath: nil)

  var openFilePaths: [String] {
    windows.flatMap(\.openFilePaths) + reviews.filter(\.isOpen).flatMap { $0.drafts.map(\.path) }
  }

  init(
    windows: [ViewerWindowSession], frontmostFilePath: String?,
    reviews: [ReviewWorkspaceSession] = [],
    reviewWindows: [ReviewWindowSession] = [],
    frontmostReviewID: String? = nil
  ) {
    self.windows = windows
    self.frontmostFilePath = frontmostFilePath
    self.reviews = reviews
    self.reviewWindows = reviewWindows
    self.frontmostReviewID = frontmostReviewID
  }

  private enum CodingKeys: String, CodingKey {
    case windows, frontmostFilePath, reviews, reviewWindows, frontmostReviewID, frontmostReviewRoot
  }
  init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      windows: try c.decode([ViewerWindowSession].self, forKey: .windows),
      frontmostFilePath: try c.decodeIfPresent(String.self, forKey: .frontmostFilePath),
      reviews: try c.decodeIfPresent([ReviewWorkspaceSession].self, forKey: .reviews) ?? [],
      reviewWindows: try c.decodeIfPresent([ReviewWindowSession].self, forKey: .reviewWindows)
        ?? [],
      frontmostReviewID: try c.decodeIfPresent(String.self, forKey: .frontmostReviewID)
        ?? c.decodeIfPresent(String.self, forKey: .frontmostReviewRoot))
  }
  func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(windows, forKey: .windows)
    try c.encodeIfPresent(frontmostFilePath, forKey: .frontmostFilePath)
    try c.encode(reviews, forKey: .reviews)
    try c.encode(reviewWindows, forKey: .reviewWindows)
    try c.encodeIfPresent(frontmostReviewID, forKey: .frontmostReviewID)
  }

  func removingStandaloneTabs(at filePaths: Set<String>) -> ViewerSession {
    let remainingWindows = windows.compactMap { window -> ViewerWindowSession? in
      let remaining = window.openFilePaths.filter { !filePaths.contains($0) }
      guard !remaining.isEmpty else { return nil }
      return ViewerWindowSession(
        openFilePaths: remaining,
        selectedFilePath: window.selectedFilePath.flatMap { filePaths.contains($0) ? nil : $0 }
          ?? remaining.last,
        frame: window.frame)
    }
    return ViewerSession(
      windows: remainingWindows,
      frontmostFilePath: frontmostFilePath.flatMap { filePaths.contains($0) ? nil : $0 }
        ?? remainingWindows.first?.selectedFilePath,
      reviews: reviews, reviewWindows: reviewWindows, frontmostReviewID: frontmostReviewID)
  }
}

@MainActor
final class ViewerSessionStore {
  private let defaults: UserDefaults
  private let key: String

  init(defaults: UserDefaults = ViewerProfile.defaults, key: String = "ViewerSession") {
    self.defaults = defaults
    self.key = key
  }
  func load() -> ViewerSession {
    guard let data = defaults.data(forKey: key),
      let session = try? JSONDecoder().decode(ViewerSession.self, from: data)
    else { return .empty }
    return session
  }
  func save(_ session: ViewerSession) {
    guard let data = try? JSONEncoder().encode(session) else { return }
    defaults.set(data, forKey: key)
  }
}
