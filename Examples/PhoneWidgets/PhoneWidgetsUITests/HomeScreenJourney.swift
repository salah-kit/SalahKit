import XCTest

/// The real widget extension on the Home Screen, driven through Springboard.
///
/// The journey adds the medium widget the way a person does (Edit, Add Widget, the app, the
/// medium size, Add Widget, Done), then checks what the real extension produced: in Springboard's
/// accessibility tree, which exposes the widget's text and identifiers, and in the diagnostics log
/// the extension writes to the App Group, which the app's "Widget log" screen shows.
///
/// It runs on a simulator in English with the app's language set to Arabic, so Arabic names on the
/// Home Screen come from the extension's explicit-locale catalog lookup, not the system language.
///
/// Hosted CI runners skip it (`PHONEWIDGETS_SKIP_HOME_SCREEN=1`, set by the workflow through
/// `TEST_RUNNER_PHONEWIDGETS_SKIP_HOME_SCREEN`): it waits for WidgetKit to run the extension after
/// each of four saves, which a cold hosted simulator doesn't do on a schedule a pull request
/// should wait on or fail for.
nonisolated final class HomeScreenJourney: HomeScreenCase {
  /// How long a changed save may take to produce a new timeline in the extension.
  static let reloadWait: TimeInterval = 60
  /// How long an unchanged save is watched for a timeline it shouldn't cause.
  static let quietWait: TimeInterval = 30

  @MainActor
  override func setUp() async throws {
    if ProcessInfo.processInfo.environment["PHONEWIDGETS_SKIP_HOME_SCREEN"] == "1" {
      throw XCTSkip(
        "Skipped on hosted CI runners: this journey runs on a local simulator.")
    }
  }

  @MainActor
  func testRealExtensionOnTheHomeScreen() throws {
    let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")

    // (d) A fresh start: no settings in the App Group, as on a fresh install.
    var app = launch([], clean: true)
    XCTAssertTrue(element("setup.waiting", in: app).exists)
    app.terminate()
    removeWidgets(from: springboard)
    addWidget("PhoneWidgets", size: "Medium", to: springboard)
    XCTAssertEqual(widgetText("widget.title", in: springboard), "Choose a place")
    XCTAssertEqual(
      widgetText("widget.message", in: springboard), "Open PhoneWidgets to choose a place.")
    screenshot("10-home-setup-required")

    // Setting up in the app reloads the widget: Makkah, English names.
    app = launch(["-place", "makkah", "-method", "ummAlQura", "-language", "en"])
    XCTAssertEqual(label("save.status", in: app), "Save 1: changed, widget reload requested.")
    let english = waitForRecord(of: app, fingerprint: label("settings.fingerprint", in: app))
    XCTAssertEqual(english.fajrName, "Fajr")
    XCTAssertTrue(english.locale.hasPrefix("en"))
    goBack(in: app)
    showWidget(on: springboard)
    XCTAssertTrue(widgetText("widget.row.fajr", in: springboard).hasPrefix("Fajr"))
    // The live countdown says what it counts.
    let countdown = widgetText("widget.next.countdown", in: springboard)
    XCTAssertTrue(countdown.hasPrefix("Time remaining: "), countdown)

    // (a) Arabic names in the extension while the simulator runs in English.
    app.activate()
    chooseLanguage("العربية", in: app)
    XCTAssertEqual(
      label("save.status", in: app), "الحفظ ٢: تغيّرت الإعدادات، وطُلبت إعادة تحميل الأداة.")
    let arabic = waitForRecord(of: app, fingerprint: label("settings.fingerprint", in: app))
    XCTAssertEqual(arabic.fajrName, "الفجر")
    XCTAssertTrue(arabic.locale.hasPrefix("ar"))
    XCTAssertGreaterThan(arabic.sequence, english.sequence)
    // (c) The timeline the extension produced, from its log.
    attach(arabic.details, named: "extension-timeline-arabic")
    screenshot("11-widget-log")
    goBack(in: app)
    showWidget(on: springboard)
    let fajr = widgetText("widget.row.fajr", in: springboard)
    XCTAssertTrue(fajr.hasPrefix("الفجر"), fajr)
    // VoiceOver's label joins the name and time with the Arabic comma, as the extension's
    // language writes it, though the device runs in English.
    XCTAssertTrue(fajr.contains("،") && !fajr.contains(","), fajr)
    let arabicCountdown = widgetText("widget.next.countdown", in: springboard)
    XCTAssertTrue(arabicCountdown.hasPrefix("الوقت المتبقي: "), arabicCountdown)
    XCTAssertEqual(widgetText("widget.place", in: springboard), "مكة المكرمة")
    screenshot("12-home-arabic")

    // (b) Reload gating: saving the same settings asks for no reload, and the extension builds
    // no new timeline in the window.
    app.activate()
    open("save.again", in: app)
    XCTAssertEqual(
      label("save.status", in: app), "الحفظ ٣: لم تتغيّر الإعدادات، ولم تُطلب إعادة تحميل.")
    open("open.log", in: app)
    let before = latestSequence(in: app)
    XCTAssertEqual(before, arabic.sequence, "a timeline was built before the unchanged save")
    let quiet = Date().addingTimeInterval(Self.quietWait)
    while Date() < quiet {
      XCTAssertEqual(latestSequence(in: app), before, "the unchanged save produced a timeline")
      sleep(3)
    }
    goBack(in: app)

    // Back to English. WidgetKit lets the first reload of a foreground session through at
    // once and holds later ones until the app goes to the background (or about 90 seconds), so
    // the journey goes to the Home Screen after each change it waits for.
    chooseLanguage("English", in: app)
    XCTAssertEqual(label("save.status", in: app), "Save 4: changed, widget reload requested.")
    XCTAssertEqual(
      waitForRecord(of: app, fingerprint: label("settings.fingerprint", in: app)).fajrName, "Fajr")
    goBack(in: app)
    showWidget(on: springboard)
    XCTAssertTrue(widgetText("widget.row.fajr", in: springboard).hasPrefix("Fajr"))

    // (d) The unavailable view: invalid coordinates.
    app.activate()
    pick("Invalid coordinates", from: "settings.place", of: app)
    XCTAssertEqual(label("save.status", in: app), "Save 5: changed, widget reload requested.")
    let invalid = waitForRecord(of: app, fingerprint: label("settings.fingerprint", in: app))
    XCTAssertTrue(invalid.states.hasPrefix("available 0 · partial 0 · unavailable"))
    attach(invalid.details, named: "extension-timeline-invalid")
    goBack(in: app)
    showWidget(on: springboard)
    XCTAssertEqual(widgetText("widget.title", in: springboard), "No prayer times")
    XCTAssertEqual(
      widgetText("widget.message", in: springboard), "The place or the settings aren't valid.")
    screenshot("13-home-unavailable")

    // Every record this run, for the generation time and memory numbers.
    app.activate()
    open("open.log", in: app)
    attach(label("log.all", in: app), named: "extension-log")
    goBack(in: app)
    removeWidgets(from: springboard)
  }

  /// The label of an element of the placed widget, waiting for the widget to show it.
  @MainActor
  private func widgetText(_ identifier: String, in springboard: XCUIApplication) -> String {
    let element = springboard.descendants(matching: .any).matching(identifier: identifier)
      .firstMatch
    XCTAssertTrue(
      element.waitForExistence(timeout: 30), "\(identifier): \(springboard.debugDescription)")
    return Self.clean(element.label)
  }

  // MARK: The extension's log

  struct Record {
    var sequence: Int
    var fajrName: String
    var locale: String
    var states: String
    var details: String
  }

  @MainActor
  private func latestSequence(in app: XCUIApplication) -> Int {
    Int(label("log.latestSequence", in: app)) ?? 0
  }

  /// Opens the log and waits for the extension's latest record to have read `fingerprint`.
  @MainActor
  private func waitForRecord(of app: XCUIApplication, fingerprint: String) -> Record {
    open("open.log", in: app)
    let deadline = Date().addingTimeInterval(Self.reloadWait)
    while Date() < deadline {
      let latest = element("log.latest.fingerprint", in: app)
      if latest.exists && Self.clean(latest.label) == fingerprint { break }
      sleep(2)
    }
    XCTAssertEqual(
      label("log.latest.fingerprint", in: app), fingerprint,
      "the extension built no timeline for the saved settings within \(Self.reloadWait) s")
    let fields = [
      "call", "fingerprint", "settings", "locale", "fajrName", "names", "entryCount", "first",
      "last", "validUntil", "reloadDate", "truncated", "states", "generation", "footprint",
      "entries",
    ]
    let details = fields.map { "\($0): \(label("log.latest.\($0)", in: app))" }
      .joined(separator: "\n")
    return Record(
      sequence: latestSequence(in: app), fajrName: label("log.latest.fajrName", in: app),
      locale: label("log.latest.locale", in: app), states: label("log.latest.states", in: app),
      details: details)
  }
}

