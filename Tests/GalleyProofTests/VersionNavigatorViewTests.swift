import AppKit
import XCTest

@testable import GalleyProof

@MainActor
final class VersionNavigatorViewTests: XCTestCase {
  func testScrollWheelSelectsAdjacentVersions() throws {
    var previousSelections = 0
    let previousControl = VersionNavigatorControl()
    previousControl.canSelectPrevious = true
    previousControl.selectPrevious = { previousSelections += 1 }
    previousControl.scrollWheel(with: try scrollEvent(delta: 1))
    XCTAssertEqual(previousSelections, 1)

    var nextSelections = 0
    let nextControl = VersionNavigatorControl()
    nextControl.canSelectNext = true
    nextControl.selectNext = { nextSelections += 1 }
    nextControl.scrollWheel(with: try scrollEvent(delta: -1))
    XCTAssertEqual(nextSelections, 1)
  }

  private func scrollEvent(delta: Int32) throws -> NSEvent {
    let event = try XCTUnwrap(
      CGEvent(
        scrollWheelEvent2Source: nil,
        units: .line,
        wheelCount: 1,
        wheel1: delta,
        wheel2: 0,
        wheel3: 0
      ))
    return try XCTUnwrap(NSEvent(cgEvent: event))
  }
}
