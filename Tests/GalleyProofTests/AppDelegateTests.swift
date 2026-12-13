import AppKit
import XCTest

@testable import GalleyProof

@MainActor
final class AppDelegateTests: XCTestCase {
  func testMainMenuProvidesNativeTextFinderCommands() throws {
    let application = NSApplication.shared
    let originalMainMenu = application.mainMenu
    let originalWindowsMenu = application.windowsMenu
    let originalAutomaticTabbing = NSWindow.allowsAutomaticWindowTabbing
    defer {
      application.mainMenu = originalMainMenu
      application.windowsMenu = originalWindowsMenu
      NSWindow.allowsAutomaticWindowTabbing = originalAutomaticTabbing
    }

    let delegate = AppDelegate()
    delegate.applicationWillFinishLaunching(
      Notification(name: NSApplication.willFinishLaunchingNotification, object: application)
    )

    let reviewMenu = try XCTUnwrap(
      application.mainMenu?.items.first { $0.submenu?.title == "Review" }?.submenu)
    for title in ["Add Review Feedback", "Comment on Line Range…", "Compare Revisions…"] {
      let item = try XCTUnwrap(reviewMenu.item(withTitle: title))
      XCTAssertTrue(item.target === delegate)
      XCTAssertNotNil(item.action)
      XCTAssertEqual(item.keyEquivalent, "")
      XCTAssertFalse(delegate.validateMenuItem(item))
    }
    // The review window's own shortcuts; none collides with document or tab commands.
    for (title, key, modifiers) in [
      ("Show Feedback", "i", [.command, .option]), ("Comment", "c", [.command, .shift]),
      ("Review and Send Feedback…", "\r", [.command, .shift]),
      ("Show Files", "s", [.command, .control]),
      ("Previous Change", AppDelegate.upArrow, [.command, .option]),
      ("Next Change", AppDelegate.downArrow, [.command, .option]),
      ("Previous Note", AppDelegate.upArrow, [.command, .control]),
      ("Next Note", AppDelegate.downArrow, [.command, .control]),
      ("Back", "[", [.command]), ("Forward", "]", [.command]),
    ] as [(String, String, NSEvent.ModifierFlags)] {
      let item = try XCTUnwrap(reviewMenu.item(withTitle: title))
      XCTAssertTrue(item.target === delegate)
      XCTAssertEqual(item.keyEquivalent, key, title)
      XCTAssertEqual(item.keyEquivalentModifierMask, modifiers, title)
      XCTAssertFalse(delegate.validateMenuItem(item))
    }
    XCTAssertNil(reviewMenu.item(withTitle: "Reviewed"))
    // Comparison views use Option-Command so Command-digit stays with document tabs.
    for (title, key) in [
      ("Pi’s Comparison", "1"), ("Uncommitted Changes", "2"), ("Commits", "3"),
      ("Changes Since Base", "4"), ("Older Commit", "["), ("Newer Commit", "]"),
      ("Choose Base…", "b"),
    ] {
      let item = try XCTUnwrap(reviewMenu.item(withTitle: title))
      XCTAssertTrue(item.target === delegate)
      XCTAssertEqual(item.keyEquivalent, key)
      XCTAssertEqual(item.keyEquivalentModifierMask, [.command, .option])
      XCTAssertFalse(delegate.validateMenuItem(item))
    }

    let editMenu = try XCTUnwrap(
      application.mainMenu?.items.first { $0.submenu?.title == "Edit" }?.submenu)
    XCTAssertNotNil(editMenu.item(withTitle: "Copy"))
    XCTAssertNotNil(editMenu.item(withTitle: "Select All"))
    let findMenu = try XCTUnwrap(editMenu.item(withTitle: "Find")?.submenu)

    assertTextFinderItem(
      findMenu.item(withTitle: "Find…"),
      action: .showFindInterface,
      key: "f",
      target: delegate
    )
    assertTextFinderItem(
      findMenu.item(withTitle: "Find Next"),
      action: .nextMatch,
      key: "g",
      target: delegate
    )
    assertTextFinderItem(
      findMenu.item(withTitle: "Find Previous"),
      action: .previousMatch,
      key: "g",
      modifiers: [.command, .shift],
      target: delegate
    )
    assertTextFinderItem(
      findMenu.item(withTitle: "Use Selection for Find"),
      action: .setSearchString,
      key: "e",
      target: delegate
    )
  }

  func testReopenClosedTabMenuShortcutAndAvailability() throws {
    let application = NSApplication.shared
    let originalMainMenu = application.mainMenu
    let originalWindowsMenu = application.windowsMenu
    defer {
      application.mainMenu = originalMainMenu
      application.windowsMenu = originalWindowsMenu
    }
    let workspace = WorkspaceController(suppressWindowPresentation: true)
    defer { workspace.closeAll() }
    let delegate = AppDelegate(workspace: workspace)
    delegate.applicationWillFinishLaunching(
      Notification(name: NSApplication.willFinishLaunchingNotification, object: application)
    )
    let fileMenu = try XCTUnwrap(
      application.mainMenu?.items.first { $0.submenu?.title == "File" }?.submenu)
    let item = try XCTUnwrap(fileMenu.item(withTitle: "Reopen Closed Tab"))
    XCTAssertTrue(item.target === delegate)
    XCTAssertEqual(item.action, NSSelectorFromString("reopenClosedTab:"))
    XCTAssertEqual(item.keyEquivalent, "t")
    XCTAssertEqual(item.keyEquivalentModifierMask, [.command, .shift])
    XCTAssertFalse(delegate.validateMenuItem(item))

    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("galley-reopen-menu-\(UUID().uuidString).md")
    try "# Draft".write(to: url, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(at: url) }
    workspace.open(url, focus: false).window?.performClose(nil)
    XCTAssertTrue(delegate.validateMenuItem(item))
    application.sendAction(try XCTUnwrap(item.action), to: item.target, from: item)
    XCTAssertEqual(workspace.controllers.map(\.fileURL), [url.canonicalFileURL])
    XCTAssertFalse(delegate.validateMenuItem(item))
  }