/// The live countdown of a list in SalahUI's plain style, in the widget with today's times.
///
/// Only a real widget can lose it: the system gives live text no width of its own there, as
/// SalahUI's article "Styling rows and cards" explains, and an app, a preview or a rendered
/// image shows nothing of it. So hosted CI runs this journey, unlike ``HomeScreenJourney``.
///
/// It waits for the widget to be placed and to list the day. What the next row then shows is
/// decided on two readings, a few seconds apart, and both have to be right. A countdown that comes
/// and goes, or that stands still, fails too.
///
/// Whether the countdown runs is read from the accessibility tree, which always has the time of the
/// reading. A picture can't show it: a simulator with iOS 27 draws a widget's live text once for
/// each timeline entry and leaves it there.
nonisolated final class CountdownJourney: HomeScreenCase {
  @MainActor
  func testTheNextRowCountsDownBesideItsTime() throws {
    let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    // A day's list has a next prayer until Isha. So the place is Makkah until its evening, when
    // New York is still before Maghrib.
    var makkah = Calendar(identifier: .gregorian)
    makkah.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Riyadh"))
    let place = makkah.component(.hour, from: Date()) < 18 ? "makkah" : "newyork"

    // Right to left first. The widget's placeholder is always in English, so Arabic names can only
    // come from the extension's timeline.
    let app = launch(["-place", place, "-language", "ar"], clean: true)
    removeWidgets(from: springboard)
    addWidget("Today's times", size: "Large", to: springboard)
    try checkNextRow(
      of: ["الفجر", "الشروق", "الظهر", "العصر", "المغرب", "العشاء"], isRightToLeft: true,
      in: springboard, named: "14-home-today-arabic")

    // The widget stays on the Home Screen: a later run removes it before it starts.
    app.activate()
    chooseLanguage("English", in: app)
    XCTAssertTrue(
      showWidget(on: springboard),
      "The placed widget can't be found again: \(springboard.debugDescription)")
    try checkNextRow(
      of: ["Fajr", "Sunrise", "Dhuhr", "Asr", "Maghrib", "Isha"], in: springboard,
      named: "15-home-today")
  }

  /// Checks that the placed widget lists the day in these names, and that one row counts down
  /// between its name and its time, with the digits right beside the time.
  @MainActor
  private func checkNextRow(
    of names: [String], isRightToLeft: Bool = false, in springboard: XCUIApplication,
    named screenshotName: String
  ) throws {
    let widget = placedWidget(in: springboard)
    func readRows() -> [WidgetPart] {
      guard let parts = (try? widget.snapshot()).map({ WidgetPart($0).all }) else { return [] }
      return names.compactMap { name in parts.first { $0.label.hasPrefix(name) } }
    }
    wait(120) { readRows().count == names.count }
    // In its last minute the countdown could give way to the next prayer's between the readings
    // below. The system can be late with that, too.
    wait(180) { readRows().compactMap(\.secondsLeft).allSatisfy { $0 > 60 } }
    // The system fades from one entry to the next, so the readings that count come after that.
    sleep(3)
    let rows = readRows()
    let picture = screenshot(screenshotName)
    attach(widget.debugDescription, named: screenshotName + "-tree")
    XCTAssertEqual(
      rows.count, names.count,
      """
      The widget is placed, but it doesn't list the day. Either the extension is late, or the \
      widget is blank, as one is that gives live text a fixed size. \(springboard.debugDescription)
      """)

    let area = widget.frame
    let counting = rows.filter { $0.secondsLeft != nil }
    let labels = rows.map(\.label).joined(separator: " | ")
    XCTAssertEqual(
      counting.count, 1, "The widget is placed, but the countdown is missing: \(labels)")

    // The row's texts in reading order: the name, the countdown, the time.
    let row = counting[0]
    let texts = row.children.sorted {
      isRightToLeft ? $0.frame.minX > $1.frame.minX : $0.frame.minX < $1.frame.minX
    }
    let order = "in reading order: \(texts.map { "\($0.label) \($0.frame)" })"
    XCTAssertTrue(
      texts.count == 3 && names.contains(texts[0].label)
        && WidgetPart.seconds(in: texts[1].label) != nil,
      "The widget is placed, but the countdown isn't between the name and the time, \(order)")

    // The system keeps the text running, so the second reading has less time left.
    sleep(3)
    let laterRows = readRows()
    XCTAssertEqual(
      laterRows.count, names.count,
      "The widget was placed, but it can't be read again: \(springboard.debugDescription)")
    let later = laterRows.compactMap(\.secondsLeft)
    XCTAssertEqual(
      later.count, 1,
      """
      The widget is placed, but the countdown went missing: \
      \(laterRows.map(\.label).joined(separator: " | "))
      """)
    XCTAssertLessThan(
      later[0], try XCTUnwrap(row.secondsLeft),
      "The widget is placed, but the countdown doesn't run.")

    // The tree has the room a text was given. Where its digits are, or whether they're drawn at
    // all, only the picture shows: nothing else is drawn between the name and the time.
    XCTAssertTrue(
      rows.allSatisfy { area.contains($0.frame) },
      "The picture can't be checked: the tree has rows outside the widget's \(area), \(order)")
    let (name, time) = (texts[0].frame, texts[2].frame)
    let (left, right) = isRightToLeft ? (time.maxX, name.minX) : (name.maxX, time.minX)
    let gap = CGRect(x: left, y: row.frame.minY, width: right - left, height: row.frame.height)
      .insetBy(dx: 2, dy: 0)
    let drawn = try XCTUnwrap(
      drawnRange(in: gap, of: picture, screenWidth: springboard.frame.width),
      "The widget is placed, but the countdown isn't drawn, \(order)")
    // The row's 8 points, and the blank edge of the digit beside the time.
    XCTAssertEqual(
      isRightToLeft ? drawn.lowerBound - left : right - drawn.upperBound, 10, accuracy: 4,
      "The widget is placed, but the countdown isn't beside the time: \(drawn), \(order)")
  }
}

