import XCTest

/// Helpers shared by the journeys. The class is `nonisolated` and its members `@MainActor`, so
/// it compiles under both default isolation settings: XCTestCase's initializers and `setUp`
/// aren't main-actor isolated.
nonisolated class JourneyCase: XCTestCase {
  /// Makkah, 14:00 on Wednesday 14 October 2026.
  static let makkahAfternoon = "2026-10-14T14:00:00+03:00"

  @MainActor
  func launch(_ arguments: [String], clean: Bool = false) -> XCUIApplication {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments =
      ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"] + (clean ? ["-cleanStart"] : [])
      + arguments
    app.launch()
    XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30))
    XCTAssertTrue(element("save.status", in: app).waitForExistence(timeout: 30))
    return app
  }

  @MainActor
  func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
    app.descendants(matching: .any).matching(identifier: identifier).firstMatch
  }

  /// The element's label, without the directional isolates (U+2068, U+2069) that Foundation puts
  /// around arguments interpolated into strings.
  @MainActor
  func label(_ identifier: String, in app: XCUIApplication, timeout: TimeInterval = 10) -> String {
    let element = element(identifier, in: app)
    if !element.waitForExistence(timeout: timeout) {
      reveal(element, in: app)
    }
    XCTAssertTrue(element.exists, "\(identifier) is missing")
    return Self.clean(element.label)
  }

  static func clean(_ text: String) -> String {
    text.filter { $0 != "\u{2068}" && $0 != "\u{2069}" }
  }

  @MainActor
  @discardableResult
  func screenshot(_ name: String) -> XCUIScreenshot {
    let screenshot = XCUIScreen.main.screenshot()
    let attachment = XCTAttachment(screenshot: screenshot)
    attachment.name = name
    attachment.lifetime = .keepAlways
    add(attachment)
    return screenshot
  }

  @MainActor
  func attach(_ text: String, named name: String) {
    let attachment = XCTAttachment(string: text)
    attachment.name = name
    attachment.lifetime = .keepAlways
    add(attachment)
  }

  /// Chooses an option of a picker that pushes a list, and waits to come back.
  @MainActor
  func pick(_ option: String, from identifier: String, of app: XCUIApplication) {
    let picker = element(identifier, in: app)
    reveal(picker, in: app)
    picker.tap()
    let row = app.buttons[option].firstMatch
    XCTAssertTrue(row.waitForExistence(timeout: 10), "\(option) isn't offered")
    row.tap()
    XCTAssertTrue(app.navigationBars["PhoneWidgets"].waitForExistence(timeout: 10))
  }

  /// Taps a segment of the language picker.
  @MainActor
  func chooseLanguage(_ name: String, in app: XCUIApplication) {
    let control = app.segmentedControls["settings.language"]
    reveal(control, in: app)
    control.buttons[name].tap()
    XCTAssertTrue(control.buttons[name].isSelected)
  }

  /// Goes back to the settings screen.
  @MainActor
  func goBack(in app: XCUIApplication) {
    app.navigationBars.buttons.element(boundBy: 0).tap()
    XCTAssertTrue(app.navigationBars["PhoneWidgets"].waitForExistence(timeout: 10))
  }

  /// Scrolls until the element is hittable: back toward the top first, then down. Lists load
  /// their rows lazily, so a row off screen may not exist until it's scrolled to.
  @MainActor
  func reveal(_ element: XCUIElement, in app: XCUIApplication) {
    if element.waitForExistence(timeout: 2) && element.isHittable { return }
    for _ in 0..<3 where !(element.exists && element.isHittable) {
      app.swipeDown(velocity: .fast)
    }
    for _ in 0..<25 where !(element.exists && element.isHittable) {
      app.swipeUp(velocity: .slow)
    }
    XCTAssertTrue(element.exists, "\(element) is missing")
  }

  /// Scrolls to a navigation link of the settings screen and opens it.
  @MainActor
  func open(_ identifier: String, in app: XCUIApplication) {
    let link = element(identifier, in: app)
    reveal(link, in: app)
    link.tap()
  }
}