  func testReviewMenuRequiresVisibleInventoryAndMatchesCodeCapabilities() async throws {
    let application = NSApplication.shared
    let originalMainMenu = application.mainMenu
    let originalWindowsMenu = application.windowsMenu
    let originalAutomaticTabbing = NSWindow.allowsAutomaticWindowTabbing
    defer {
      application.mainMenu = originalMainMenu
      application.windowsMenu = originalWindowsMenu
      NSWindow.allowsAutomaticWindowTabbing = originalAutomaticTabbing
    }
    let git = try GitReviewFixture()
    defer { git.remove() }
    try git.write("code.swift", "old\n")
    try git.commit("base")
    try git.write("code.swift", "new\n")
    let workspace = WorkspaceController(
      suppressWindowPresentation: true,
      reviewStore: ReviewMetadataStore(directory: git.root.appendingPathComponent(".git/review")))
    let review = try await workspace.openReview(git.root, focus: false)
    workspace.focusReview(review, activate: false)
    defer {
      workspace.reviewBridge.stop()
      review.finishClosing()
    }
    let model = try XCTUnwrap(review.model)
    for _ in 0..<200 {
      if !model.isLoading && model.location != nil { break }
      try await Task.sleep(for: .milliseconds(25))
    }
    XCTAssertNotNil(model.location)
    let delegate = AppDelegate(workspace: workspace)
    delegate.applicationWillFinishLaunching(
      Notification(name: NSApplication.willFinishLaunchingNotification, object: application))
    let menu = try XCTUnwrap(
      application.mainMenu?.items.first { $0.submenu?.title == "Review" }?.submenu)
    let send = try XCTUnwrap(menu.item(withTitle: "Review and Send Feedback…"))
    let feedback = review.presentationModel
    feedback.canSubmit = true
    feedback.recipient = "fixture"
    var recipients: [String] = []
    feedback.onSubmit = { recipients.append($0) }
    XCTAssertTrue(delegate.validateMenuItem(send))
    application.sendAction(try XCTUnwrap(send.action), to: send.target, from: send)
    XCTAssertTrue(feedback.showing)
    XCTAssertEqual(feedback.section, .drafts)
    XCTAssertTrue(recipients.isEmpty)
    XCTAssertTrue(delegate.validateMenuItem(send))
    XCTAssertEqual(send.title, "Send Feedback")
    // Lay out the real footer. A model change before its next render must not retarget the menu.
    review.window?.contentView?.layoutSubtreeIfNeeded()
    feedback.recipient = "not-yet-displayed"
    application.sendAction(try XCTUnwrap(send.action), to: send.target, from: send)
    XCTAssertEqual(recipients, ["fixture"])
    // Expanding Awaiting Pi keeps the list and its Send open; a hidden list opens first.
    feedback.showSubmitted()
    XCTAssertTrue(delegate.validateMenuItem(send))
    XCTAssertEqual(send.title, "Send Feedback")
    feedback.showing = false
    XCTAssertTrue(delegate.validateMenuItem(send))
    XCTAssertEqual(send.title, "Review and Send Feedback…")
    application.sendAction(try XCTUnwrap(send.action), to: send.target, from: send)
    XCTAssertTrue(feedback.showing)
    XCTAssertEqual(feedback.section, .drafts)
    XCTAssertEqual(recipients, ["fixture"])
    feedback.error = "Storage failed"
    XCTAssertFalse(delegate.validateMenuItem(send))
    feedback.error = nil
    feedback.showing = false
    let next = try XCTUnwrap(menu.item(withTitle: "Next Change"))
    XCTAssertTrue(delegate.validateMenuItem(next))
    model.mode = "new"
    XCTAssertFalse(delegate.validateMenuItem(next))
    model.mode = "split"
    let comment = try XCTUnwrap(menu.item(withTitle: "Comment"))
    XCTAssertTrue(delegate.validateMenuItem(comment))
    XCTAssertEqual(comment.title, "Comment on File")
    let back = try XCTUnwrap(menu.item(withTitle: "Back"))
    XCTAssertFalse(delegate.validateMenuItem(back))
    application.sendAction(try XCTUnwrap(comment.action), to: comment.target, from: comment)
    XCTAssertEqual(model.notes.count, 1)
    XCTAssertEqual(model.notes.first?.start, 0)
    XCTAssertEqual(review.window?.isKeyWindow, false)
  }

  private func assertTextFinderItem(
    _ item: NSMenuItem?,
    action: NSTextFinder.Action,
    key: String,
    modifiers: NSEvent.ModifierFlags = [.command],
    target: AnyObject,
    file: StaticString = #filePath,
    line: UInt = #line
  ) {
    guard let item else {
      XCTFail("Missing text finder menu item", file: file, line: line)
      return
    }
    XCTAssertEqual(
      item.action,
      NSSelectorFromString("performTextFinderAction:"),
      file: file,
      line: line
    )
    XCTAssertTrue(item.target === target, file: file, line: line)
    XCTAssertEqual(item.tag, action.rawValue, file: file, line: line)
    XCTAssertEqual(item.keyEquivalent, key, file: file, line: line)
    XCTAssertEqual(item.keyEquivalentModifierMask, modifiers, file: file, line: line)
  }
}
