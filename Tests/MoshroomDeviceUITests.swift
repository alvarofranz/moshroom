// Copyright (C) 2026 Moshroom. Licensed under GPLv3; see COPYING.

import XCTest
import UIKit

// Run the Moshroom Devices scheme on a trusted iPhone or iPad. The empty-host tour fixture
// disables setup actions and never marks the tour seen. Keyboard checks create a local tab,
// identify it by its new UUID, then close only that tab and restore the previous typing mode.
// They neither select a saved host nor send input to a restored terminal.
final class MoshroomDeviceUITests: XCTestCase {
  private let app = XCUIApplication()
  private var originalOrientation = UIDeviceOrientation.unknown
  private var originalMode: String?
  private var originalTab: String?
  private var localTab: String?

  override func setUpWithError() throws {
    continueAfterFailure = false
    originalOrientation = XCUIDevice.shared.orientation
    if app.state == .runningForeground { backgroundApplication() }
  }

  override func tearDownWithError() throws {
    if originalMode != nil || localTab != nil { restoreLocalTestState() }
    if app.buttons["tour.skip"].isHittable { app.buttons["tour.skip"].tap() }
    if originalOrientation != .unknown { XCUIDevice.shared.orientation = originalOrientation }
    if app.state == .runningForeground { backgroundApplication() }
  }

  private func backgroundApplication() {
    XCUIDevice.shared.press(.home)
    let background = XCTNSPredicateExpectation(predicate: NSPredicate { [app] _, _ in
      app.state == .runningBackground || app.state == .runningBackgroundSuspended
    }, object: nil)
    XCTAssertEqual(XCTWaiter.wait(for: [background], timeout: 8), .completed,
                   "Let the app save its sessions before the test relaunches it")
  }

