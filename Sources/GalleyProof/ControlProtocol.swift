import Foundation

enum ControlCommand: String, Codable {
  case list
  case open
  case reviewOpen
  case review
  case close
  case closeAll
  case checkDirty
  case sessionRegister
  case sessionActivityStart
  case sessionActivitySettled
  case sessionShutdown
}

/// Plain list requests always return the complete inventory, including for older Pi guards.
enum ControlListDetail: String, Codable {
  case probe, paths
}

struct ControlRequest: Codable {
  let command: ControlCommand
  let listDetail: ControlListDetail?
  let path: String?
  let sessionID: String?
  let sessionFile: String?
  let cwd: String?
  let protocolVersion: Int?
  let clientID: String?
  let requestID: String?
  let activityGeneration: Int?
  let activityActive: Bool?
  let focus: Bool?
  let profile: String?
  let review: ReviewControlOperation?

  init(
    command: ControlCommand,
    listDetail: ControlListDetail? = nil,
    path: String? = nil,
    sessionID: String? = nil,
    sessionFile: String? = nil,
    cwd: String? = nil,
    protocolVersion: Int? = nil,
    clientID: String? = nil,
    requestID: String? = nil,
    activityGeneration: Int? = nil,
    activityActive: Bool? = nil,
    focus: Bool? = nil,
    profile: String? = nil,
    review: ReviewControlOperation? = nil
  ) {
    self.command = command
    self.listDetail = listDetail
    self.path = path
    self.sessionID = sessionID
    self.sessionFile = sessionFile
    self.cwd = cwd
    self.protocolVersion = protocolVersion
    self.clientID = clientID
    self.requestID = requestID
    self.activityGeneration = activityGeneration
    self.activityActive = activityActive
    self.focus = focus
    self.profile = profile
    self.review = review
  }
}

struct ControlTab: Codable, Equatable {
  let index: Int
  let window: Int
  let path: String
  let selected: Bool
  let title: String?
  let contentAttached: Bool?
  let renderedPath: String?
  let sessionID: String?
  let versionCount: Int?
  let working: Bool?
  let dirty: Bool?
  let editing: Bool?

  init(
    index: Int,
    window: Int,
    path: String,
    selected: Bool,
    title: String? = nil,
    contentAttached: Bool? = nil,
    renderedPath: String? = nil,
    sessionID: String? = nil,
    versionCount: Int? = nil,
    working: Bool? = nil,
    dirty: Bool? = nil,
    editing: Bool? = nil
  ) {
    self.index = index
    self.window = window
    self.path = path
    self.selected = selected
    self.title = title
    self.contentAttached = contentAttached
    self.renderedPath = renderedPath
    self.sessionID = sessionID
    self.versionCount = versionCount
    self.working = working
    self.dirty = dirty
    self.editing = editing
  }
}

struct ControlResponse: Codable, Equatable {
  let protocolVersion: Int
  let ok: Bool
  let running: Bool
  let tabs: [ControlTab]
  let closedPaths: [String]
  let error: String?
  let dirty: Bool?
  let reviews: [ReviewWorkspaceSession]?
  /// Full live inventories only. Older viewers do not report unattended Quit safety for reviews.
  let reviewBusy: Bool?
  let profile: String?
  let review: ReviewControlResult?

  /// No workspace snapshot. Keep the required arrays decodable by protocol-3 clients.
  static func live(error: String? = nil, dirty: Bool? = nil, review: ReviewControlResult? = nil)
    -> Self
  {
    Self(ok: error == nil, running: true, error: error, dirty: dirty, review: review)
  }

  init(
    protocolVersion: Int = ControlEndpoint.protocolVersion,
    ok: Bool,
    running: Bool,
    tabs: [ControlTab] = [],
    closedPaths: [String] = [],
    error: String? = nil,
    dirty: Bool? = nil,
    reviews: [ReviewWorkspaceSession]? = nil,
    reviewBusy: Bool? = nil,
    profile: String? = ViewerProfile.name ?? "default",
    review: ReviewControlResult? = nil
  ) {
    self.protocolVersion = protocolVersion
    self.ok = ok
    self.running = running
    self.tabs = tabs
    self.closedPaths = closedPaths
    self.error = error
    self.dirty = dirty
    self.reviews = reviews
    self.reviewBusy = reviewBusy
    self.profile = profile
    self.review = review
  }
}

enum ControlEndpoint {
  static let protocolVersion = 3

  static var socketURL: URL {
    ViewerProfile.supportDirectory.appendingPathComponent("control.sock")
  }
}