/// Helpers for the journeys that place a widget on the Home Screen, through Springboard.
nonisolated class HomeScreenCase: JourneyCase {
  /// Adds a widget to the Home Screen the way a person does: a long press, Edit, Add Widget, the
  /// app, the widget in its size, Add Widget, Done.
  ///
  /// Only the long press is repeated: it can miss when it comes before the Home Screen is ready.
  /// Opening the gallery again doesn't help when it lacks the app; the README says what does. A
  /// step whose button or page doesn't come says that the widget couldn't be placed, so it isn't
  /// taken for a fault in what the widget shows.
  @MainActor
  func addWidget(
    _ name: String, size: String, to springboard: XCUIApplication, file: StaticString = #filePath,
    line: UInt = #line
  ) {
    /// Waits for a condition the next step needs.
    func need(_ step: String, timeout: TimeInterval = 20, _ condition: () -> Bool) {
      XCTAssertTrue(
        wait(timeout, for: condition),
        "The widget \"\(name)\" couldn't be placed: \(step). \(springboard.debugDescription)",
        file: file, line: line)
    }
    func tap(_ label: String) {
      let element = labelled(label, in: springboard)
      need("no \(label)") { element.exists && element.isHittable }
      element.tap()
    }

    XCUIDevice.shared.press(.home)
    need("no Home Screen") { springboard.state == .runningForeground }
    let edit = labelled("Edit", in: springboard)
    for _ in 0..<6 where !edit.exists {
      // Empty space between the icons and the dock.
      springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
        .press(forDuration: 1.5)
      wait(5) { edit.exists }
    }
    tap("Edit")
    tap("Add Widget")
    let search = springboard.searchFields["Search Widgets"].firstMatch
    need("no widget gallery") { search.exists && search.isHittable }
    search.tap()
    // Typing needs the field's focus, which the keyboard shows.
    wait(5) { springboard.keyboards.firstMatch.exists }
    search.typeText("PhoneWidgets")
    let app = springboard.collectionViews.cells["PhoneWidgets"].firstMatch
    // The unfiltered list can have the app's row too, out of reach under the keyboard.
    need("the gallery doesn't list the app, see the README", timeout: 30) {
      app.exists && app.isHittable
    }
    app.tap()

    // The app's widgets are pages, one for each size of each widget.
    let page = springboard.descendants(matching: .any)
      .matching(NSPredicate(format: "label BEGINSWITH 'PhoneWidgets, '")).firstMatch
    need("the gallery shows no widget of the app") { page.exists }
    func isShown() -> Bool {
      page.label == "PhoneWidgets, \(name)" && page.value as? String == "Widget, \(size)"
    }
    for _ in 0..<5 where !isShown() {
      page.swipeLeft()
      wait(2, for: isShown)
    }
    need("the gallery doesn't show it in the size \(size)", timeout: 1, isShown)
    let add = springboard.buttons.matching(NSPredicate(format: "label CONTAINS 'Add Widget'"))
      .firstMatch
    need("no button to add it") { add.exists && add.isHittable }
    add.tap()
    tap("Done")
    let widget = placedWidget(in: springboard)
    need("it isn't on the Home Screen") { widget.exists && widget.isHittable }
  }

  /// Waits until `condition` holds, for `timeout` seconds at most, and says whether it does.
  @MainActor
  @discardableResult
  func wait(_ timeout: TimeInterval, for condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
      guard Date() < deadline else { return false }
      usleep(300_000)
    }
    return true
  }

  @MainActor
  private func labelled(_ label: String, in springboard: XCUIApplication) -> XCUIElement {
    springboard.descendants(matching: .any)
      .matching(NSPredicate(format: "label == %@", label)).firstMatch
  }

  /// Removes the PhoneWidgets widgets it finds on the Home Screen, so a rerun starts from none.
  /// While Springboard is busy, a press or a tap can miss. Going Home closes what it left open,
  /// and the widget is pressed again.
  @MainActor
  func removeWidgets(from springboard: XCUIApplication) {
    func tap(_ label: String) -> Bool {
      let element = labelled(label, in: springboard)
      // The menu's buttons don't always count as hittable, though a tap reaches them.
      guard element.waitForExistence(timeout: 10) else { return false }
      element.tap()
      return true
    }
    let widget = placedWidget(in: springboard)
    for _ in 0..<5 {
      guard showWidget(on: springboard) else { break }
      widget.press(forDuration: 1.5)
      if tap("Remove Widget"), tap("Remove") { wait(5) { !widget.exists } }
    }
    XCTAssertFalse(
      widget.exists, "The widget couldn't be removed. \(springboard.debugDescription)")
  }

  /// The placed widget on the page on screen: Springboard names it after the app and gives it
  /// the value "Widget". On a page off screen it has neither the value nor a frame.
  @MainActor
  func placedWidget(in springboard: XCUIApplication) -> XCUIElement {
    springboard.descendants(matching: .any)
      .matching(NSPredicate(format: "identifier == 'PhoneWidgets' AND value == 'Widget'"))
      .firstMatch
  }

  /// Goes to the Home Screen and to the page that holds the widget: Springboard comes back to
  /// the page of apps, not always to the page the widget was added to.
  @MainActor
  @discardableResult
  func showWidget(on springboard: XCUIApplication) -> Bool {
    XCUIDevice.shared.press(.home)
    let widget = placedWidget(in: springboard)
    if widget.waitForExistence(timeout: 3) && widget.isHittable { return true }
    // Toward the first page, then back the other way.
    let swipes: [() -> Void] =
      Array(repeating: { springboard.swipeRight() }, count: 2)
      + Array(repeating: { springboard.swipeLeft() }, count: 4)
    for swipe in swipes {
      swipe()
      if widget.waitForExistence(timeout: 2) && widget.isHittable { return true }
    }
    return false
  }
}
