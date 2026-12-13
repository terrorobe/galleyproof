import Foundation

/// Internal control data. IPC keeps its existing human-readable blockedReason string.
struct ReviewUpdateBlocker: Equatable {
  enum Kind { case reconnect, restage, human, interaction, failure }
  let kind: Kind
  let message: String

  init(_ kind: Kind, _ message: String) {
    self.kind = kind
    self.message = message
  }
}
