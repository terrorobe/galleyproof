import Foundation

/// Viewer-local presentation state; it does not change the immutable wire payload.
enum ReviewFeedbackPhase: String, Codable, Equatable, Sendable {
  case draft, submitted, received, acknowledged

  var tone: WorkspaceTone {
    switch self {
    case .draft: .neutral
    case .submitted, .received: .progress
    case .acknowledged: .positive
    }
  }

  var title: String {
    switch self {
    case .draft: "Draft · not submitted"
    case .submitted: "Submitted locally · waiting for Pi"
    case .received: "Received in Pi · awaiting acknowledgment"
    case .acknowledged: "Acknowledged"
    }
  }
}

struct ReviewSubmittedFeedback: Identifiable, Equatable, Sendable {
  let batch: ReviewFeedbackBatch
  let acknowledged: Set<ReviewChangeReference>
  var id: String { batch.id }
  var acknowledgedCount: Int {
    batch.changes.filter { acknowledged.contains($0.reference) }.count
  }
  var isFullyAcknowledged: Bool {
    !batch.changes.isEmpty && acknowledgedCount == batch.changes.count
  }
  var statusTone: WorkspaceTone { isFullyAcknowledged ? .positive : .progress }
  var shortState: String {
    if isFullyAcknowledged { return "acknowledged" }
    if acknowledgedCount > 0 {
      return "\(acknowledgedCount) of \(batch.changes.count) acknowledged"
    }
    return batch.delivered ? "received by Pi" : "waiting for Pi"
  }
  var title: String {
    if isFullyAcknowledged {
      return ReviewFeedbackPhase.acknowledged.title
    }
    if acknowledgedCount > 0 {
      return "Partly acknowledged · \(acknowledgedCount) of \(batch.changes.count) items"
    }
    return (batch.delivered ? ReviewFeedbackPhase.received : .submitted).title
  }

  func phase(for reference: ReviewChangeReference) -> ReviewFeedbackPhase {
    if acknowledged.contains(reference) { return .acknowledged }
    return batch.delivered ? .received : .submitted
  }
}
