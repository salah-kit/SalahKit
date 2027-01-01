#if canImport(SwiftUI)
  import SalahCore
  import SwiftUI

  /// The time left until a prayer starts.
  ///
  /// ```swift
  /// if let next = state.nextPrayer {
  ///   PrayerCountdown(to: next, at: state.date)
  /// }
  /// ```
  ///
  /// The ``Mode/live`` countdown is a `Text(timerInterval:)` that SwiftUI updates by itself, in a
  /// widget too, so a timeline needs an entry only where the state changes
  /// (`RefreshStrategy.stateChanges`). The ``Mode/staticText`` countdown is the time left at
  /// `date`, rounded down, in SalahCore's compact form (`45s`, `12m`, `2:15`): it changes only
  /// when the view is drawn again, so pair it with a timeline of
  /// `RefreshStrategy.steps(fine:coarse:window:)` entries.
  ///
  /// In a widget, a live countdown fills the width it's offered, as any live `Text` does there. To
  /// keep it beside the view that follows it, give it `fixedSize()`: it's then as wide as the
  /// widest text it will show, and `multilineTextAlignment(_:)` places the text in that width.
  ///
  /// Both stop at zero once the prayer has started. Pass only an event the schedule knows will
  /// come next, such as `PrayerState.nextPrayer`: when the next prayer is unknown, show no
  /// countdown at all. Digits follow the environment's locale; set it to a locale from
  /// `PrayerLocale.resolved(_:)` for the same digits on every platform.
  public struct PrayerCountdown: View {
    /// How a countdown updates.
    nonisolated public enum Mode: Hashable, Sendable {
      /// A timer that counts down by itself, every second.
      case live
      /// The time left at the given date, drawn once.
      case staticText
    }

    private let content: CountdownContent
    private let mode: Mode
    @Environment(\.locale) private var locale
    @Environment(\.prayerTimerDisplay) private var display

    /// Creates a countdown.
    ///
    /// - Parameters:
    ///   - event: The prayer to count down to.
    ///   - date: The moment the countdown starts from, such as the state's or the timeline
    ///     entry's date.
    ///   - mode: Whether the countdown updates by itself or shows the time left at `date`.
    public init(to event: PrayerEvent, at date: Date, mode: Mode = .live) {
      content = CountdownContent(from: date, to: event.time)
      self.mode = mode
    }

    /// The remaining time rendered in the environment's locale and requested countdown mode.
    public var body: some View {
      content.timer(mode: mode, locale: locale, display: display)
    }
  }

  extension CountdownContent {
    /// The countdown as SalahUI's own views show it, with a width of its own in a widget too.
    @MainActor
    func timer(
      mode: PrayerCountdown.Mode, locale: Locale, display: PrayerTimerDisplay = .running
    ) -> TimerText {
      TimerText(
        text: text(mode: mode, locale: locale, display: display),
        room: mode == .live ? Text(verbatim: timerRoom(locale: locale)) : nil)
    }

    /// The count-up as SalahUI's own views show it. It goes on counting after `end`, so its room
    /// has space for an hour.
    @MainActor
    func elapsedTimer(
      mode: PrayerCountdown.Mode, locale: Locale, display: PrayerTimerDisplay = .running
    ) -> TimerText {
      let hour = CountdownContent(from: start, to: max(end, start + 3_600))
      return TimerText(
        text: elapsedText(mode: mode, locale: locale, display: display),
        room: mode == .live ? Text(verbatim: hour.timerRoom(locale: locale)) : nil)
    }

    /// Elapsed time, using the same compact and spoken formatting as a countdown.
    @MainActor
    func elapsedText(
      mode: PrayerCountdown.Mode, locale: Locale, display: PrayerTimerDisplay = .running
    ) -> Text {
      switch (mode, display) {
      case (.live, .running):
        return Text(timerInterval: start...Date.distantFuture, countsDown: false, showsHours: true)
      case (.live, .frozen):
        return Text(
          timerInterval: start...end, pauseTime: end, countsDown: false, showsHours: true)
      case (.live, .text(let text)):
        return text
      case (.staticText, _):
        return Text(verbatim: compactText(locale: locale))
          .accessibilityLabel(Text(verbatim: spokenText(locale: locale)))
      }
    }

    /// The countdown as text: a timer, or the compact time left with a spoken label.
    ///
    /// A frozen timer counts the same length of time over an interval far in the future, so it
    /// shows the time left at `start` whatever the clock says.
    @MainActor
    func text(
      mode: PrayerCountdown.Mode, locale: Locale, display: PrayerTimerDisplay = .running
    ) -> Text {
      switch (mode, display) {
      case (.live, .running):
        return Text(timerInterval: start...end, countsDown: true, showsHours: true)
      case (.live, .frozen):
        let later = Date.distantFuture...Date.distantFuture.addingTimeInterval(seconds)
        return Text(timerInterval: later, countsDown: true, showsHours: true)
      case (.live, .text(let text)):
        return text
      case (.staticText, _):
        return Text(verbatim: compactText(locale: locale))
          .accessibilityLabel(Text(verbatim: spokenText(locale: locale)))
      }
    }
  }

  /// What live timers show. Only tests ask for anything but ``running``.
  enum PrayerTimerDisplay {
    /// The time by the clock.
    case running
    /// The time left or elapsed at the state's date, so a rendered image is the same whatever
    /// the clock says.
    case frozen
    /// Another text, such as one that lays out as live text does in a widget.
    case text(Text)
  }

  extension EnvironmentValues {
    /// What live timers show. Only tests set it.
    var prayerTimerDisplay: PrayerTimerDisplay {
      get { self[PrayerTimerDisplayKey.self] }
      set { self[PrayerTimerDisplayKey.self] = newValue }
    }
  }

  private struct PrayerTimerDisplayKey: EnvironmentKey {
    static var defaultValue: PrayerTimerDisplay { .running }
  }
#endif
