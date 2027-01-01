#if canImport(SwiftUI) && os(macOS)
  import Foundation
  import SalahFixtures
  import SwiftUI
  import Testing

  @testable import SalahUI

  /// The width of a live timer, in an app and as a widget lays one out.
  ///
  /// Only a real widget lays live text out that way, so a stand-in answers here as the text was
  /// measured to in an iPhone widget. PhoneWidgets' countdown journey checks the real one.
  @Suite("Timer text")
  @MainActor
  struct TimerTextTests {
    /// Live text in a widget: no ideal width, and all of any width it's offered.
    nonisolated struct WidgetLiveText: Layout {
      func sizeThatFits(
        proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
      ) -> CGSize {
        CGSize(
          width: proposal.width ?? .infinity,
          height: subviews[0].sizeThatFits(.unspecified).height)
      }

      func placeSubviews(
        in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
      ) {
        subviews[0].place(at: bounds.origin, proposal: .unspecified)
      }
    }

    let still = Text(verbatim: "1:47:00").monospacedDigit()

    /// The timer as SalahUI's views lay it out, around a widget's live text.
    var inWidget: some View {
      FiniteIdealWidth {
        WidgetLiveText { still }
        still.hidden()
      }
    }

    /// What a view answers to a proposal, and where its text's baseline is.
    static func measure(
      _ view: some View, _ proposal: ProposedViewSize = .unspecified
    ) throws -> (size: CGSize, baseline: CGFloat) {
      let answer = Answer()
      _ = ImageRenderer(content: Ask(proposal: proposal, answer: answer) { view }).cgImage
      return try #require(answer.value)
    }

    nonisolated final class Answer: @unchecked Sendable {
      var value: (size: CGSize, baseline: CGFloat)?
    }

    nonisolated struct Ask: Layout {
      let proposal: ProposedViewSize
      let answer: Answer

      func sizeThatFits(
        proposal _: ProposedViewSize, subviews: Subviews, cache: inout ()
      ) -> CGSize {
        let size = subviews[0].sizeThatFits(proposal)
        answer.value = (size, subviews[0].dimensions(in: proposal)[.firstTextBaseline])
        return CGSize(width: min(size.width, 500), height: size.height)
      }

      func placeSubviews(
        in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache: inout ()
      ) {
        subviews[0].place(at: bounds.origin, proposal: proposal)
      }
    }

    @Test("a widget's live text has no width of its own; the timer takes its room's")
    func idealWidth() throws {
      #expect(try Self.measure(WidgetLiveText { still }).size.width == .infinity)
      #expect(try Self.measure(inWidget).size == Self.measure(still).size)
      #expect(try Self.measure(inWidget.fixedSize()).size == Self.measure(still).size)
    }

    /// The text a countdown shows later can be wider than its first one: in a font without
    /// monospaced digits, `1:11:11` takes little more than half the width of `1:08:40`.
    @Test(
      "in a widget the timer has room for every text it will show",
      arguments: [
        ("en", nil), ("ar@numbers=arab", nil), ("my@numbers=mymr", nil),
        ("ta@numbers=tamldec", nil), ("en", "Noteworthy"), ("en", "Georgia"), ("en", "Papyrus"),
      ] as [(String, String?)])
    func roomForEveryText(_ identifier: String, _ font: String?) throws {
      let locale = Locale(identifier: identifier)
      let font = font.map { Font.custom($0, size: 20) } ?? .body
      let now = PrayerFixtures.approaching.date
      let countdown = CountdownContent(from: now, to: now + 4_271)
      let timer = TimerText(
        text: WidgetStyleTests.inWidget, room: countdown.timer(mode: .live, locale: locale).room)
      let width = try Self.measure(timer.font(font).lineLimit(1)).size.width
      let widest = try stride(from: 0, through: 4_271, by: 61).map { seconds in
        let later = CountdownContent(from: now, to: now + TimeInterval(seconds))
        return try Self.measure(
          Text(verbatim: later.timerText(locale: locale)).monospacedDigit().font(font)
        ).size.width
      }.max()
      #expect(try #require(widest) <= width)
    }

    @Test("offered a width, the timer lays out as the live text does", arguments: [300, 40, 0])
    func offeredWidth(_ width: Double) throws {
      let offer = ProposedViewSize(width: width, height: nil)
      #expect(
        try Self.measure(inWidget, offer).size == Self.measure(WidgetLiveText { still }, offer).size
      )
    }

    /// In an app the live text knows its width, so nothing about its layout changes: not even
    /// when its room is wider, as it is once the timer has lost an hour.
    @Test(
      "live text that knows its width keeps it",
      arguments: [
        ProposedViewSize.unspecified, .zero, .infinity, ProposedViewSize(width: 300, height: nil),
        ProposedViewSize(width: 30, height: nil),
      ] as [ProposedViewSize])
    func inApp(_ offer: ProposedViewSize) throws {
      let live = Text(timerInterval: Date.distantFuture...Date.distantFuture + 2_400)
        .monospacedDigit()
      let timer = FiniteIdealWidth {
        live
        still.hidden()
      }
      let expected = try Self.measure(live, offer)
      let actual = try Self.measure(timer, offer)
      #expect(actual.size == expected.size)
      #expect(actual.baseline == expected.baseline)
    }

    /// A count-up has room for an hour, and goes on after it.
    @Test("in an app, text that has outgrown its room keeps its width")
    func outgrownRoom() throws {
      let long = Text(verbatim: "100:00:00").monospacedDigit()
      let timer = TimerText(text: long, room: still)
      #expect(try Self.measure(timer).size == Self.measure(long).size)
      #expect(try Self.measure(timer.trailing()).size == Self.measure(long).size)
    }

    /// Stacks without a spacing of their own ask their views for it, which depends on the font.
    @Test("in an app a stack places the timer as it does its text")
    func inStacks() throws {
      let now = PrayerFixtures.approaching.date
      let countdown = CountdownContent(from: now, to: now + 6_420)
      let locale = Locale(identifier: "en")
      for font in [Font.largeTitle, .caption2, .custom("Papyrus", size: 20)] {
        func sizes(_ timer: some View) throws -> [CGSize] {
          let name = Text(verbatim: "Asr").font(.caption2)
          return [
            try Self.measure(
              VStack {
                name
                timer.font(font)
                name
              }
            ).size,
            try Self.measure(
              HStack {
                name
                timer.font(font)
                name
              }
            ).size,
          ]
        }
        #expect(
          try sizes(countdown.timer(mode: .live, locale: locale, display: .frozen))
            == sizes(countdown.text(mode: .live, locale: locale, display: .frozen)))
      }
    }

    @Test("live texts are SwiftUI's own timers, down to the prayer and up from it")
    func liveTexts() {
      let now = PrayerFixtures.approaching.date
      let content = CountdownContent(from: now, to: now + 6_420)
      let locale = Locale(identifier: "en")
      #expect(
        content.timer(mode: .live, locale: locale).text
          == Text(timerInterval: now...now + 6_420, countsDown: true, showsHours: true))
      #expect(
        content.elapsedTimer(mode: .live, locale: locale).text
          == Text(timerInterval: now...Date.distantFuture, countsDown: false, showsHours: true))
    }

    @Test(
      "ViewThatFits keeps the timer where it fits and leaves it out where it doesn't",
      arguments: [(200, true), (60, false)])
    func viewThatFits(_ width: Double, _ fits: Bool) throws {
      let choice = ViewThatFits(in: .horizontal) {
        HStack(spacing: 8) {
          Text(verbatim: "Asr")
          inWidget.fixedSize()
        }
        Color.clear.frame(width: 1, height: 1)
      }
      let size = try Self.measure(choice, ProposedViewSize(width: width, height: 50)).size
      #expect((size.width > 1) == fits)
    }
  }
#endif