/// An element of a placed widget, and where it is on the screen.
private struct WidgetPart {
  let label: String
  let frame: CGRect
  let children: [WidgetPart]

  /// The widget's texts come from another process, which gives their places in the widget instead
  /// of on the screen. The outermost view from there is as large as the one around it, and starts
  /// at zero.
  @MainActor
  init(_ element: any XCUIElementSnapshot, in parent: CGRect = .zero, origin: CGPoint = .zero) {
    let own = element.frame
    let isOutermost =
      own.origin == .zero && parent.origin != .zero && !own.isEmpty
      && abs(own.width - parent.width) < 1 && abs(own.height - parent.height) < 1
    let origin = isOutermost ? parent.origin : origin
    let frame = own.offsetBy(dx: origin.x, dy: origin.y)
    label = element.label
    self.frame = frame
    children = element.children.map { WidgetPart($0, in: frame, origin: origin) }
  }

  /// The element and everything below it, parents first.
  var all: [WidgetPart] { [self] + children.flatMap(\.all) }

  /// The seconds left on the countdown of a row; `nil` for a row without one.
  var secondsLeft: Int? { children.lazy.compactMap { Self.seconds(in: $0.label) }.first }

  /// The seconds in a timer's text, such as 59 in `0:59`, in any script's digits; `nil` for other
  /// text, such as a time of day with its AM or PM.
  static func seconds(in text: String) -> Int? {
    guard text.wholeMatch(of: /(\d{1,2}:)?\d{1,2}:\d{2}/) != nil else { return nil }
    return text.split(separator: ":").reduce(0) { total, part in
      total * 60 + part.compactMap(\.wholeNumberValue).reduce(0) { $0 * 10 + $1 }
    }
  }
}

