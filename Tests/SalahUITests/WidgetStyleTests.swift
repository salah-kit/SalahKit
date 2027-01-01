#if canImport(SwiftUI) && os(macOS)
  import Foundation
  import SalahCore
  import SalahFixtures
  import SwiftUI
  import Testing

  @testable import SalahUI

  /// SalahUI's views with a live countdown that lays out as live text does in a widget: it has no
  /// width of its own and fills the width it's offered.
  ///
  /// Nothing makes `Text(timerInterval:)` do that in a test, so a stand-in takes its place.
  /// PhoneWidgets' countdown journey checks the timer itself, in a real widget.
  @Suite("Live countdowns in a widget")
  @MainActor
  struct WidgetStyleTests {
    typealias Direction = SnapshotTests.Direction

    /// A live countdown in an app, where the text knows its width. It has lost its hours, so it's
    /// shorter than the room a widget keeps for it, and it's red, so a picture shows where it is.
    static let inApp = Text(verbatim: "59:59").foregroundColor(.red)
    /// The same countdown in a widget. The spaces after the digits make it wider than any view
    /// here, and it takes whatever width it's offered, as its alignment shows.
    static let inWidget = Text(verbatim: "59:59" + String(repeating: " ", count: 300))
      .foregroundColor(.red)

    /// Dhuhr's four minutes after it started, and Asr comes next, in 4 hours and 14 minutes.
    let moment = PrayerFixtures.justStarted

    /// The text that takes the most room of all a timer shows in `hours` and `minutes`, in an
    /// app: with the system font's monospaced digits it's the first one.
    func widest(_ hours: Int, _ minutes: Int, _ direction: Direction = .leftToRight) -> Text {
      let end = moment.date + TimeInterval(hours * 3_600 + minutes * 60)
      let text = CountdownContent(from: moment.date, to: end).timerText(locale: direction.locale)
      return Text(verbatim: text).monospacedDigit().foregroundColor(.red)
    }

    func list(_ direction: Direction) throws -> PrayerTimesList {
      PrayerTimesList(
        day: try #require(moment.schedule.day(containing: moment.date).day),
        state: moment.state().prayerState, names: PrayerNames(locale: direction.locale))
    }

    func next(countsUp: Bool) throws -> NextPrayerView {
      NextPrayerView(
        state: try #require(moment.state().prayerState),
        names: PrayerNames(locale: Direction.leftToRight.locale),
        timeZone: moment.place.location.timeZone,
        selection: countsUp ? .justStartedOrNextPrayer : .nextPrayer)
    }

    func countdown() throws -> PrayerCountdown {
      PrayerCountdown(
        to: try #require(moment.state().prayerState?.nextPrayer), at: moment.date)
    }

    /// A view with `text` in place of its live timer.
    func showing(
      _ text: Text, _ view: some View, _ direction: Direction = .leftToRight
    ) -> some View {
      view
        .environment(\.locale, direction.locale)
        .environment(\.layoutDirection, direction.layout)
        .environment(\.prayerTimerDisplay, .text(text))
    }

    /// Where a view `width` points wide draws its countdown, from left to right; `nil` where it
    /// leaves the countdown out.
    func place(in view: some View, width: CGFloat) throws -> ClosedRange<CGFloat>? {
      let image = try #require(Snapshot.render(view, width: width))
      let pixels = try #require(Snapshot.rgba(image))
      let red = (0..<image.width).filter { x in
        (0..<image.height).contains { y in
          let pixel = (y * image.width + x) * 4
          return pixels[pixel] > 150 && pixels[pixel + 1] < 120 && pixels[pixel + 2] < 120
        }
      }
      guard let first = red.first, let last = red.last else { return nil }
      return CGFloat(first) / 2...CGFloat(last + 1) / 2
    }

    /// Expects a view to draw the countdown's digits in a widget where it draws them in an app.
    func expectSamePlace(
      _ view: some View, _ direction: Direction = .leftToRight,
      sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
      let inWidget = try #require(
        try place(in: showing(Self.inWidget, view, direction), width: 300),
        "the countdown is left out", sourceLocation: sourceLocation)
      let inApp = try #require(
        try place(in: showing(Self.inApp, view, direction), width: 300),
        sourceLocation: sourceLocation)
      #expect(
        abs(inWidget.lowerBound - inApp.lowerBound) <= 1
          && abs(inWidget.upperBound - inApp.upperBound) <= 1,
        "at \(inWidget), in an app at \(inApp)", sourceLocation: sourceLocation)
    }

    @Test("a list's next row counts down beside its time", arguments: Direction.allCases)
    func plainRow(_ direction: Direction) throws {
      try expectSamePlace(list(direction), direction)
    }

    /// The row of the article "Styling rows and cards".
    @Test("an app's own row counts down beside its time", arguments: Direction.allCases)
    func documentedRow(_ direction: Direction) throws {
      try expectSamePlace(
        list(direction).prayerRowStyle(CountdownRow()), direction)
    }

    @Test("a PrayerCountdown with a fixed size stays beside the view after it")
    func fixedCountdown() throws {
      let countdown = try countdown()
      let row = HStack {
        Text(verbatim: "Asr")
        Spacer()
        countdown.monospacedDigit().multilineTextAlignment(.trailing).fixedSize()
        Text(verbatim: "5:25 PM")
      }
      try expectSamePlace(
        ViewThatFits(in: .horizontal) {
          row
          Text(verbatim: "Asr")
        })
    }

    @Test("a PrayerCountdown without a fixed size fills its line from the start")
    func fillingCountdown() throws {
      let countdown = try countdown().monospacedDigit()
      try expectSamePlace(countdown.frame(maxWidth: .infinity, alignment: .leading))
      let size = try TimerTextTests.measure(
        showing(Self.inWidget, countdown), ProposedViewSize(width: 300, height: nil)
      ).size
      #expect(size.width == 300)
    }

    /// Where it's offered less than it needs, it must not push the views beside it away.
    @Test("a PrayerCountdown takes the room that plain text takes", arguments: [300, 30])
    func offeredWidth(_ width: Double) throws {
      let offer = ProposedViewSize(width: width, height: nil)
      for text in [Self.inWidget, Self.inApp] {
        let size = try TimerTextTests.measure(showing(text, countdown()), offer).size
        #expect(try size == TimerTextTests.measure(text, offer).size)
        #expect(size.width <= width)
      }
    }

    /// Only whether it's drawn: the plain style lets its countdown shrink, which the stand-in does
    /// for its spaces.
    @Test("the next prayer's countdown and count-up stay in a ViewThatFits")
    func nextPrayerThatFits() throws {
      for countsUp in [false, true] {
        let next = try next(countsUp: countsUp)
        let choice = ViewThatFits(in: .horizontal) {
          next
          Text(verbatim: "Asr")
        }
        #expect(try place(in: showing(Self.inWidget, choice), width: 200) != nil)
      }
    }

    /// The moment is in the past, so by now its countdown has run out. One that stands still would
    /// show the time that was left.
    @Test("outside the tests, every view's live countdown runs by the clock")
    func running() throws {
      let views = [
        AnyView(try list(.leftToRight)), AnyView(try next(countsUp: false)),
        AnyView(try countdown().monospacedDigit()),
      ]
      for view in views.map({ $0.environment(\.locale, Direction.leftToRight.locale) }) {
        func drawn(_ display: PrayerTimerDisplay) throws -> CGImage {
          try #require(
            Snapshot.render(view.environment(\.prayerTimerDisplay, display), width: 300))
        }
        let image = try #require(Snapshot.render(view, width: 300))
        #expect(try Snapshot.compare(image, drawn(.text(Text(verbatim: "0:00")))) == nil)
        #expect(try Snapshot.compare(image, drawn(.frozen)) != nil)
      }
    }

    /// At each width, a row leaves the countdown out in a widget where it does in an app that
    /// shows the widest text, and the times are whole either way.
    @Test(
      "a row that's too narrow leaves the countdown out and keeps the time",
      arguments: Direction.allCases, [false, true])
    func narrowRows(_ direction: Direction, _ isDocumentedRow: Bool) throws {
      let list = try list(direction)
      let rows =
        isDocumentedRow ? AnyView(list.prayerRowStyle(CountdownRow())) : AnyView(list)
      let inWidget = showing(Self.inWidget, rows, direction)
      let inApp = showing(widest(4, 14, direction), rows, direction)
      let times = try times(in: inWidget, width: 300, direction)
      var shown: Set<Bool> = []
      for width in stride(from: 110.0, through: 200, by: 5) {
        let isShown = try place(in: inWidget, width: width) != nil
        let isShownInApp = try place(in: inApp, width: width) != nil
        #expect(isShown == isShownInApp, "\(width) points wide")
        let differs = try zip(self.times(in: inWidget, width: width, direction), times)
          .contains { abs(Int($0) - Int($1)) > 2 }
        #expect(!differs, "the times at \(width) points aren't those at 300")
        shown.insert(isShown)
      }
      #expect(shown == [false, true])
    }

    /// The pixels of a list's last 42 points, which every time reaches and no countdown does.
    func times(in view: some View, width: CGFloat, _ direction: Direction) throws -> [UInt8] {
      let image = try #require(Snapshot.render(view, width: width))
      let pixels = try #require(Snapshot.rgba(image))
      let first = direction == .leftToRight ? image.width - 84 : 0
      return (0..<image.height).flatMap { y -> ArraySlice<UInt8> in
        let start = (y * image.width + first) * 4
        return pixels[start..<start + 84 * 4]
      }
    }

    /// The width a caller's stack, `ViewThatFits` or fixed size asks for.
    @Test("every view is as wide as the widest text its countdown will show")
    func idealWidths() throws {
      func expect(
        _ view: some View, _ widest: Text, sourceLocation: SourceLocation = #_sourceLocation
      ) throws {
        let width = try TimerTextTests.measure(showing(Self.inWidget, view)).size.width
        #expect(
          try width == TimerTextTests.measure(showing(widest, view)).size.width,
          sourceLocation: sourceLocation)
      }
      try expect(list(.leftToRight), widest(4, 14))
      try expect(next(countsUp: false), widest(4, 14))
      // The count-up started four minutes ago and goes on for as long as the widget shows it.
      try expect(next(countsUp: true), widest(1, 0))
      try expect(countdown(), widest(4, 14))
    }
  }
#endif