  private func openLocalTab(typingMode: String) throws {
    app.launchArguments = ["-moshroom-welcome-tour", "-moshroom-tour-no-hosts"]
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    try tap("tour.next", timeout: 30)
    try tap("tour.next")
    try tap("tour.next")
    let choices = app.segmentedControls["tour.typing"]
    XCTAssertTrue(choices.waitForExistence(timeout: 5))
    originalMode = try XCTUnwrap(choices.buttons.allElementsBoundByIndex.first {
      ($0.value as? String) == "1" || $0.isSelected
    }?.label, "Save the existing mode before changing it")
    let mode = choices.buttons[typingMode]
    mode.tap()
    XCTAssertTrue(mode.isSelected || (mode.value as? String) == "1")
    try tap("tour.skip")
    try tap("navigation.tabs")
    let tabs = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "tabs.select."))
    let existing = Set(tabs.allElementsBoundByIndex.map(\.identifier))
    originalTab = tabs.allElementsBoundByIndex.first { ($0.value as? String) == "Active" }?.identifier
    try tap("tabs.new")
    try tap("navigation.tabs")
    let created = Set(tabs.allElementsBoundByIndex.map(\.identifier)).subtracting(existing)
    XCTAssertEqual(created.count, 1, "Input must target exactly one newly created local shell")
    localTab = try XCTUnwrap(created.first)
    try tap(try XCTUnwrap(localTab))
  }

  func testSoftwareKeyboardOnLocalTab() throws {
    try openLocalTab(typingMode: "Direct")
    // The composer is reachable even on Quick Connect. Running local help dismisses that card
    // before any coordinate tap, so a terminal tap can never select one of the user's hosts.
    try tap("terminal.compose")
    let composer = app.textViews["composer.input"]
    XCTAssertTrue(composer.waitForExistence(timeout: 5))
    composer.typeText("help")
    try tap("composer.send")
    XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 10))

    for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
      XCUIDevice.shared.orientation = orientation
      // iPad reports the new orientation before the terminal has finished rotating.
      // Avoid synthesizing a tap while its coordinate space is still moving.
      let terminal = app.webViews.firstMatch
      let aligned = XCTNSPredicateExpectation(predicate: NSPredicate { [app] _, _ in
        let window = app.windows.firstMatch.frame
        let viewport = terminal.frame
        return (window.width > window.height) == orientation.isLandscape
          && window.contains(viewport) && viewport.width >= window.width * 0.75
          && viewport.height > 0
      }, object: nil)
      XCTAssertEqual(XCTWaiter.wait(for: [aligned], timeout: 8), .completed)
      terminal.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)).tap()
      let keyboard = app.keyboards.firstMatch
      XCTAssertTrue(keyboard.waitForExistence(timeout: 10), "The terminal tap must open the software keyboard")
      let input = app.textViews["terminal.input"]
      XCTAssertTrue(input.exists)
      XCTAssertGreaterThan(input.frame.height, 0)
      let hide = app.buttons["terminal.hideKeyboard"]
      let compose = app.buttons["terminal.openComposer"]
      let accessoryReady = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
        hide.exists && hide.isHittable && compose.exists && compose.isHittable
      }, object: nil)
      let accessoryResult = XCTWaiter.wait(for: [accessoryReady], timeout: 5)
      let geometry = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
      geometry.name = "keyboard-geometry-\(orientation == .portrait ? "portrait" : "landscape")"
      geometry.lifetime = .keepAlways
      add(geometry)
      XCTAssertEqual(accessoryResult, .completed, "Both accessory actions must be visible")
      XCTAssertTrue(hide.isHittable)
      XCTAssertTrue(compose.isHittable)
      if app.windows.firstMatch.frame.width >= 375 {
        let right = app.buttons["Right"].firstMatch
        XCTAssertTrue(right.isHittable)
        XCTAssertLessThanOrEqual(right.frame.maxX, compose.frame.minX + 1, "The right arrow must be fully visible")
      }
      XCTAssertLessThanOrEqual(input.frame.maxY, hide.frame.minY + 4,
                               "The terminal cursor must stay above the keyboard accessory")

      // Tap real on-screen keys: typeText can emulate hardware input and hide the accessory.
      for letter in ["h", "e", "l", "x"] { keyboard.keys[letter].tap() }
      keyboard.keys["delete"].tap()
      keyboard.keys["p"].tap()
      XCTAssertEqual(input.value as? String, "p", "Backspace creates a terminal editing barrier")
      let capture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
      capture.name = "direct-keyboard-\(orientation == .portrait ? "portrait" : "landscape")"
      capture.lifetime = .keepAlways
      add(capture)

      compose.tap()
      XCTAssertTrue(composer.waitForExistence(timeout: 5))
      composer.typeText("draft only")
      XCTAssertEqual(composer.value as? String, "draft only")
      try tap("composer.close")
      XCTAssertTrue(hide.waitForExistence(timeout: 5), "Closing the composer must restore terminal focus")
      hide.tap()
      // This local tab is discarded below; the draft is deliberately never sent.
      if orientation == .portrait {
        try tap("terminal.compose")
        XCTAssertTrue(composer.waitForExistence(timeout: 5))
        XCTAssertEqual(composer.value as? String, "draft only", "Reopening must preserve this tab's draft")
        composer.tap()
        composer.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: "draft only".count))
        try tap("composer.close")
      }
    }
  }

  #if targetEnvironment(simulator)
  // These routes exercise the actual setup actions. Only run with the dedicated empty
  // simulator bundle. Leave host records, saved sessions and the keychain untouched.
  private func launchEmptyInstallation(skipTour: Bool = true) throws {
    try XCTSkipUnless(Bundle(for: type(of: self)).bundleIdentifier == "com.example.moshroom.finalreview.uitests")
    app.launchArguments = ["-moshroom-welcome-tour", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
    XCUIDevice.shared.orientation = .portrait
    app.launch()
    XCTAssertTrue(app.buttons["tour.skip"].waitForExistence(timeout: 30))
    if skipTour { try tap("tour.skip") }
  }

  private func capture(_ name: String) {
    let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
    image.name = name
    image.lifetime = .keepAlways
    add(image)
  }

  func testAutomaticAndDraft() throws {
    try XCTSkipUnless(Bundle(for: type(of: self)).bundleIdentifier == "com.example.moshroom.finalreview.uitests")
    try openLocalTab(typingMode: "Automatic")
    try tap("terminal.compose")
    let composer = app.textViews["composer.input"]
    XCTAssertTrue(composer.waitForExistence(timeout: 5))
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 6))
    app.typeText("Review 42")
    XCTAssertEqual(composer.value as? String, "Review 42")
    try tap("composer.snips")
    XCTAssertTrue(app.buttons["Close"].waitForExistence(timeout: 6))
    capture("snips")
    try tap("Close")
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 6))
    XCTAssertEqual(composer.value as? String, "Review 42")
    app.typeText(" ok")
    XCTAssertEqual(composer.value as? String, "Review 42 ok")
    capture("snips-return")
    backgroundApplication()
    app.activate()
    XCTAssertTrue(composer.waitForExistence(timeout: 8))
    XCTAssertEqual(composer.value as? String, "Review 42 ok")
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 6))
    app.typeText("!")
    XCTAssertEqual(composer.value as? String, "Review 42 ok!")
    capture("draft-return")
    try tap("composer.close")
    try tap("terminal.compose")
    XCTAssertTrue(composer.waitForExistence(timeout: 6))
    XCTAssertEqual(composer.value as? String, "Review 42 ok!")
    try tap("composer.close")
  }

  func testFirstHostKeyboard() throws {
    try launchEmptyInstallation(skipTour: false)
    try tap("tour.add-host")
    let alias = app.textFields["field.Alias"]
    XCTAssertTrue(alias.waitForExistence(timeout: 8))
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 6))
    // Type without tapping any field. Tapping the destination would mask focus failures.
    app.typeText("my demo")
    XCTAssertEqual(alias.value as? String, "my-demo")
    capture("host-alias")
    for (field, value) in [("Description", "demo"), ("Address", "demo.invalid"), ("Port", "99999")] {
      app.typeText("\n")
      app.typeText(value)
      XCTAssertEqual(app.textFields["field." + field].value as? String, value)
    }
    XCTAssertFalse(app.buttons["Save"].isEnabled, "Out-of-range SSH port")
    let warning = app.descendants(matching: .any).matching(identifier: "field.Port.error").firstMatch
    XCTAssertTrue(warning.waitForExistence(timeout: 4))
    let next = app.buttons["field.next"]
    XCTAssertTrue(next.waitForExistence(timeout: 4))
    XCTAssertLessThanOrEqual(warning.frame.maxY, next.frame.minY,
                             "The number pad toolbar must leave the port range visible")
    capture("host-port")
    app.typeText(XCUIKeyboardKey.delete.rawValue)
    XCTAssertEqual(app.textFields["field.Port"].value as? String, "9999")
    XCTAssertFalse(warning.exists)
    XCTAssertTrue(app.buttons["Save"].isEnabled)
    try tap("field.next")
    app.typeText("review")
    XCTAssertEqual(app.textFields["field.User"].value as? String, "review")
    app.typeText("\n")
    let password = app.secureTextFields["field.Password"]
    XCTAssertTrue(password.waitForExistence(timeout: 5))
    let empty = password.value as? String
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
    app.typeText("q")
    XCTAssertNotEqual(password.value as? String, empty, "Return must focus Password")
    capture("host-password")
    app.typeText("\n")
    // The Projects section puts the Mosh fields beyond the currently realized List rows.
    for field in ["tmuxSession", "moshServer", "moshPort", "moshCommand", "commandOnConnect", "ProxyCmd", "ProxyJump"] {
      let input = app.textFields["field." + field]
      XCTAssertTrue(input.waitForExistence(timeout: 5), "Next must reveal \(field)")
      let example = field == "moshPort" ? "52345" : "demo"
      app.typeText(example)
      XCTAssertEqual(input.value as? String, example)
      capture("advanced-" + field)
      if field != "ProxyJump" { app.typeText("\n") }
    }
    try tap("Discard")
  }

  func testEmptyToolsSetup() throws {
    for name in ["moshvault", "moshxplore", "moshify"] {
      try launchEmptyInstallation()
      try tap("navigation.launcher")
      try tap("launcher." + name)
      if name == "moshvault" {
        XCTAssertTrue(app.staticTexts["Your password vault"].waitForExistence(timeout: 5))
        capture("empty-vault")
        continue
      }
      XCTAssertTrue(app.buttons["setup.add-host"].waitForExistence(timeout: 5))
      capture("empty-" + name)
      try tap("setup.add-host")
      XCTAssertTrue(app.textFields["field.Alias"].waitForExistence(timeout: 5))
      XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 6))
      try tap("Discard")
    }
  }

  func testKeyEditorAutofocus() throws {
    try launchEmptyInstallation()
    try tap("navigation.launcher")
    try tap("launcher.settings")
    try tap("Keys & Certificates")
    try tap("Add Key")
    XCTAssertTrue(app.buttons["keys.generate"].waitForExistence(timeout: 6))
    capture("key-options")
    // This opens the editor. Do not press Create or import anything.
    try tap("keys.generate")
    let name = app.textFields["field.keyName"]
    XCTAssertTrue(name.waitForExistence(timeout: 6))
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 6))
    let previous = try XCTUnwrap(name.value as? String)
    app.typeText("7")
    XCTAssertEqual(name.value as? String, previous + "7")
    capture("key-name")
  }

  func testTourKeyShortcut() throws {
    try launchEmptyInstallation(skipTour: false)
    for _ in 0..<5 { try tap("tour.next") }
    try tap("tour.keys")
    XCTAssertTrue(app.buttons["keys.generate"].waitForExistence(timeout: 6))
    try tap("Close")
    XCTAssertTrue(app.buttons["Add Key"].waitForExistence(timeout: 6))
    XCTAssertTrue(app.buttons["Add Key"].isHittable)
  }

  func testSettingsSearchAndBack() throws {
    try launchEmptyInstallation()
    try tap("navigation.launcher")
    try tap("launcher.settings")
    let search = app.textFields["settings.search"]
    XCTAssertTrue(search.waitForExistence(timeout: 6))
    search.tap()
    search.typeText("theme")
    let theme = app.buttons["Theme & Font"]
    XCTAssertTrue(theme.waitForExistence(timeout: 5))
    XCTAssertFalse(app.buttons["settings.typing"].exists)
    capture("settings-search")
    try tap("Theme & Font")
    XCTAssertTrue(app.buttons["Add a theme"].waitForExistence(timeout: 6))
    let preview = app.descendants(matching: .any)["style.preview"]
    let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "Default"), object: preview)
    XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed)
    capture("settings-theme")
    try tap("Back")
    XCTAssertEqual(search.value as? String, "theme")
    try tap("Clear search")
    search.tap()
    search.typeText("welcome tour")
    try tap("settings.welcome-tour")
    XCTAssertTrue(app.staticTexts["tour.title"].waitForExistence(timeout: 6))
    try tap("tour.skip")
  }
  #endif

  func testWelcomeTourAccessibility() throws {
    try auditWelcomeTour(contentSize: nil)
  }

  func testWelcomeTourLargestText() throws {
    try auditWelcomeTour(contentSize: "UICTContentSizeCategoryAccessibilityXXXL")
  }

  private func auditWelcomeTour(contentSize: String?) throws {
    app.launchArguments = ["-moshroom-welcome-tour", "-moshroom-tour-no-hosts"]
    if let contentSize { app.launchArguments += ["-UIPreferredContentSizeCategoryName", contentSize] }
    app.launch()
    XCUIDevice.shared.orientation = .portrait
    let title = app.staticTexts["tour.title"]
    XCTAssertTrue(title.waitForExistence(timeout: 30))
    let pages = ["Open your first terminal", "One host, many projects", "Pick a connection",
                 "Choose how to type", "Send files with your text", "Add your server"]
    func waitForPage(_ label: String) {
      let updated = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", label), object: title)
      XCTAssertEqual(XCTWaiter.wait(for: [updated], timeout: 6), .completed, "Expected welcome page \(label)")
    }
    for (index, label) in pages.enumerated() {
      // Check the page actually changed before repeating the accessibility audit.
      waitForPage(label)
      if contentSize != nil {
        let capture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        capture.name = "tour-largest-text-\(index + 1)"
        capture.lifetime = .keepAlways
        add(capture)
      }
      try app.performAccessibilityAudit(for: [.dynamicType, .textClipped, .sufficientElementDescription])
      if index + 1 < pages.count { try tap("tour.next") }
    }
    try tap("tour.back")
    waitForPage(pages[4])
    try tap("tour.next")
    waitForPage(pages[5])
  }

  func testStoreScreenshots() throws {
    XCUIDevice.shared.orientation = UIDevice.current.userInterfaceIdiom == .pad ? .landscapeLeft : .portrait
    for scene in ["terminal", "composer", "connect", "files", "tools", "typing"] {
      app.launchArguments = ["-moshroom-store-capture", "-moshroom-tour-no-hosts"]
      app.launchEnvironment = ["MOSHROOM_STORE_SCENE": scene]
      app.launch()
      XCTAssertTrue(app.otherElements["store.capture." + scene].waitForExistence(timeout: 30))
      if scene == "terminal" {
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "Ready"),
          object: app.otherElements["store.capture." + scene])
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 20), .completed)
      }
      if scene == "composer" { XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10)) }
      // Wait for native keyboard and WebKit rendering to reach their final presentation frame.
      Thread.sleep(forTimeInterval: 1.5)
      let capture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
      capture.name = "store-" + scene
      capture.lifetime = .keepAlways
      add(capture)
      XCUIDevice.shared.press(.home)
    }
  }

  // Keep the six store images independent from this layout regression suite.
  // All screens here are read-only and use the development catalog.
  func testResponsiveCatalog() throws {
    for scene in ["player", "settings", "theme", "font", "vault", "connect", "tools"] {
      app.launchArguments = ["-moshroom-store-capture", "-moshroom-tour-no-hosts"]
      app.launchEnvironment = ["MOSHROOM_STORE_SCENE": scene]
      app.launch()
      XCTAssertTrue(app.otherElements["store.capture." + scene].waitForExistence(timeout: 30))
      for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
        XCUIDevice.shared.orientation = orientation
        let rotated = XCTNSPredicateExpectation(predicate: NSPredicate { [app] _, _ in
          let frame = app.windows.firstMatch.frame
          return frame.width > 0 && (frame.width > frame.height) == orientation.isLandscape
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [rotated], timeout: 10), .completed)
        if scene == "player" {
          let position = app.sliders["music.position"]
          XCTAssertTrue(position.waitForExistence(timeout: 5))
          XCTAssertGreaterThan(position.frame.width, 72, "The playhead must have room to move")
          XCTAssertTrue(app.windows.firstMatch.frame.contains(position.frame))
        } else if scene == "settings" {
          XCTAssertTrue(app.textFields["settings.search"].waitForExistence(timeout: 5))
        } else if scene == "font" || scene == "theme" {
          XCTAssertTrue(app.textFields["style.url"].waitForExistence(timeout: 5))
          XCTAssertFalse(app.buttons["Save"].isEnabled)
        }
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        image.name = "layout-\(orientation == .portrait ? "portrait" : "landscape")-\(scene)"
        image.lifetime = .keepAlways
        add(image)
      }
      XCUIDevice.shared.press(.home)
    }
  }

  private func tap(_ identifier: String, timeout: TimeInterval = 5) throws {
    let button = app.buttons[identifier]
    XCTAssertTrue(button.waitForExistence(timeout: timeout), "Missing control: \(identifier)")
    if !button.isHittable {
      let reachable = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in button.isHittable }, object: nil)
      XCTAssertEqual(XCTWaiter.wait(for: [reachable], timeout: timeout), .completed, "Unreachable control: \(identifier)")
    }
    button.tap()
  }

  private func restoreLocalTestState() {
    continueAfterFailure = true
    // No fallback coordinates or positional closes: only the UUID created by this test may close.
    if app.buttons["composer.close"].exists { app.buttons["composer.close"].tap() }
    if app.buttons["tour.skip"].exists { app.buttons["tour.skip"].tap() }
    if app.buttons["terminal.hideKeyboard"].isHittable { app.buttons["terminal.hideKeyboard"].tap() }
    if let localTab {
      if app.buttons["navigation.tabs"].isHittable { app.buttons["navigation.tabs"].tap() }
      let close = app.buttons[localTab.replacingOccurrences(of: "tabs.select.", with: "tabs.close.")]
      if close.waitForExistence(timeout: 3), close.isHittable { close.tap() }
      else { XCTFail("The local test tab still needs cleanup: \(localTab)") }
      if let originalTab, app.buttons[originalTab].isHittable { app.buttons[originalTab].tap() }
      else if app.buttons["Close"].isHittable { app.buttons["Close"].tap() }
    }
    // The short landscape list may not have materialized the typing picker yet.
    XCUIDevice.shared.orientation = .portrait
    var restoredMode = originalMode == nil
    if let originalMode, app.buttons["navigation.launcher"].isHittable {
      app.buttons["navigation.launcher"].tap()
      let settings = app.buttons["launcher.settings"]
      if settings.waitForExistence(timeout: 3), settings.isHittable {
        settings.tap()
        let picker = app.descendants(matching: .any).matching(identifier: "settings.typing").firstMatch
        if picker.waitForExistence(timeout: 3), picker.isHittable {
          picker.tap()
          let choice = app.buttons[originalMode]
          if choice.waitForExistence(timeout: 3), choice.isHittable {
            choice.tap()
            restoredMode = true
          }
        }
      }
    }
    XCTAssertTrue(restoredMode, "Restore the device typing preference to \(originalMode ?? "its initial value")")
  }

  func testWelcomeTourOnDevice() throws {
    app.launchArguments = ["-moshroom-welcome-tour", "-moshroom-tour-no-hosts"]
    app.launch()
    XCTAssertTrue(app.staticTexts["tour.title"].waitForExistence(timeout: 30),
                  "Unlock the device and complete any system trust or authentication prompts.")

    for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
      XCUIDevice.shared.orientation = orientation
      let rotated = XCTNSPredicateExpectation(predicate: NSPredicate { [app] _, _ in
        let frame = app.windows.firstMatch.frame
        return frame.width > 0 && (frame.width > frame.height) == orientation.isLandscape
      }, object: nil)
      XCTAssertEqual(XCTWaiter.wait(for: [rotated], timeout: 10), .completed,
                     "The app must actually rotate before checking its layout")
      for page in 1...6 {
        let title = app.staticTexts["tour.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertFalse(title.label.isEmpty)
        XCTAssertTrue(app.descendants(matching: .any).matching(
          NSPredicate(format: "label == %@", "Page \(page) of 6")).firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["tour.skip"].isHittable, "The close control must remain reachable")
        XCTAssertTrue(app.buttons["tour.next"].isHittable, "The footer must fit the device")
        if page > 1 { XCTAssertTrue(app.buttons["tour.back"].isHittable) }

        let capture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        capture.name = "tour-\(orientation == .portrait ? "portrait" : "landscape")-\(page)"
        capture.lifetime = .keepAlways
        add(capture)

        if page < 6 { app.buttons["tour.next"].tap() }
      }
      XCTAssertTrue(app.buttons["tour.add-host"].exists)
      XCTAssertFalse(app.buttons["tour.add-host"].isEnabled,
                     "The presentation-only empty fixture must not write to saved hosts")
      if orientation == .portrait {
        for _ in 0..<5 { app.buttons["tour.back"].tap() }
      }
    }
  }
}