/// From where to where something is drawn in an area of a screenshot, from left to right on the
/// screen: the columns with a pixel unlike the area's first one, the background. `nil` when there
/// are none.
@MainActor
private func drawnRange(
  in area: CGRect, of picture: XCUIScreenshot, screenWidth: CGFloat
) throws -> ClosedRange<CGFloat>? {
  let screen = try XCTUnwrap(picture.image.cgImage)
  let scale = CGFloat(screen.width) / screenWidth
  let pixels = area.applying(CGAffineTransform(scaleX: scale, y: scale)).integral
  let image = try XCTUnwrap(
    screen.cropping(to: pixels), "The picture can't be checked: it doesn't have \(area)")
  let (width, height) = (image.width, image.height)
  let context = try XCTUnwrap(
    CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
      space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
  context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
  let bytes = UnsafeRawBufferPointer(start: context.data, count: width * height * 4)
  let columns = (0..<width).filter { x in
    (0..<height).contains { y in
      (0..<3).contains { channel in
        abs(Int(bytes[(y * width + x) * 4 + channel]) - Int(bytes[channel])) > 40
      }
    }
  }
  guard let first = columns.first, let last = columns.last else { return nil }
  return (pixels.minX + CGFloat(first)) / scale...(pixels.minX + CGFloat(last + 1)) / scale
}
