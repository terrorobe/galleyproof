import XCTest

@testable import GalleyProof

final class ViewerProfileTests: XCTestCase {
  func testNativeRunnerConfinesTheDefaultProfileToItsTemporaryHome() throws {
    let environment = ProcessInfo.processInfo.environment
    let home = try XCTUnwrap(
      environment["CFFIXED_USER_HOME"], "Use make native-test or scripts/test-native.sh")
    XCTAssertEqual(environment["HOME"], home)
    XCTAssertEqual(environment["GALLEY_PROFILE"], "")
    XCTAssertNil(ViewerProfile.name)
    let root = URL(fileURLWithPath: home).resolvingSymlinksInPath()
    XCTAssertEqual(URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath(), root)
    XCTAssertEqual(
      ViewerProfile.supportDirectory.resolvingSymlinksInPath(),
      root.appendingPathComponent("Library/Application Support/Galley Proof", isDirectory: true))
  }

  func testProductionDefaultsAndExplicitDevelopmentEnvironment() throws {
    XCTAssertNil(try ViewerProfile.resolveName(environment: [:], bundleInfo: [:]))
    XCTAssertNil(
      try ViewerProfile.resolveName(environment: ["GALLEY_PROFILE": ""], bundleInfo: [:]))
    XCTAssertEqual(
      try ViewerProfile.resolveName(environment: ["GALLEY_PROFILE": "dev"], bundleInfo: [:]),
      "dev")
  }

  func testBundledPreviewProfileCannotFallThroughToProduction() throws {
    let info: [String: Any] = ["GalleyProofProfile": "preview-checkout"]
    XCTAssertEqual(
      try ViewerProfile.resolveName(environment: [:], bundleInfo: info), "preview-checkout")
    XCTAssertEqual(
      try ViewerProfile.resolveName(environment: ["GALLEY_PROFILE": ""], bundleInfo: info),
      "preview-checkout")
    XCTAssertEqual(
      try ViewerProfile.resolveName(environment: ["GALLEY_PROFILE": "other"], bundleInfo: info),
      "preview-checkout")
  }

  func testInvalidNamesFailInsteadOfSelectingAnotherProfile() {
    for value in ["", "../default", "a/b", "bad\n", String(repeating: "a", count: 41)] {
      XCTAssertThrowsError(
        try ViewerProfile.resolveName(environment: [:], bundleInfo: ["GalleyProofProfile": value]))
      if !value.isEmpty {
        XCTAssertThrowsError(
          try ViewerProfile.resolveName(environment: ["GALLEY_PROFILE": value], bundleInfo: [:])
        )
      }
    }
    XCTAssertThrowsError(
      try ViewerProfile.resolveName(
        environment: ["GALLEY_PROFILE": "dev"], bundleInfo: ["GalleyProofProfile": 123]))
  }
}
