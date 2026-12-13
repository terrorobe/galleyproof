import CoreServices
import XCTest

@testable import GalleyProof

final class UntrackedPathInventoryTests: XCTestCase {
  func testInvalidationDuringScanCannotSeedTheNextObservation() throws {
    let inventory = UntrackedPathInventory()
    let old = try inventory.read(externalIgnoreSignature: "same") {
      inventory.invalidate()
      return ["old"]
    }
    XCTAssertEqual(old, ["old"])
    let new = try inventory.read(externalIgnoreSignature: "same") { ["new"] }
    XCTAssertEqual(new, ["new"])
    XCTAssertEqual(
      try inventory.read(externalIgnoreSignature: "same") {
        XCTFail("An unchanged list should not be scanned again")
        return []
      }, new)
  }

  func testContentOnlyEventsKeepMembershipButAmbiguousAndIgnoreEventsInvalidate() {
    typealias Watch = RepositoryChangeWatcher
    let git = "/repo/.git"
    let modified = UInt32(kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemIsFile)
    func classify(_ path: String, _ flags: UInt32 = modified) -> Watch.Change? {
      Watch.change(path: "/repo/" + path, flags: flags, gitDirectories: [git])
    }
    XCTAssertEqual(classify("file"), .contentOrRefs)
    for flag in [
      kFSEventStreamEventFlagItemCreated, kFSEventStreamEventFlagItemRemoved,
      kFSEventStreamEventFlagItemRenamed, kFSEventStreamEventFlagMustScanSubDirs,
    ] {
      XCTAssertEqual(classify("file", modified | UInt32(flag)), .membership)
    }
    XCTAssertEqual(classify("file", 0), .membership)
    for path in ["sub/.gitignore", ".git/index", ".git/info/exclude", ".git/config"] {
      XCTAssertEqual(classify(path), .membership)
    }
    XCTAssertEqual(classify(".git/refs/heads/topic"), .contentOrRefs)
    XCTAssertNil(classify(".git/objects/tmp"))
  }

  func testExternalExcludeChangesInvalidateEvenWithoutAWatcherEvent() throws {
    let git = try GitReviewFixture()
    defer { git.remove() }
    let excludes = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: excludes) }
    try git.git(["config", "core.excludesFile", excludes.path])
    try git.write("outside", "content")
    let repo = try GitReviewRepository.discover(at: git.root)
    let inventory = UntrackedPathInventory()
    func read() throws -> [String]? {
      try repo.untrackedPaths(for: GitReviewSelection(), endpoints: nil, inventory: inventory)
    }
    XCTAssertEqual(try read(), ["outside"])
    try "outside\n".write(to: excludes, atomically: true, encoding: .utf8)
    XCTAssertEqual(try read(), [])
    try FileManager.default.removeItem(at: excludes)
    XCTAssertEqual(try read(), ["outside"])
  }
}
