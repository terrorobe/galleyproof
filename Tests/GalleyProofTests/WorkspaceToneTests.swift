import SwiftUI
import XCTest

@testable import GalleyProof

final class WorkspaceToneTests: XCTestCase {
  @MainActor
  func testAdaptiveBadgeAndInlineTextContrast() {
    func luminance(_ color: Color.Resolved) -> Float {
      0.2126 * color.linearRed + 0.7152 * color.linearGreen + 0.0722 * color.linearBlue
    }
    func contrast(_ a: Float, _ b: Float) -> Float {
      (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }
    for scheme in [ColorScheme.light, .dark] {
      var environment = EnvironmentValues()
      environment.colorScheme = scheme
      let surface = (scheme == .light ? Color.white : Color(nsColor: .windowBackgroundColor))
        .resolve(in: environment)
      for tone in WorkspaceTone.allCases {
        let ink = luminance(tone.ink.resolve(in: environment))
        let fill = luminance(tone.fill.resolve(in: environment))
        XCTAssertGreaterThanOrEqual(contrast(ink, fill), 4.5, "\(tone) badge in \(scheme)")
        if tone == .pendingPublication {
          XCTAssertLessThan(ink, fill, "The solid amber badge always uses dark ink")
        } else {
          XCTAssertGreaterThanOrEqual(
            contrast(ink, luminance(surface)), 4.5, "\(tone) inline in \(scheme)")
          XCTAssertEqual(ink < fill, scheme == .light, "\(tone) must follow the appearance")
        }
      }
    }
  }
}
